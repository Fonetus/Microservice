#!/bin/bash
set -e
cd "$(dirname "$0")"

# ---------- Настройки из .env ----------
# Переменные, заданные в командной строке (REPLICAS=1 ./run.sh), важнее значений из .env
CLI_REPLICAS=${REPLICAS-}; CLI_LB=${LB_ALGORITHM-}; CLI_CPUS=${APP_CPUS-}; CLI_MEM=${APP_MEMORY-}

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

# Параметры балансировки (значения по умолчанию)
REPLICAS=${CLI_REPLICAS:-${REPLICAS:-3}}              # число реплик booking-service
LB_ALGORITHM=${CLI_LB:-${LB_ALGORITHM:-roundrobin}}   # алгоритм HAProxy
APP_CPUS=${CLI_CPUS:-${APP_CPUS:-0.5}}                # лимит CPU на одну реплику
APP_MEMORY=${CLI_MEM:-${APP_MEMORY:-256m}}            # лимит памяти на одну реплику

if ! [[ "$REPLICAS" =~ ^[1-9]$ ]]; then echo "!!! REPLICAS должно быть числом от 1 до 9 (сейчас: $REPLICAS)"; exit 1; fi
case "$LB_ALGORITHM" in roundrobin|leastconn|random|source) ;; *) echo "!!! LB_ALGORITHM: roundrobin, leastconn, random или source (сейчас: $LB_ALGORITHM)"; exit 1;; esac

echo "Реплик: $REPLICAS, алгоритм: $LB_ALGORITHM, лимиты реплики: $APP_CPUS CPU / $APP_MEMORY"

# Генерация TLS сертификатов (если нет)
if [ ! -f certs/server.pem ]; then
  echo "Генерация TLS сертификатов..."
  mkdir -p certs

  # CA
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout certs/ca.key -out certs/ca.crt \
    -days 365 -subj "/CN=Cinema Booking CA" 2>/dev/null

  # Сертификат сервера
  openssl req -newkey rsa:2048 -nodes \
    -keyout certs/server.key -out certs/server.csr \
    -subj "/CN=cinema.local" 2>/dev/null

  openssl x509 -req -in certs/server.csr \
    -CA certs/ca.crt -CAkey certs/ca.key -CAcreateserial \
    -out certs/server.crt -days 365 \
    -extfile <(printf "subjectAltName=DNS:cinema.local,DNS:localhost,IP:127.0.0.1") 2>/dev/null

  # Объединить для HAProxy
  cat certs/server.crt certs/server.key > certs/server.pem
  chmod 600 certs/server.key certs/ca.key
  echo "!!! Сертификаты сгенерированы"
fi

# Ждёт, пока команда завершится успешно (не дольше 180 секунд)
wait_for() {
  local name=$1; shift
  echo "Ждём готовности: $name ..."
  for _ in $(seq 1 90); do
    if "$@" >/dev/null 2>&1; then echo "  $name готов"; return 0; fi
    sleep 2
  done
  echo "!!! $name не стал доступен за 180 секунд"; docker logs --tail 30 "${name%% *}" || true
  exit 1
}
# Проверка /health по адресу изнутри контейнера приложения (curl на хосте не нужен)
app_health() { docker exec "$1" python -c "import urllib.request; urllib.request.urlopen('$2', timeout=2)"; }

# ---------- Очистка, сети, том ----------
for c in cinema_haproxy cinema_booking_app cinema_booking_app_{1..9} cinema_postgres cinema_redis cinema_rabbitmq; do
  docker rm -f "$c" >/dev/null 2>&1 || true
done

docker network rm cinema_public_net cinema_internal_net cinema_data_net 2>/dev/null || true
docker network create --driver bridge --subnet 10.10.1.0/28 cinema_public_net     # Public Zone: HAProxy
docker network create --driver bridge --subnet 10.10.2.0/28 cinema_internal_net   # Internal Zone: реплики
docker network create --driver bridge --subnet 10.10.3.0/28 cinema_data_net       # Data Zone: хранилища

docker volume create postgres_data 2>/dev/null || true
mkdir -p backups   # бэкапы хранятся на хосте и переживают удаление контейнера

# ---------- IP-план ----------
# Public:   HAProxy                 10.10.1.2
# Internal: реплика i               10.10.2.(1+i)   (.2 ... .10), HAProxy 10.10.2.14
# Data:     postgres .2, redis .3, rabbitmq .4; реплика i 10.10.3.(4+i) (.5 ... .13)
APP_DATA_IPS=()
for i in $(seq 1 "$REPLICAS"); do APP_DATA_IPS+=("10.10.3.$((4 + i))"); done
DROP_APPS="${APP_DATA_IPS[*]}"

# Входящие правила хранилища: TCP на порт сервиса и ICMP только от реплик приложения
fw_allow_in() {
  local port=$1 extra=$2 rules="" ip
  for ip in "${APP_DATA_IPS[@]}"; do rules+="tcp:${port}:${ip} icmp::${ip} "; done
  echo "${rules}${extra}"
}

# ---------- Образы зоны данных (с iptables, собираются один раз) ----------
docker build -q --build-arg BASE_IMAGE=postgres:15            -t cinema_postgres_fw data/
docker build -q --build-arg BASE_IMAGE=redis:7                -t cinema_redis_fw    data/
docker build -q --build-arg BASE_IMAGE=rabbitmq:3-management  -t cinema_rabbitmq_fw data/

# Исходящие: хранилищу запрещены Internal, все реплики приложения и соседние хранилища.
# Входящие: только от реплик приложения на порт сервиса; остальное DROP.
# Порты хранилищ на хост НЕ публикуются (кроме консоли RabbitMQ, только на 127.0.0.1).

