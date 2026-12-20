import asyncio
import base64
import hashlib
import hmac
import ipaddress
import json
import logging
import os
import re
import secrets
import socket
import time
from contextlib import asynccontextmanager
from dataclasses import dataclass
from typing import List, Optional

import asyncpg
import redis.asyncio as redis
from aio_pika import connect_robust, Message
from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)
# Журнал событий безопасности (входы, отказы, административные действия, ACL).
# Пароли и токены в него не пишутся никогда.
seclog = logging.getLogger("security")

# Настройки читаются из переменных окружения (их передаёт run.sh из файла .env).
# Адреса по умолчанию соответствуют схеме зон из firewall_rules.md.
# Секреты значений по умолчанию не имеют: без них приложение не запустится.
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

# --- Безопасность (ДЗ 7) ---
ADMIN_USER = os.environ.get("ADMIN_USER", "admin")
ADMIN_PASSWORD = os.environ["ADMIN_PASSWORD"]            # пароль первого администратора (bootstrap)
TOKEN_TTL = int(os.environ.get("TOKEN_TTL", "3600"))     # срок жизни токена доступа, секунд
LOGIN_MAX_FAILS = int(os.environ.get("LOGIN_MAX_FAILS", "5"))
LOGIN_FAIL_WINDOW = int(os.environ.get("LOGIN_FAIL_WINDOW", "900"))
ACL_CACHE_TTL = float(os.environ.get("ACL_CACHE_TTL", "3"))  # как часто реплика перечитывает ACL из БД
# Прокси, которым верим в заголовке X-Forwarded-For (HAProxy во внутренней зоне).
TRUSTED_PROXIES = [ipaddress.ip_network(x.strip(), strict=False)
                   for x in os.environ.get("TRUSTED_PROXIES", "10.10.2.14").split(",") if x.strip()]

db_pool: Optional[asyncpg.Pool] = None
redis_client: Optional[redis.Redis] = None
rabbit_connection = None
rabbit_channel = None
rabbit_exchange = None

# =====================================================================
#  RBAC: каталог прав и встроенные роли
# =====================================================================
# Право = «ресурс:действие». Роль = набор прав. Пользователю назначается ровно одна роль.
PERMISSIONS = {
    "movies:read":  "просмотр фильмов",
    "movies:write": "создание фильмов",
    "users:read":   "просмотр пользователей и ролей",
    "users:manage": "создание, изменение и удаление пользователей",
    "roles:manage": "создание и удаление ролей",
    "acl:read":     "просмотр ACL (разрешённых и запрещённых IP)",
    "acl:manage":   "изменение ACL",
}
# Принцип наименьших привилегий: у каждой роли только то, что нужно для работы.
BUILTIN_ROLES = {
    "admin":   sorted(PERMISSIONS),
    "manager": ["movies:read", "movies:write"],
    "viewer":  ["movies:read"],
    # Аудитор: только чтение, ни одного права на запись.
    "auditor": ["acl:read", "movies:read", "users:read"],
}

ROLE_NAME_RE = re.compile(r"^[a-z][a-z0-9_-]{2,31}$")
USERNAME_RE = re.compile(r"^[A-Za-z0-9_.-]{3,64}$")


# ---------- Пароли: scrypt из стандартной библиотеки (соль + параметры хранятся в хэше) ----------
def _b64(b: bytes) -> str:
    return base64.b64encode(b).decode()


def hash_password(password: str) -> str:
    n, r, p = 2 ** 14, 8, 1
    salt = os.urandom(16)
    dk = hashlib.scrypt(password.encode(), salt=salt, n=n, r=r, p=p, dklen=32)
    return f"scrypt${n}${r}${p}${_b64(salt)}${_b64(dk)}"


def verify_password(password: str, stored: str) -> bool:
    try:
        _, n, r, p, salt, dk = stored.split("$")
        calc = hashlib.scrypt(password.encode(), salt=base64.b64decode(salt),
                              n=int(n), r=int(r), p=int(p), dklen=32)
        return hmac.compare_digest(calc, base64.b64decode(dk))
    except Exception:
        return False


# Хэш для несуществующих пользователей: время ответа не выдаёт, есть ли такой логин
DUMMY_HASH = hash_password(secrets.token_urlsafe(16))


