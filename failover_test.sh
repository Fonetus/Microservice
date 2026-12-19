import asyncio
import json
import logging
import os
import socket
from contextlib import asynccontextmanager

import asyncpg
import redis.asyncio as redis
from aio_pika import connect_robust, Message
from fastapi import FastAPI, HTTPException, Request
from pydantic import BaseModel
from typing import List, Optional

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

# Настройки читаются из переменных окружения (их передаёт run.sh из файла .env).
# Адреса по умолчанию соответствуют схеме зон из firewall_rules.md.
# Пароли значений по умолчанию не имеют: без них приложение не запустится.
DB_HOST = os.environ.get("DB_HOST", "10.10.3.2")
DB_PORT = int(os.environ.get("DB_PORT", "5432"))
DB_USER = os.environ.get("DB_USER", "cinema_user")
DB_PASSWORD = os.environ["DB_PASSWORD"]
DB_NAME = os.environ.get("DB_NAME", "cinema_db")

REDIS_HOST = os.environ.get("REDIS_HOST", "10.10.3.3")
REDIS_PORT = int(os.environ.get("REDIS_PORT", "6379"))
CACHE_TTL = int(os.environ.get("CACHE_TTL", "300"))

RABBITMQ_HOST = os.environ.get("RABBITMQ_HOST", "10.10.3.4")
RABBITMQ_USER = os.environ.get("RABBITMQ_USER", "admin")
RABBITMQ_PASS = os.environ["RABBITMQ_PASS"]
EXCHANGE_NAME = "cinema_events"
QUEUE_NAME = "movie_events"
ROUTING_KEY = "movie.created"

db_pool: Optional[asyncpg.Pool] = None
redis_client: Optional[redis.Redis] = None
rabbit_connection = None
rabbit_channel = None
rabbit_exchange = None

class MovieCreate(BaseModel):
    title: str
    genre: str
    duration_minutes: int


class Movie(MovieCreate):
    id: int


@asynccontextmanager
async def lifespan(app: FastAPI):
    global db_pool, redis_client, rabbit_connection, rabbit_channel, rabbit_exchange

    # PostgreSQL
    db_pool = await asyncpg.create_pool(
        host=DB_HOST, port=DB_PORT,
        user=DB_USER, password=DB_PASSWORD,
        database=DB_NAME, min_size=2, max_size=10
    )
    await db_pool.execute("""
        CREATE TABLE IF NOT EXISTS movies (
            id SERIAL PRIMARY KEY,
            title TEXT NOT NULL,
            genre TEXT NOT NULL,
            duration_minutes INT NOT NULL
        )
    """)
    logger.info("!!! PostgreSQL connected")

    # Redis
    redis_client = redis.Redis(host=REDIS_HOST, port=REDIS_PORT, decode_responses=True)
    await redis_client.ping()
    logger.info("!!! Redis connected")

    # RabbitMQ
    rabbit_connection = await connect_robust(
        f"amqp://{RABBITMQ_USER}:{RABBITMQ_PASS}@{RABBITMQ_HOST}/"
    )
    rabbit_channel = await rabbit_connection.channel()
    # Exchange сохраняем в глобальной переменной: он нужен create_movie для публикации
    rabbit_exchange = await rabbit_channel.declare_exchange(EXCHANGE_NAME, "direct", durable=True)
    queue = await rabbit_channel.declare_queue(QUEUE_NAME, durable=True)
    await queue.bind(rabbit_exchange, routing_key=ROUTING_KEY)

    # Запуск consumer в фоне
    asyncio.create_task(consume_messages(queue))
    logger.info("!!! RabbitMQ connected, consumer started")

    yield

    # Завершение
    await db_pool.close()
    await redis_client.close()
    await rabbit_connection.close()
    logger.info("!!! Shutdown complete")


app = FastAPI(title="Cinema Booking Service", lifespan=lifespan)

# Имя реплики (hostname контейнера). Добавляется в каждый ответ: по заголовку X-Served-By
# видно, какая реплика обработала запрос (нагрузочный тест строит по нему распределение).
SERVED_BY = socket.gethostname()


@app.middleware("http")
async def add_served_by_header(request: Request, call_next):
    response = await call_next(request)
    response.headers["X-Served-By"] = SERVED_BY
    return response


# ---------- СЦЕНАРИЙ 1: ЗАПИСЬ ----------
@app.post("/movies", response_model=Movie, status_code=201)
async def create_movie(movie: MovieCreate):
    """
    Запись в БД → инвалидация кэша → публикация события в брокер
    """
    # 1. Запись в БД
    row = await db_pool.fetchrow(
        "INSERT INTO movies (title, genre, duration_minutes) VALUES ($1, $2, $3) RETURNING id",
        movie.title, movie.genre, movie.duration_minutes
    )
    movie_id = row["id"]
    logger.info(f" Movie {movie_id} written to DB")

    # 2. Инвалидация кэша (если был)
    cache_key = f"movie:{movie_id}"
    await redis_client.delete(cache_key)
    logger.info(f" Cache invalidated for movie {movie_id}")

    # 3. Публикация события в RabbitMQ
    event = {"event": "movie_created", "movie_id": movie_id, "title": movie.title}
    # Публикуем в НАШ exchange: routing_key должен совпадать с ключом привязки очереди.
    # (default_exchange маршрутизирует по имени очереди, и событие терялось бы.)
    await rabbit_exchange.publish(
        Message(body=json.dumps(event).encode(), delivery_mode=2),
        routing_key=ROUTING_KEY
    )
    logger.info(f" Event published to RabbitMQ: {event}")

    return Movie(id=movie_id, **movie.dict())


# ---------- СЦЕНАРИЙ 2: ЧТЕНИЕ (Cache-Aside) ----------
@app.get("/movies/{movie_id}", response_model=Movie)
async def get_movie(movie_id: int):
    """
    Сначала кэш → если MISS, то БД → запись в кэш
    """
    cache_key = f"movie:{movie_id}"

    # Попытка чтения из кэша
    cached = await redis_client.get(cache_key)
    if cached:
        logger.info(f" Cache HIT for movie {movie_id}")
        return Movie(**json.loads(cached))

    # Cache MISS — читаем из БД
    row = await db_pool.fetchrow(
        "SELECT id, title, genre, duration_minutes FROM movies WHERE id = $1", movie_id
    )
    if not row:
        raise HTTPException(status_code=404, detail="Movie not found")

    movie = Movie(**dict(row))

    # Запись в кэш
    await redis_client.setex(cache_key, CACHE_TTL, json.dumps(movie.dict()))
    logger.info(f" Cache MISS. Read from DB and saved to Redis (TTL={CACHE_TTL}s)")

    return movie


@app.get("/movies", response_model=List[Movie])
async def list_movies():
    rows = await db_pool.fetch("SELECT id, title, genre, duration_minutes FROM movies")
    return [Movie(**dict(r)) for r in rows]


@app.get("/health")
def health_check():
    return {"status": "ok"}


# ---------- СЦЕНАРИЙ 3: CONSUMER ----------
async def consume_messages(queue):
    """
    Читает сообщения из очереди movie_events и логирует их
    """
    async with queue.iterator() as queue_iter:
        async for message in queue_iter:
            async with message.process():
                event = json.loads(message.body.decode())
                logger.info(f" CONSUMER RECEIVED EVENT: {event}")