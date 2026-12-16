#!/bin/bash
set -e
cd "$(dirname "$0")"

# ---------- Настройки из .env ----------
if [ ! -f .env ]; then
  cp .env.example .env
  echo "!!! Создан .env из .env.example. Задайте свои пароли и запустите run.sh снова."
  exit 1
fi
set -a
. <(tr -d '\r' < .env)
set +a
: "${DB_USER:?нужно задать DB_USER в .env}" "${DB_PASSWORD:?нужно задать DB_PASSWORD в .env}" "${DB_NAME:?нужно задать DB_NAME в .env}"
: "${RABBITMQ_USER:?нужно задать RABBITMQ_USER в .env}" "${RABBITMQ_PASS:?нужно задать RABBITMQ_PASS в .env}"

# Ждёт, пока команда завершится успешно (не дольше 180 секунд)
wait_for() {
  local name=$1; shift
  echo "Ждём готовности: $name ..."
  for _ in $(seq 1 90); do
    if "$@" >/dev/null 2>&1; then echo "  $name готов"; return 0; fi
    sleep 2
  done
  echo "!!! $name не стал доступен за 180 секунд"; docker logs --tail 30 "$name" || true
  exit 1
}

# ---------- Очистка, сети, том ----------
docker rm -f cinema_postgres cinema_redis cinema_rabbitmq cinema_booking_app 2>/dev/null || true

docker network rm cinema_data_net cinema_internal_net 2>/dev/null || true
docker network create --driver bridge --subnet 10.10.3.0/28 cinema_data_net
docker network create --driver bridge --subnet 10.10.2.0/28 cinema_internal_net

docker volume create postgres_data 2>/dev/null || true
mkdir -p backups   # бэкапы хранятся на хосте и переживают удаление контейнера

# ---------- Образы зоны данных (с iptables, собираются один раз) ----------
docker build -q --build-arg BASE_IMAGE=postgres:15            -t cinema_postgres_fw data/
docker build -q --build-arg BASE_IMAGE=redis:7                -t cinema_redis_fw    data/
docker build -q --build-arg BASE_IMAGE=rabbitmq:3-management  -t cinema_rabbitmq_fw data/

# Адреса: postgres 10.10.3.2, redis 10.10.3.3, rabbitmq 10.10.3.4,
#         приложение в зоне данных 10.10.3.5, зона Internal 10.10.2.0/28.
# Исходящие: хранилищу запрещены Internal, приложение (10.10.3.5) и соседи.
# Входящие: только от приложения (10.10.3.5) на порт сервиса; остальное DROP.
# Порты хранилищ на хост НЕ публикуются (кроме консоли RabbitMQ, только на 127.0.0.1).

docker run -d \
  --name cinema_postgres \
  --network cinema_data_net --ip 10.10.3.2 \
  -e POSTGRES_USER="$DB_USER" -e POSTGRES_PASSWORD="$DB_PASSWORD" -e POSTGRES_DB="$DB_NAME" \
  -e FW_DROP_OUT="10.10.2.0/28 10.10.3.5 10.10.3.3 10.10.3.4" \
  -e FW_ALLOW_IN="tcp:5432:10.10.3.5 icmp::10.10.3.5" \
  -v postgres_data:/var/lib/postgresql/data \
  -v "$(pwd)/backups:/backups" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_postgres_fw postgres

docker run -d \
  --name cinema_redis \
  --network cinema_data_net --ip 10.10.3.3 \
  -e FW_DROP_OUT="10.10.2.0/28 10.10.3.5 10.10.3.2 10.10.3.4" \
  -e FW_ALLOW_IN="tcp:6379:10.10.3.5 icmp::10.10.3.5" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_redis_fw redis-server

docker run -d \
  --name cinema_rabbitmq \
  --network cinema_data_net --ip 10.10.3.4 \
  -p 127.0.0.1:15672:15672 \
  -e RABBITMQ_DEFAULT_USER="$RABBITMQ_USER" -e RABBITMQ_DEFAULT_PASS="$RABBITMQ_PASS" \
  -e FW_DROP_OUT="10.10.2.0/28 10.10.3.5 10.10.3.2 10.10.3.3" \
  -e FW_ALLOW_IN="tcp:5672:10.10.3.5 tcp:15672:any icmp::10.10.3.5" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_rabbitmq_fw rabbitmq-server

# ---------- Ожидание хранилищ (вместо sleep 60) ----------
wait_for cinema_postgres docker exec cinema_postgres pg_isready -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME"
wait_for cinema_redis    docker exec cinema_redis redis-cli ping
wait_for cinema_rabbitmq docker exec cinema_rabbitmq rabbitmq-diagnostics -q ping

# ---------- Приложение ----------
docker build -t cinema_booking_app .

# Сначала создаём контейнер, подключаем вторую сеть и только потом запускаем:
# приложение сразу стартует с доступом к обеим зонам (нет гонки при старте).
docker create \
  --name cinema_booking_app \
  --network cinema_internal_net --ip 10.10.2.2 \
  -p 8000:8000 \
  -e DB_HOST=10.10.3.2 -e REDIS_HOST=10.10.3.3 -e RABBITMQ_HOST=10.10.3.4 \
  -e DB_USER="$DB_USER" -e DB_PASSWORD="$DB_PASSWORD" -e DB_NAME="$DB_NAME" \
  -e RABBITMQ_USER="$RABBITMQ_USER" -e RABBITMQ_PASS="$RABBITMQ_PASS" \
  --restart always \
  cinema_booking_app

docker network connect --ip 10.10.3.5 cinema_data_net cinema_booking_app
docker start cinema_booking_app

docker ps --format "table {{.Names}}\t{{.Status}}"