docker run -d \
  --name cinema_postgres \
  --network cinema_data_net --ip 10.10.3.2 \
  -e POSTGRES_USER="$DB_USER" -e POSTGRES_PASSWORD="$DB_PASSWORD" -e POSTGRES_DB="$DB_NAME" \
  -e FW_DROP_OUT="10.10.2.0/28 $DROP_APPS 10.10.3.3 10.10.3.4" \
  -e FW_ALLOW_IN="$(fw_allow_in 5432)" \
  -v postgres_data:/var/lib/postgresql/data \
  -v "$(pwd)/backups:/backups" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_postgres_fw postgres

docker run -d \
  --name cinema_redis \
  --network cinema_data_net --ip 10.10.3.3 \
  -e FW_DROP_OUT="10.10.2.0/28 $DROP_APPS 10.10.3.2 10.10.3.4" \
  -e FW_ALLOW_IN="$(fw_allow_in 6379)" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_redis_fw redis-server

docker run -d \
  --name cinema_rabbitmq \
  --network cinema_data_net --ip 10.10.3.4 \
  -p 127.0.0.1:15672:15672 \
  -e RABBITMQ_DEFAULT_USER="$RABBITMQ_USER" -e RABBITMQ_DEFAULT_PASS="$RABBITMQ_PASS" \
  -e FW_DROP_OUT="10.10.2.0/28 $DROP_APPS 10.10.3.2 10.10.3.3" \
  -e FW_ALLOW_IN="$(fw_allow_in 5672 'tcp:15672:any')" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_rabbitmq_fw rabbitmq-server

# ---------- Ожидание хранилищ ----------
wait_for cinema_postgres docker exec cinema_postgres pg_isready -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME"
wait_for cinema_redis    docker exec cinema_redis redis-cli ping
wait_for cinema_rabbitmq docker exec cinema_rabbitmq rabbitmq-diagnostics -q ping

# ---------- Реплики приложения (Internal Zone) ----------
docker build -t cinema_booking_app .

# Каждая реплика: своё имя и hostname (он попадает в заголовок X-Served-By), лимиты CPU и памяти,
# порт на хост не публикуется - снаружи реплики доступны только через HAProxy.
# Контейнер создаём, подключаем вторую сеть и только потом запускаем: нет гонки при старте.
for i in $(seq 1 "$REPLICAS"); do
  name="cinema_booking_app_$i"
  docker create \
    --name "$name" --hostname "$name" \
    --network cinema_internal_net --ip "10.10.2.$((1 + i))" \
    --cpus "$APP_CPUS" --memory "$APP_MEMORY" \
    -e DB_HOST=10.10.3.2 -e REDIS_HOST=10.10.3.3 -e RABBITMQ_HOST=10.10.3.4 \
    -e DB_USER="$DB_USER" -e DB_PASSWORD="$DB_PASSWORD" -e DB_NAME="$DB_NAME" \
    -e RABBITMQ_USER="$RABBITMQ_USER" -e RABBITMQ_PASS="$RABBITMQ_PASS" \
    -e JWT_SECRET="$JWT_SECRET" \
    --restart always \
    cinema_booking_app >/dev/null
  docker network connect --ip "10.10.3.$((4 + i))" cinema_data_net "$name"
done

# Первая реплика стартует одна и создаёт таблицу movies; остальные запускаются после неё,
# чтобы одновременные CREATE TABLE не конфликтовали.
docker start cinema_booking_app_1 >/dev/null
wait_for cinema_booking_app_1 app_health cinema_booking_app_1 http://127.0.0.1:8000/health
for i in $(seq 2 "$REPLICAS"); do docker start "cinema_booking_app_$i" >/dev/null; done
for i in $(seq 2 "$REPLICAS"); do
  wait_for "cinema_booking_app_$i" app_health "cinema_booking_app_$i" http://127.0.0.1:8000/health
done

# ---------- HAProxy (Public Zone) ----------
SERVERS=""
for i in $(seq 1 "$REPLICAS"); do SERVERS+="    server app$i 10.10.2.$((1 + i)):8000"$'\n'; done
SERVERS=${SERVERS%$'\n'}
TPL=$(<haproxy/haproxy.cfg.tpl)
TPL=${TPL//__BALANCE__/$LB_ALGORITHM}
TPL=${TPL//__SERVERS__/$SERVERS}
printf '%s\n' "$TPL" > haproxy/haproxy.generated.cfg

# Проверяем конфиг до запуска: ошибка в нём не должна оставить систему без входа
docker run --rm \
  -v "$(pwd)/haproxy/haproxy.generated.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
  -v "$(pwd)/certs:/usr/local/etc/haproxy/certs:ro" \
  haproxy:2.8-alpine haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg

docker create \
  --name cinema_haproxy \
  --network cinema_public_net --ip 10.10.1.2 \
  -p 8000:8000 -p 127.0.0.1:8404:8404 \
  -v "$(pwd)/certs:/usr/local/etc/haproxy/certs:ro" \
  -v "$(pwd)/haproxy/haproxy.generated.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
  --restart always \
  haproxy:2.8-alpine >/dev/null
docker network connect --ip 10.10.2.14 cinema_internal_net cinema_haproxy
docker start cinema_haproxy >/dev/null

# Проверка всей цепочки: HAProxy -> реплика -> /health (сначала HAProxy должен признать реплики живыми)
wait_for cinema_haproxy docker exec cinema_booking_app_1 python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2)"

docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
echo ""
echo "API:                 https://localhost:8000   (через HAProxy, TLS)"
echo "Статистика HAProxy:  https://localhost:8404/stats"
echo "Нагрузочный тест:    ./loadtest.sh 30 50 мой_сценарий"
