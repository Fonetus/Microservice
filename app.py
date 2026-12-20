import asyncio
import json
import logging
import os
import socket
from contextlib import asynccontextmanager

import asyncpg
import redis.asyncio as redis
from aio_pika import connect_robust, Message
from fastapi import FastAPI, HTTPException, Request, Depends
from pydantic import BaseModel
from typing import List, Optional

import bcrypt
import jwt
import datetime
import ipaddress
from fastapi.security import HTTPBearer, HTTPAuthorizationCredentials
from fastapi.responses import JSONResponse
from starlette.middleware.base import BaseHTTPMiddleware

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

# RBAC
SECRET_KEY = os.environ.get("JWT_SECRET", "change-me-in-production")
security = HTTPBearer()

ROLES = {
    "admin":  {"create", "read", "update", "delete", "manage_users"},
    "editor": {"create", "read", "update"},
    "viewer": {"read"},
}

# ACL
ALLOWED_IPS = os.environ.get("ACL_ALLOWED_IPS", "").split(",")
BLOCKED_IPS = os.environ.get("ACL_BLOCKED_IPS", "").split(",")

db_pool: Optional[asyncpg.Pool] = None
redis_client: Optional[redis.Redis] = None
rabbit_connection = None
rabbit_channel = None
rabbit_exchange = None


# RBAC функции
def hash_password(pw: str) -> str:
    return bcrypt.hashpw(pw.encode(), bcrypt.gensalt()).decode()


def verify_password(pw: str, hashed: str) -> bool:
    return bcrypt.checkpw(pw.encode(), hashed.encode())


def create_token(user_id: int, role: str) -> str:
    payload = {
        "sub": user_id,
        "role": role,
        "exp": datetime.datetime.utcnow() + datetime.timedelta(hours=24),
    }
    return jwt.encode(payload, SECRET_KEY, algorithm="HS256")


async def get_current_user(
        creds: HTTPAuthorizationCredentials = Depends(security),
) -> dict:
    try:
        payload = jwt.decode(creds.credentials, SECRET_KEY, algorithms=["HS256"])
    except jwt.InvalidTokenError:
        raise HTTPException(status_code=401, detail="Invalid token")

    row = await db_pool.fetchrow(
        "SELECT id, username, role FROM users WHERE id = $1", payload["sub"]
    )
    if not row:
        raise HTTPException(status_code=401, detail="User not found")
    return dict(row)


def require_permission(*permissions: str):
    async def checker(user: dict = Depends(get_current_user)):
        user_perms = ROLES.get(user["role"], set())
        if not user_perms.intersection(permissions):
            raise HTTPException(status_code=403, detail=f"Need one of: {permissions}")
        return user

    return checker


# ACL функция
def ip_in_list(ip_str: str, cidrs: list[str]) -> bool:
    if not cidrs or cidrs == [""]:
        return False
    addr = ipaddress.ip_address(ip_str)
    return any(
        addr in ipaddress.ip_network(c.strip(), strict=False)
        for c in cidrs if c.strip()
    )


class ACLMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):
        client_ip = request.client.host
        xff = request.headers.get("X-Forwarded-For")
        if xff:
            client_ip = xff.split(",")[0].strip()

        if ip_in_list(client_ip, BLOCKED_IPS):
            return JSONResponse(status_code=403, content={"detail": "IP blocked"})
        if ALLOWED_IPS and ALLOWED_IPS != [""] and not ip_in_list(client_ip, ALLOWED_IPS):
            return JSONResponse(status_code=403, content={"detail": "IP not allowed"})

        return await call_next(request)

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

    await db_pool.execute("""
        CREATE TABLE IF NOT EXISTS users (
            id SERIAL PRIMARY KEY,
            username TEXT UNIQUE NOT NULL,
            password_hash TEXT NOT NULL,
            role TEXT NOT NULL DEFAULT 'viewer',
            created_at TIMESTAMPTZ DEFAULT NOW()
        )
    """)
    logger.info("!!! Users table ready")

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

app.add_middleware(ACLMiddleware)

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
async def create_movie(
        movie: MovieCreate,
        user=Depends(require_permission("create"))
):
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
async def get_movie(
        movie_id: int,
        user=Depends(require_permission("read"))
):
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
async def list_movies(
        user: dict = Depends(require_permission("read"))
):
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

# RBAC эндпоинты
class LoginRequest(BaseModel):
    username: str
    password: str

class UserCreate(BaseModel):
    username: str
    password: str
    role: str = "viewer"

@app.post("/auth/login")
async def login(req: LoginRequest):
    row = await db_pool.fetchrow(
        "SELECT id, username, password_hash, role FROM users WHERE username = $1",
        req.username
    )
    if not row or not verify_password(req.password, row["password_hash"]):
        raise HTTPException(status_code=401, detail="Invalid credentials")
    token = create_token(row["id"], row["role"])
    return {"access_token": token, "role": row["role"]}

@app.post("/auth/register", status_code=201)
async def register(req: UserCreate):
    """Регистрация без токена — создаёт пользователя с ролью viewer по умолчанию."""
    exists = await db_pool.fetchval(
        "SELECT id FROM users WHERE username = $1", req.username
    )
    if exists:
        raise HTTPException(status_code=409, detail="Username already exists")

    password_hash = hash_password(req.password)
    row = await db_pool.fetchrow(
        "INSERT INTO users (username, password_hash, role) VALUES ($1, $2, $3) RETURNING id, username, role",
        req.username, password_hash, "viewer"  # Принудительно viewer — нельзя зарегистрироваться сразу как admin
    )
    return dict(row)

@app.post("/users", status_code=201)
async def create_user(req: UserCreate, user=Depends(require_permission("manage_users"))):
    password_hash = hash_password(req.password)
    row = await db_pool.fetchrow(
        "INSERT INTO users (username, password_hash, role) VALUES ($1, $2, $3) RETURNING id, username, role",
        req.username, password_hash, req.role
    )
    return dict(row)