# =====================================================================
#  Модели запросов и ответов
# =====================================================================
class MovieCreate(BaseModel):
    title: str = Field(min_length=1, max_length=200)
    genre: str = Field(min_length=1, max_length=100)
    duration_minutes: int = Field(ge=1, le=1000)


class Movie(MovieCreate):
    id: int


class LoginRequest(BaseModel):
    username: str = Field(min_length=1, max_length=64)
    password: str = Field(min_length=1, max_length=128)


class UserCreate(BaseModel):
    username: str = Field(pattern=USERNAME_RE.pattern)
    password: str = Field(min_length=8, max_length=128)
    role: str


class UserUpdate(BaseModel):
    role: Optional[str] = None
    is_active: Optional[bool] = None
    password: Optional[str] = Field(default=None, min_length=8, max_length=128)


class RoleCreate(BaseModel):
    name: str = Field(pattern=ROLE_NAME_RE.pattern)
    permissions: List[str] = Field(min_length=1)


class AclRuleCreate(BaseModel):
    action: str = Field(pattern="^(allow|deny)$")
    cidr: str = Field(max_length=64)
    comment: Optional[str] = Field(default=None, max_length=200)


@dataclass
class Principal:
    uid: int
    username: str
    role: str
    permissions: frozenset


# =====================================================================
#  Старт и остановка
# =====================================================================
SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS movies (
    id SERIAL PRIMARY KEY,
    title TEXT NOT NULL,
    genre TEXT NOT NULL,
    duration_minutes INT NOT NULL
);
CREATE TABLE IF NOT EXISTS roles (
    name TEXT PRIMARY KEY,
    permissions TEXT[] NOT NULL,
    builtin BOOLEAN NOT NULL DEFAULT FALSE
);
CREATE TABLE IF NOT EXISTS users (
    id SERIAL PRIMARY KEY,
    username TEXT UNIQUE NOT NULL,
    password_hash TEXT NOT NULL,
    role TEXT NOT NULL REFERENCES roles(name),
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS acl_rules (
    id SERIAL PRIMARY KEY,
    action TEXT NOT NULL CHECK (action IN ('allow', 'deny')),
    cidr TEXT NOT NULL,
    comment TEXT,
    created_by TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
"""


async def init_schema():
    """Создаёт таблицы, встроенные роли и первого администратора.
    Под advisory lock: реплики стартуют одновременно, и без блокировки их DDL конфликтовали бы."""
    admin_hash = await asyncio.to_thread(hash_password, ADMIN_PASSWORD)
    async with db_pool.acquire() as conn:
        await conn.execute("SELECT pg_advisory_lock(727001)")
        try:
            await conn.execute(SCHEMA_SQL)
            for name, perms in BUILTIN_ROLES.items():
                # Встроенные роли всегда приводятся к описанию из кода; пользовательские не трогаем
                await conn.execute(
                    "INSERT INTO roles (name, permissions, builtin) VALUES ($1, $2, TRUE) "
                    "ON CONFLICT (name) DO UPDATE SET permissions = EXCLUDED.permissions WHERE roles.builtin",
                    name, perms)
            created = await conn.fetchval(
                "INSERT INTO users (username, password_hash, role) VALUES ($1, $2, 'admin') "
                "ON CONFLICT (username) DO NOTHING RETURNING id", ADMIN_USER, admin_hash)
            if created:
                seclog.info("bootstrap_admin_created username=%s", ADMIN_USER)
        finally:
            await conn.execute("SELECT pg_advisory_unlock(727001)")


@asynccontextmanager
async def lifespan(app: FastAPI):
    global db_pool, redis_client, rabbit_connection, rabbit_channel, rabbit_exchange

    # PostgreSQL
    db_pool = await asyncpg.create_pool(
        host=DB_HOST, port=DB_PORT,
        user=DB_USER, password=DB_PASSWORD,
        database=DB_NAME, min_size=2, max_size=10
    )
    await init_schema()
    await acl_refresh(force=True)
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


# =====================================================================
#  ACL: кому вообще разрешено обращаться к приложению (по IP-адресу клиента)
# =====================================================================
# Правила лежат в PostgreSQL (таблица acl_rules), поэтому общие для всех реплик и переживают
# перезапуск. Каждая реплика держит копию в памяти и обновляет её раз в ACL_CACHE_TTL секунд.
# Логика: 1) адрес подходит под любое правило deny -> 403;
#         2) если есть хотя бы одно правило allow, адрес обязан подойти под одно из них -> иначе 403;
#         3) правил нет -> обрабатываются все запросы.
_acl_rules: list = []           # [(action, ip_network, id)]
_acl_loaded_at = 0.0
_acl_lock = asyncio.Lock()


async def acl_refresh(force: bool = False):
    global _acl_rules, _acl_loaded_at
    if not force and time.monotonic() - _acl_loaded_at < ACL_CACHE_TTL:
        return
    async with _acl_lock:
        if not force and time.monotonic() - _acl_loaded_at < ACL_CACHE_TTL:
            return
        try:
            rows = await db_pool.fetch("SELECT id, action, cidr FROM acl_rules")
            _acl_rules = [(r["action"], ipaddress.ip_network(r["cidr"], strict=False), r["id"]) for r in rows]
        except Exception:
            # БД недоступна: работаем по последней известной копии, а не открываем доступ всем
            logger.exception("ACL refresh failed, using stale rules")
        _acl_loaded_at = time.monotonic()


def acl_decision(ip, rules) -> Optional[str]:
    """None - доступ разрешён, иначе причина отказа."""
    if any(a == "deny" and ip in net for a, net, _ in rules):
        return "deny-rule"
    allows = [net for a, net, _ in rules if a == "allow"]
    if allows and not any(ip in net for net in allows):
        return "not-in-allow-list"
    return None


def client_ip(request: Request):
    """IP клиента. X-Forwarded-For принимается только от доверенного прокси (HAProxy):
    иначе любой клиент мог бы подставить чужой адрес."""
    peer = ipaddress.ip_address(request.client.host if request.client else "0.0.0.0")
    if any(peer in net for net in TRUSTED_PROXIES):
        xff = request.headers.get("x-forwarded-for")
        if xff:
            for part in reversed([p.strip() for p in xff.split(",") if p.strip()]):
                try:
                    ip = ipaddress.ip_address(part)
                except ValueError:
                    break
                if not any(ip in net for net in TRUSTED_PROXIES):
                    return ip
    return peer


@app.middleware("http")
async def acl_middleware(request: Request, call_next):
    # /health открыт: его опрашивают HAProxy и Docker, наружу он ничего не раскрывает
    if request.url.path != "/health":
        await acl_refresh()
        ip = client_ip(request)
        reason = acl_decision(ip, _acl_rules)
        if reason:
            seclog.warning("acl_denied ip=%s reason=%s method=%s path=%s", ip, reason, request.method, request.url.path)
            return JSONResponse({"detail": "Access from this IP address is not allowed"}, status_code=403)
    return await call_next(request)


# Добавляется после ACL, значит оборачивает его снаружи: заголовок есть и у отказов
@app.middleware("http")
async def add_served_by_header(request: Request, call_next):
    response = await call_next(request)
    response.headers["X-Served-By"] = SERVED_BY
    return response


# =====================================================================
#  Аутентификация (токены в Redis) и авторизация (RBAC)
# =====================================================================
# Токен - случайная строка; в Redis лежит только её SHA-256 и данные пользователя на время жизни токена.
# Токены общие для всех реплик (Redis общий) и отзываются мгновенно: при смене роли, блокировке
# или смене пароля все токены пользователя удаляются (множество usess:<uid>).
def _token_key(token: str) -> str:
    return "sess:" + hashlib.sha256(token.encode()).hexdigest()


async def create_session(user) -> str:
    token = secrets.token_urlsafe(32)
    key = _token_key(token)
    perms = await db_pool.fetchval("SELECT permissions FROM roles WHERE name = $1", user["role"])
    data = {"uid": user["id"], "username": user["username"], "role": user["role"], "perms": list(perms or [])}
    pipe = redis_client.pipeline()
    pipe.setex(key, TOKEN_TTL, json.dumps(data))
    pipe.sadd(f"usess:{user['id']}", key)
    pipe.expire(f"usess:{user['id']}", TOKEN_TTL)
    await pipe.execute()
    return token


async def revoke_user_sessions(uid: int):
    keys = await redis_client.smembers(f"usess:{uid}")
    if keys:
        await redis_client.delete(*keys)
    await redis_client.delete(f"usess:{uid}")


async def authenticate(request: Request) -> Principal:
    auth = request.headers.get("authorization", "")
    scheme, _, token = auth.partition(" ")
    if scheme.lower() != "bearer" or not token:
        raise HTTPException(status_code=401, detail="Authentication required",
                            headers={"WWW-Authenticate": "Bearer"})
    raw = await redis_client.get(_token_key(token.strip()))
    if not raw:
        seclog.warning("invalid_token ip=%s path=%s", client_ip(request), request.url.path)
        raise HTTPException(status_code=401, detail="Invalid or expired token",
                            headers={"WWW-Authenticate": "Bearer"})
    d = json.loads(raw)
    return Principal(d["uid"], d["username"], d["role"], frozenset(d["perms"]))


def require(*needed: str):
    """Зависимость FastAPI: пускает только пользователя со всеми перечисленными правами."""
    async def dep(request: Request) -> Principal:
        principal = await authenticate(request)
        missing = [p for p in needed if p not in principal.permissions]
        if missing:
            seclog.warning("forbidden user=%s role=%s ip=%s need=%s path=%s",
                           principal.username, principal.role, client_ip(request), ",".join(needed), request.url.path)
            raise HTTPException(status_code=403, detail="Insufficient permissions")
        return principal
    return dep


# ---------- Вход и выход ----------
@app.post("/auth/login")
async def login(body: LoginRequest, request: Request):
    ip = client_ip(request)
    fail_key = f"loginfail:{body.username.lower()}:{ip}"
    fails = int(await redis_client.get(fail_key) or 0)
    if fails >= LOGIN_MAX_FAILS:
        seclog.warning("login_blocked username=%s ip=%s", body.username, ip)
        raise HTTPException(status_code=429, detail="Too many failed attempts, try again later",
                            headers={"Retry-After": str(LOGIN_FAIL_WINDOW)})
    user = await db_pool.fetchrow(
        "SELECT id, username, password_hash, role, is_active FROM users WHERE username = $1", body.username)
    # Хэш считается всегда (в отдельном потоке): и для неизвестного логина, и для заблокированного
    ok = await asyncio.to_thread(verify_password, body.password, user["password_hash"] if user else DUMMY_HASH)
    if not (user and ok and user["is_active"]):
        pipe = redis_client.pipeline()
        pipe.incr(fail_key)
        pipe.expire(fail_key, LOGIN_FAIL_WINDOW)
        await pipe.execute()
        seclog.warning("login_failed username=%s ip=%s", body.username, ip)
        raise HTTPException(status_code=401, detail="Invalid credentials")
    await redis_client.delete(fail_key)
    token = await create_session(user)
    seclog.info("login_ok username=%s role=%s ip=%s", user["username"], user["role"], ip)
    return {"access_token": token, "token_type": "bearer", "expires_in": TOKEN_TTL}


@app.post("/auth/logout", status_code=204)
async def logout(request: Request, principal: Principal = Depends(require())):
    token = request.headers["authorization"].partition(" ")[2].strip()
    key = _token_key(token)
    await redis_client.delete(key)
    await redis_client.srem(f"usess:{principal.uid}", key)
    seclog.info("logout username=%s", principal.username)


@app.get("/auth/me")
async def me(request: Request, principal: Principal = Depends(require())):
    return {"username": principal.username, "role": principal.role,
            "permissions": sorted(principal.permissions), "client_ip": str(client_ip(request))}


# ---------- Пользователи ----------
async def _role_exists(name: str) -> bool:
    return bool(await db_pool.fetchval("SELECT 1 FROM roles WHERE name = $1", name))


def _user_out(r) -> dict:
    return {"id": r["id"], "username": r["username"], "role": r["role"], "is_active": r["is_active"]}


@app.post("/users", status_code=201)
async def create_user(body: UserCreate, request: Request, who: Principal = Depends(require("users:manage"))):
    if not await _role_exists(body.role):
        raise HTTPException(status_code=422, detail=f"Unknown role: {body.role}")
    pw_hash = await asyncio.to_thread(hash_password, body.password)
    try:
        row = await db_pool.fetchrow(
            "INSERT INTO users (username, password_hash, role) VALUES ($1, $2, $3) "
            "RETURNING id, username, role, is_active", body.username, pw_hash, body.role)
    except asyncpg.UniqueViolationError:
        raise HTTPException(status_code=409, detail="Username already exists")
    seclog.info("user_created by=%s username=%s role=%s ip=%s", who.username, body.username, body.role, client_ip(request))
    return _user_out(row)


@app.get("/users")
async def list_users(_: Principal = Depends(require("users:read"))):
    rows = await db_pool.fetch("SELECT id, username, role, is_active FROM users ORDER BY id")
    return [_user_out(r) for r in rows]


@app.patch("/users/{user_id}")
async def update_user(user_id: int, body: UserUpdate, request: Request,
                      who: Principal = Depends(require("users:manage"))):
    target = await db_pool.fetchrow("SELECT id, username, role, is_active FROM users WHERE id = $1", user_id)
    if not target:
        raise HTTPException(status_code=404, detail="User not found")
    # Нельзя лишить прав или заблокировать самого себя: в системе всегда остаётся рабочий администратор
    if user_id == who.uid and (body.role not in (None, target["role"]) or body.is_active is False):
        raise HTTPException(status_code=409, detail="You cannot change your own role or deactivate yourself")
    if body.role is not None and not await _role_exists(body.role):
        raise HTTPException(status_code=422, detail=f"Unknown role: {body.role}")
    role = body.role if body.role is not None else target["role"]
    active = body.is_active if body.is_active is not None else target["is_active"]
    if body.password is not None:
        pw_hash = await asyncio.to_thread(hash_password, body.password)
        await db_pool.execute("UPDATE users SET password_hash = $1 WHERE id = $2", pw_hash, user_id)
    row = await db_pool.fetchrow(
        "UPDATE users SET role = $1, is_active = $2 WHERE id = $3 RETURNING id, username, role, is_active",
        role, active, user_id)
    # Старые токены несут старые права: отзываем их, пользователь входит заново
    await revoke_user_sessions(user_id)
    seclog.info("user_updated by=%s username=%s role=%s active=%s password_changed=%s ip=%s",
                who.username, row["username"], row["role"], row["is_active"], body.password is not None,
                client_ip(request))
    return _user_out(row)


@app.delete("/users/{user_id}", status_code=204)
async def delete_user(user_id: int, request: Request, who: Principal = Depends(require("users:manage"))):
    if user_id == who.uid:
        raise HTTPException(status_code=409, detail="You cannot delete yourself")
    row = await db_pool.fetchrow("DELETE FROM users WHERE id = $1 RETURNING username", user_id)
    if not row:
        raise HTTPException(status_code=404, detail="User not found")
    await revoke_user_sessions(user_id)
    seclog.info("user_deleted by=%s username=%s ip=%s", who.username, row["username"], client_ip(request))


# ---------- Роли и права ----------
@app.get("/permissions")
async def list_permissions(_: Principal = Depends(require("users:read"))):
    return PERMISSIONS


@app.get("/roles")
async def list_roles(_: Principal = Depends(require("users:read"))):
    rows = await db_pool.fetch("SELECT name, permissions, builtin FROM roles ORDER BY builtin DESC, name")
    return [{"name": r["name"], "permissions": sorted(r["permissions"]), "builtin": r["builtin"]} for r in rows]


@app.post("/roles", status_code=201)
async def create_role(body: RoleCreate, request: Request, who: Principal = Depends(require("roles:manage"))):
    unknown = sorted(set(body.permissions) - set(PERMISSIONS))
    if unknown:
        raise HTTPException(status_code=422, detail=f"Unknown permissions: {', '.join(unknown)}")
    perms = sorted(set(body.permissions))
    try:
        await db_pool.execute("INSERT INTO roles (name, permissions) VALUES ($1, $2)", body.name, perms)
    except asyncpg.UniqueViolationError:
        raise HTTPException(status_code=409, detail="Role already exists")
    seclog.info("role_created by=%s role=%s permissions=%s ip=%s", who.username, body.name, ",".join(perms), client_ip(request))
    return {"name": body.name, "permissions": perms, "builtin": False}


@app.delete("/roles/{name}", status_code=204)
async def delete_role(name: str, request: Request, who: Principal = Depends(require("roles:manage"))):
    role = await db_pool.fetchrow("SELECT builtin FROM roles WHERE name = $1", name)
    if not role:
        raise HTTPException(status_code=404, detail="Role not found")
    if role["builtin"]:
        raise HTTPException(status_code=409, detail="Built-in roles cannot be deleted")

    used = await db_pool.fetchval("SELECT 1 FROM users WHERE role = $1 LIMIT 1", name)
    if used:
        raise HTTPException(status_code=409, detail="Role is assigned to users")

    try:
        await db_pool.execute("DELETE FROM roles WHERE name = $1", name)
    except asyncpg.ForeignKeyViolationError:
        raise HTTPException(status_code=409, detail="Role is assigned to users")
    seclog.info("role_deleted by=%s role=%s ip=%s", who.username, name, client_ip(request))


# ---------- Управление ACL ----------
def _acl_out(r) -> dict:
    return {"id": r["id"], "action": r["action"], "cidr": r["cidr"], "comment": r["comment"],
            "created_by": r["created_by"]}


@app.get("/acl")
async def list_acl(request: Request, _: Principal = Depends(require("acl:read"))):
    rows = await db_pool.fetch("SELECT id, action, cidr, comment, created_by FROM acl_rules ORDER BY id")
    return {"your_ip": str(client_ip(request)), "rules": [_acl_out(r) for r in rows]}


@app.post("/acl", status_code=201)
async def add_acl_rule(body: AclRuleCreate, request: Request, who: Principal = Depends(require("acl:manage"))):
    try:
        net = ipaddress.ip_network(body.cidr, strict=False)
    except ValueError:
        raise HTTPException(status_code=422, detail="cidr must be an IP address or network, e.g. 10.10.1.0/28")
    # Защита от самоблокировки: правило не должно закрыть доступ самому администратору
    ip = client_ip(request)
    rows = await db_pool.fetch("SELECT id, action, cidr FROM acl_rules")
    future = [(r["action"], ipaddress.ip_network(r["cidr"], strict=False), r["id"]) for r in rows]
    future.append((body.action, net, 0))
    if acl_decision(ip, future):
        raise HTTPException(status_code=409, detail=f"Rule would block your own address {ip}")
    row = await db_pool.fetchrow(
        "INSERT INTO acl_rules (action, cidr, comment, created_by) VALUES ($1, $2, $3, $4) "
        "RETURNING id, action, cidr, comment, created_by", body.action, str(net), body.comment, who.username)
    await acl_refresh(force=True)
    seclog.warning("acl_rule_added by=%s action=%s cidr=%s ip=%s", who.username, body.action, net, ip)
    return {**_acl_out(row), "note": f"applies on all replicas within {ACL_CACHE_TTL:g} s"}


@app.delete("/acl/{rule_id}", status_code=204)
async def delete_acl_rule(rule_id: int, request: Request, who: Principal = Depends(require("acl:manage"))):
    # Удаление правила allow тоже может закрыть доступ самому администратору (останутся только чужие allow)
    ip = client_ip(request)
    rows = await db_pool.fetch("SELECT id, action, cidr FROM acl_rules")
    left = [(r["action"], ipaddress.ip_network(r["cidr"], strict=False), r["id"]) for r in rows if r["id"] != rule_id]
    if len(left) < len(rows) and acl_decision(ip, left):
        raise HTTPException(status_code=409, detail=f"Deleting this rule would block your own address {ip}")
    row = await db_pool.fetchrow("DELETE FROM acl_rules WHERE id = $1 RETURNING action, cidr", rule_id)
    if not row:
        raise HTTPException(status_code=404, detail="Rule not found")
    await acl_refresh(force=True)
    seclog.warning("acl_rule_deleted by=%s action=%s cidr=%s ip=%s", who.username, row["action"], row["cidr"], ip)


# =====================================================================
#  Бизнес-логика
# =====================================================================
# ---------- СЦЕНАРИЙ 1: ЗАПИСЬ ----------
@app.post("/movies", response_model=Movie, status_code=201)
async def create_movie(movie: MovieCreate, _: Principal = Depends(require("movies:write"))):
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

    return Movie(id=movie_id, **movie.model_dump())


# ---------- СЦЕНАРИЙ 2: ЧТЕНИЕ (Cache-Aside) ----------
@app.get("/movies/{movie_id}", response_model=Movie)
async def get_movie(movie_id: int, _: Principal = Depends(require("movies:read"))):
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
    await redis_client.setex(cache_key, CACHE_TTL, json.dumps(movie.model_dump()))
    logger.info(f" Cache MISS. Read from DB and saved to Redis (TTL={CACHE_TTL}s)")

    return movie


@app.get("/movies", response_model=List[Movie])
async def list_movies(_: Principal = Depends(require("movies:read"))):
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
