#!/bin/bash
set -e
cd "$(dirname "$0")"

# ---------- Настройки из .env ----------
# Переменные, заданные в командной строке (REPLICAS=1 ./run.sh), важнее значений из .env
CLI_REPLICAS=${REPLICAS-}; CLI_LB=${LB_ALGORITHM-}; CLI_CPUS=${APP_CPUS-}; CLI_MEM=${APP_MEMORY-}

# Проверка наличия .env
# Если .env нет, скрипт создаёт его из шаблона и сразу завершается, чтобы пользователь сначала поменял пароли.
if [ ! -f .env ]; then
  cp .env.example .env
  echo "!!! Создан .env из .env.example. Задайте свои пароли и запустите run.sh снова."
  exit 1
fi
# Чтение .env
set -a
. <(tr -d '\r' < .env)
set +a
# Проверка обязательных переменных
: "${DB_USER:?нужно задать DB_USER в .env}" "${DB_PASSWORD:?нужно задать DB_PASSWORD в .env}" "${DB_NAME:?нужно задать DB_NAME в .env}"
: "${RABBITMQ_USER:?нужно задать RABBITMQ_USER в .env}" "${RABBITMQ_PASS:?нужно задать RABBITMQ_PASS в .env}"
: "${ADMIN_PASSWORD:?нужно задать ADMIN_PASSWORD в .env (пароль первого администратора приложения)}"
ADMIN_USER=${ADMIN_USER:-admin}
if [ "${#ADMIN_PASSWORD}" -lt 8 ]; then echo "!!! ADMIN_PASSWORD короче 8 символов"; exit 1; fi
if grep -q '^[A-Z_]*=change_me' .env; then echo "!!! В .env остались значения change_me_*: для учебного стенда можно, для чего-то реального - нельзя."; fi

# ---------- Сертификаты TLS (ДЗ 7) ----------
# Если сертификатов ещё нет, создаём учебный CA и два сертификата (certs/pki.sh). Они лежат в certs/live
# и монтируются в контейнеры только на чтение. Приватный ключ CA (certs/ca) в контейнеры не попадает.
if [ ! -f certs/live/edge.pem ] || [ ! -f certs/live/app.crt ]; then
  echo "Сертификатов нет: создаём CA и сертификаты (certs/pki.sh init)"
  bash ./certs/pki.sh init
fi
# Мониторинг ИБ: Elasticsearch принимает соединения Kibana и Filebeat только по TLS (сертификат siem)
if [ ! -f certs/live/siem.crt ]; then
  echo "Нет сертификата siem: выпускаем (certs/pki.sh issue siem)"
  bash ./certs/pki.sh issue siem
fi

PY_BIN=$(command -v python3 || command -v python) || { echo "!!! Нужен python3 на хосте"; exit 1; }
# Секрет: из .env, а если там нет - из siem/.secrets/<ИМЯ> (создаётся один раз и дальше не меняется:
# пароль elastic и ключ шифрования Kibana должны быть постоянными, они хранятся в томах).
# Получить секрет $1 и экспортировать его как переменную с тем же именем
secret() {
  local var=$1 f="siem/.secrets/$1"
  if [ -z "${!var:-}" ]; then
    mkdir -p siem/.secrets && chmod 700 siem/.secrets
    [ -s "$f" ] || { "$PY_BIN" -c 'import secrets; print(secrets.token_hex(24))' > "$f"; chmod 600 "$f"; }
    printf -v "$var" '%s' "$(tr -d '\r\n' < "$f")"
  fi
  export "${var?}"
}
random_secret() { "$PY_BIN" -c 'import secrets; print(secrets.token_hex(16))'; }

# Параметры балансировки (значения по умолчанию)
REPLICAS=${CLI_REPLICAS:-${REPLICAS:-3}}              # число реплик booking-service
LB_ALGORITHM=${CLI_LB:-${LB_ALGORITHM:-roundrobin}}   # алгоритм HAProxy
APP_CPUS=${CLI_CPUS:-${APP_CPUS:-0.5}}                # лимит CPU на одну реплику
APP_MEMORY=${CLI_MEM:-${APP_MEMORY:-256m}}            # лимит памяти на одну реплику
WAF_IMAGE=${WAF_IMAGE:-owasp/modsecurity-crs:nginx}    # ДЗ 8: NGINX + ModSecurity + OWASP CRS
# Windows/Hyper-V Often резервирует 8404 и 8443 (см. netsh interface ipv4 show excludedportrange),
# поэтому хостовые порты по умолчанию безопасные; внутри контейнеров порты остаются 8404/8443.
HOST_WAF_PORT=${HOST_WAF_PORT:-18443}
HOST_STATS_PORT=${HOST_STATS_PORT:-18404}
HOST_PROM_PORT=${HOST_PROM_PORT:-19090}     # ДЗ 9: Prometheus UI, только 127.0.0.1
HOST_GRAFANA_PORT=${HOST_GRAFANA_PORT:-13000}  # Grafana, только 127.0.0.1
HOST_KIBANA_PORT=${HOST_KIBANA_PORT:-15601}    # Kibana (мониторинг ИБ), только 127.0.0.1
SIEM=${SIEM:-1}                                # SIEM=0 ./run.sh - без ELK (если мало памяти)

# Не больше 7: в подсетях /28 адреса .12-.14 заняты экспортерами и Prometheus (см. IP-план ниже)
if ! [[ "$REPLICAS" =~ ^[1-7]$ ]]; then echo "!!! REPLICAS должно быть числом от 1 до 7 (сейчас: $REPLICAS)"; exit 1; fi
case "$LB_ALGORITHM" in roundrobin|leastconn|random|source) ;; *) echo "!!! LB_ALGORITHM: roundrobin, leastconn, random или source (сейчас: $LB_ALGORITHM)"; exit 1;; esac

echo "Реплик: $REPLICAS, алгоритм: $LB_ALGORITHM, лимиты реплики: $APP_CPUS CPU / $APP_MEMORY"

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
# То же для медленно стартующих сервисов (Elasticsearch, Kibana): до 5 минут
wait_for_slow() {
  local name=$1; shift
  echo "Ждём готовности: $name (до 5 минут) ..."
  for _ in $(seq 1 100); do
    if "$@" >/dev/null 2>&1; then echo "  $name готов"; return 0; fi
    sleep 3
  done
  echo "!!! $name не стал доступен за 5 минут"; docker logs --tail 40 "$name" || true
  exit 1
}
# Проверка /health по HTTPS изнутри контейнера приложения (curl на хосте не нужен).
# Цепочка проверяется по нашему CA; имя хоста не сверяется (обращаемся по IP внутренней сети).
app_health() {
  docker exec "$1" python -c "import ssl,urllib.request as u; c=ssl.create_default_context(cafile='/certs/ca.crt'); c.check_hostname=False; u.urlopen('$2', timeout=2, context=c)"
}
# ДЗ 8: проверка публичного входа через WAF из временного клиента в Public Zone.
# /healthz отвечает сам nginx WAF, без обращения к бэкенду.
waf_health() {
  docker run --rm --network cinema_public_net --ip 10.10.1.7 \
    -v "$(pwd)/certs/live:/certs:ro" --entrypoint python cinema_booking_app -c \
    "import ssl,urllib.request as u; c=ssl.create_default_context(cafile='/certs/ca.crt'); c.check_hostname=False; u.urlopen('https://10.10.1.3:8443/healthz', timeout=3, context=c)"
}

# ---------- Очистка, сети, том ----------
# удаление старых контейнеров. || true стоит потому, что контейнера может уже и не быть
for c in cinema_haproxy cinema_waf cinema_booking_app cinema_booking_app_{1..9} cinema_postgres cinema_redis cinema_rabbitmq \
         cinema_prometheus cinema_node_exporter cinema_postgres_exporter cinema_redis_exporter cinema_nginx_exporter \
         cinema_cadvisor cinema_grafana cinema_elasticsearch cinema_kibana cinema_filebeat cinema_logshipper; do
  docker rm -f "$c" >/dev/null 2>&1 || true
done

# 5 изолированных bridge-сетей - по одной на зону
docker network rm cinema_public_net cinema_internal_net cinema_data_net cinema_monitor_net cinema_log_net 2>/dev/null || true
docker network create --driver bridge --subnet 10.10.1.0/28 cinema_public_net     # Public Zone: HAProxy
docker network create --driver bridge --subnet 10.10.2.0/28 cinema_internal_net   # Internal Zone: реплики
docker network create --driver bridge --subnet 10.10.3.0/28 cinema_data_net       # Data Zone: хранилища
docker network create --driver bridge --subnet 10.10.4.0/28 cinema_monitor_net    # Monitor Zone: Prometheus, экспортеры, Grafana
docker network create --driver bridge --subnet 10.10.5.0/28 cinema_log_net        # Log Zone: Elasticsearch, Kibana, Filebeat

# создание томов. Тома сохраняют данные между перезапусками
docker volume create postgres_data 2>/dev/null || true
docker volume create prometheus_data 2>/dev/null || true
docker volume create grafana_data 2>/dev/null || true
mkdir -p backups   # бэкапы хранятся на хосте и переживают удаление контейнера

# ---------- IP-план ----------
# Public:   HAProxy 10.10.1.2 (только внутренний frontend), WAF 10.10.1.3 (публичный вход)
# Internal: реплика i 10.10.2.(1+i) (.2 ... .8), WAF .11, nginx-exporter .12, Prometheus .13, HAProxy .14
# Data:     postgres .2, redis .3, rabbitmq .4; реплика i 10.10.3.(4+i) (.5 ... .11),
#           postgres-exporter .12, redis-exporter .13, Prometheus .14
#           (раньше экспортеры стояли на .6/.7 и при REPLICAS>=2 конфликтовали с адресами реплик 2 и 3)
# Monitor:  Prometheus .2, node-exporter .3, cAdvisor .4, postgres-exporter .5, redis-exporter .6,
#           nginx-exporter .7, Grafana .8
# Log:      Elasticsearch .2, Kibana .3, Filebeat .4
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
  -e FW_DROP_OUT="10.10.2.0/28 10.10.4.0/28 10.10.5.0/28 $DROP_APPS 10.10.3.3 10.10.3.4 10.10.3.12 10.10.3.13 10.10.3.14" \
  -e FW_ALLOW_IN="$(fw_allow_in 5432 'tcp:5432:10.10.3.12')" \
  -v postgres_data:/var/lib/postgresql/data \
  -v "$(pwd)/backups:/backups" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_postgres_fw postgres

docker run -d \
  --name cinema_redis \
  --network cinema_data_net --ip 10.10.3.3 \
  -e FW_DROP_OUT="10.10.2.0/28 10.10.4.0/28 10.10.5.0/28 $DROP_APPS 10.10.3.2 10.10.3.4 10.10.3.12 10.10.3.13 10.10.3.14" \
  -e FW_ALLOW_IN="$(fw_allow_in 6379 'tcp:6379:10.10.3.13')" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_redis_fw redis-server

docker run -d \
  --name cinema_rabbitmq \
  --network cinema_data_net --ip 10.10.3.4 \
  -p 127.0.0.1:15672:15672 \
  -e RABBITMQ_DEFAULT_USER="$RABBITMQ_USER" -e RABBITMQ_DEFAULT_PASS="$RABBITMQ_PASS" \
  -e FW_DROP_OUT="10.10.2.0/28 10.10.4.0/28 10.10.5.0/28 $DROP_APPS 10.10.3.2 10.10.3.3 10.10.3.12 10.10.3.13 10.10.3.14" \
  -e FW_ALLOW_IN="$(fw_allow_in 5672 'tcp:15672:any tcp:15692:10.10.3.14')" \
  --restart always \
  --cap-add NET_ADMIN \
  cinema_rabbitmq_fw rabbitmq-server

# ---------- Ожидание хранилищ ----------
wait_for cinema_postgres docker exec cinema_postgres pg_isready -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME"
wait_for cinema_redis    docker exec cinema_redis redis-cli ping
wait_for cinema_rabbitmq docker exec cinema_rabbitmq rabbitmq-diagnostics -q ping
# ДЗ 9: встроенный exporter RabbitMQ слушает 15692. Плагин включается при каждом
# запуске: контейнеры создаются заново, изменения его конфигурации не переживают.
docker exec cinema_rabbitmq rabbitmq-plugins enable rabbitmq_prometheus >/dev/null

# Мониторинг PostgreSQL: отдельная роль только для чтения статистики (встроенная роль pg_monitor),
# а не владелец БД приложения. Пароль новый при каждом запуске: exporter тоже создаётся заново.
export PG_MONITOR_PASSWORD; PG_MONITOR_PASSWORD=$(random_secret)
docker exec -i -e PG_MONITOR_PASSWORD cinema_postgres psql -q -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" >/dev/null <<'SQL'
\getenv pw PG_MONITOR_PASSWORD
SELECT 'CREATE ROLE cinema_monitor LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cinema_monitor') \gexec
SELECT format('ALTER ROLE cinema_monitor WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE CONNECTION LIMIT 3 PASSWORD %L', :'pw') \gexec
GRANT pg_monitor TO cinema_monitor;
SQL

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
    -e ADMIN_USER="$ADMIN_USER" -e ADMIN_PASSWORD="$ADMIN_PASSWORD" \
    -e TRUSTED_PROXIES=10.10.2.14 \
    -v "$(pwd)/certs/live:/certs:ro" \
    --restart always \
    cinema_booking_app >/dev/null
  docker network connect --ip "10.10.3.$((4 + i))" cinema_data_net "$name"
done

# Первая реплика стартует одна и создаёт таблицы, роли и первого администратора; остальные
# запускаются после неё (одновременный старт тоже безопасен: схема создаётся под advisory lock).
docker start cinema_booking_app_1 >/dev/null
wait_for cinema_booking_app_1 app_health cinema_booking_app_1 https://127.0.0.1:8000/health
for i in $(seq 2 "$REPLICAS"); do docker start "cinema_booking_app_$i" >/dev/null; done
for i in $(seq 2 "$REPLICAS"); do
  wait_for "cinema_booking_app_$i" app_health "cinema_booking_app_$i" https://127.0.0.1:8000/health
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
docker run --rm -v "$(pwd)/haproxy/haproxy.generated.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
  -v "$(pwd)/certs/live:/certs:ro" \
  haproxy:2.8-alpine haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg

docker create \
  --name cinema_haproxy \
  --network cinema_public_net --ip 10.10.1.2 \
  -p 127.0.0.1:${HOST_STATS_PORT}:8404 \
  -v "$(pwd)/haproxy/haproxy.generated.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
  -v "$(pwd)/certs/live:/certs:ro" \
  --restart always \
  haproxy:2.8-alpine >/dev/null
docker network connect --ip 10.10.2.14 cinema_internal_net cinema_haproxy
docker start cinema_haproxy >/dev/null

# ---------- WAF (ДЗ 8): публичный вход, NGINX + ModSecurity + OWASP CRS ----------
# WAF завершает TLS клиента, применяет лимит 10 req/min (ip -> nginx limit_req)
# и свои SecRule поверх CRS. Дальше запрос идёт на HAProxy по TLS с проверкой его
# сертификата по нашему CA; балансировка и mTLS до реплик остаются за HAProxy.
# Шаблоны nginx и файл правил монтируются только на чтение; certs/live - тоже.
docker create \
  --name cinema_waf \
  --network cinema_public_net --ip 10.10.1.3 \
  -p ${HOST_WAF_PORT}:8443 \
  -v "$(pwd)/waf/nginx/nginx.conf.template:/etc/nginx/templates/nginx.conf.template:ro" \
  -v "$(pwd)/waf/nginx/default.conf.template:/etc/nginx/templates/conf.d/default.conf.template:ro" \
  -v "$(pwd)/waf/rules/REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf:/etc/modsecurity.d/owasp-crs/rules/REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf:ro" \
  -v "$(pwd)/waf/rules/REQUEST-902-CONFIG.conf:/etc/modsecurity.d/owasp-crs/rules/REQUEST-902-CONFIG.conf:ro" \
  -v "$(pwd)/certs/live:/certs:ro" \
  -e PORT=8080 -e SSL_PORT=8443 -e NGINX_ALWAYS_TLS_REDIRECT=on \
  -e SSL_CERT_FILE=/certs/edge.crt -e SSL_CERT_KEY_FILE=/certs/edge.key \
  -e BACKEND=https://10.10.2.14:8443 \
  -e PROXY_SSL=on -e PROXY_SSL_VERIFY=on -e PROXY_SSL_CA_CERT_FILE=/certs/ca.crt \
  -e PROXY_SSL_SERVER_NAME=on \
  -e PARANOIA=1 -e MODSEC_RULE_ENGINE=On \
  -e MODSEC_AUDIT_ENGINE=On -e MODSEC_AUDIT_LOG_FORMAT=JSON \
  --restart always \
  "$WAF_IMAGE" >/dev/null
docker network connect --ip 10.10.2.11 cinema_internal_net cinema_waf
docker start cinema_waf >/dev/null

# Проверка всей цепочки: HAProxy -> реплика -> /health (сначала HAProxy должен признать реплики живыми)
wait_for cinema_haproxy app_health cinema_booking_app_1 https://10.10.2.14:8443/health
# Проверка публичного входа: WAF -> HAProxy -> реплика -> /healthz ( сам WAF )
wait_for cinema_waf waf_health

# ---------- Технический мониторинг: Prometheus + экспортеры + Grafana ----------
# Prometheus живёт в отдельной Monitor Zone (10.10.4.0/28) и дополнительно
# подключён к Internal (метрики приложения и HAProxy) и Data (метрики RabbitMQ).
# Экспортеры БД двухинтерфейсные: метрики отдают в Monitor Zone, а к хранилищу
# подключаются из Data Zone с адресов, явно разрешённых в iptables хранилища.
PG_DSN=$("$PY_BIN" -c 'import os, urllib.parse as u; print("postgresql://cinema_monitor:%s@10.10.3.2:5432/%s?sslmode=disable" % (u.quote_plus(os.environ["PG_MONITOR_PASSWORD"]), u.quote_plus(os.environ["DB_NAME"])))')

APP_TARGETS=""
for i in $(seq 1 "$REPLICAS"); do APP_TARGETS+="\"10.10.2.$((1 + i)):8001\", "; done
APP_TARGETS=${APP_TARGETS%, }
TPL=$(<prometheus/prometheus.yml.template)
TPL=${TPL//__APP_TARGETS__/$APP_TARGETS}
printf '%s\n' "$TPL" > prometheus/prometheus.generated.yml

# Ошибка в конфиге не должна оставить систему без мониторинга
docker run --rm -v "$(pwd)/prometheus:/etc/prometheus:ro" --entrypoint promtool prom/prometheus:v2.55.0 \
  check config /etc/prometheus/prometheus.generated.yml >/dev/null

# Linux хоста: node_exporter с монтированными /proc, /sys и корнем ФС
docker create --name cinema_node_exporter \
  --network cinema_monitor_net --ip 10.10.4.3 \
  -v /proc:/host/proc:ro -v /sys:/host/sys:ro -v /:/host/root:ro \
  --restart always \
  prom/node-exporter:v1.8.2 \
  --path.procfs=/host/proc --path.sysfs=/host/sys --path.rootfs=/host/root \
  '--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|var/lib/docker/.+|host)($|/)' >/dev/null
docker start cinema_node_exporter >/dev/null

# Метрики контейнеров (аналог cAdvisor): читает Docker Engine API через docker.sock
# и отдаёт container_memory_working_set_bytes / container_cpu_usage_seconds_total /
# container_spec_memory_limit_bytes с меткой name="cinema_*". Так работает и на
# Docker Desktop/WSL2, где cAdvisor не видит containerd daemon'а Docker Desktop.
docker create --name cinema_cadvisor \
  --network cinema_monitor_net --ip 10.10.4.4 \
  --user root \
  --memory 128m \
  --no-healthcheck \
  -v "$(pwd)/siem/containerexporter.py:/containerexporter.py:ro" \
  -v /var/run/docker.sock:/var/run/docker.sock:ro \
  --restart always \
  --entrypoint python \
  cinema_booking_app /containerexporter.py >/dev/null
docker start cinema_cadvisor >/dev/null

# PostgreSQL: postgres_exporter ходит в Data Zone по адресу 10.10.3.2:5432
docker create --name cinema_postgres_exporter \
  --network cinema_monitor_net --ip 10.10.4.5 \
  -e DATA_SOURCE_NAME="$PG_DSN" \
  --restart always \
  prometheuscommunity/postgres-exporter:v0.16.0 >/dev/null
docker network connect --ip 10.10.3.12 cinema_data_net cinema_postgres_exporter
docker start cinema_postgres_exporter >/dev/null

# Redis: redis_exporter ходит в Data Zone по адресу 10.10.3.3:6379
docker create --name cinema_redis_exporter \
  --network cinema_monitor_net --ip 10.10.4.6 \
  -e REDIS_ADDR=redis://10.10.3.3:6379 \
  --restart always \
  oliver006/redis_exporter:v1.62.0 >/dev/null
docker network connect --ip 10.10.3.13 cinema_data_net cinema_redis_exporter
docker start cinema_redis_exporter >/dev/null

# NGINX/WAF: exporter читает stub_status с внутреннего интерфейса 10.10.2.11
docker create --name cinema_nginx_exporter \
  --network cinema_monitor_net --ip 10.10.4.7 \
  -e SCRAPE_URI=http://10.10.2.11:8080/nginx_status \
  -e LISTEN_ADDRESS=:9113 \
  --restart always \
  nginx/nginx-prometheus-exporter:0.11.0 >/dev/null
docker network connect --ip 10.10.2.12 cinema_internal_net cinema_nginx_exporter
docker start cinema_nginx_exporter >/dev/null

# Сам Prometheus: три интерфейса, история в именованном томе
docker create --name cinema_prometheus \
  --network cinema_monitor_net --ip 10.10.4.2 \
  -p 127.0.0.1:${HOST_PROM_PORT}:9090 \
  -v "$(pwd)/prometheus/prometheus.generated.yml:/etc/prometheus/prometheus.yml:ro" \
  -v "$(pwd)/prometheus/alerts.yml:/etc/prometheus/alerts.yml:ro" \
  -v prometheus_data:/prometheus \
  --restart always \
  prom/prometheus:v2.55.0 \
  --config.file=/etc/prometheus/prometheus.yml \
  --storage.tsdb.path=/prometheus \
  --storage.tsdb.retention.time=7d \
  --web.enable-lifecycle >/dev/null
docker network connect --ip 10.10.2.13 cinema_internal_net cinema_prometheus
docker network connect --ip 10.10.3.14 cinema_data_net cinema_prometheus
docker start cinema_prometheus >/dev/null

wait_for cinema_prometheus docker exec cinema_prometheus wget -q -O /dev/null http://127.0.0.1:9090/-/ready

# Grafana: источник данных и дашборд подключаются автоматически (grafana/provisioning, grafana/dashboards).
# Пароль admin: GRAFANA_ADMIN_PASSWORD из .env или siem/.secrets; применяется при каждом запуске.
secret GRAFANA_ADMIN_PASSWORD
docker create --name cinema_grafana \
  --network cinema_monitor_net --ip 10.10.4.8 \
  -p 127.0.0.1:${HOST_GRAFANA_PORT}:3000 \
  -v "$(pwd)/grafana/provisioning:/etc/grafana/provisioning:ro" \
  -v "$(pwd)/grafana/dashboards:/etc/grafana/dashboards:ro" \
  -v grafana_data:/var/lib/grafana \
  -e GF_SECURITY_ADMIN_USER=admin -e GF_SECURITY_ADMIN_PASSWORD="$GRAFANA_ADMIN_PASSWORD" \
  -e GF_USERS_ALLOW_SIGN_UP=false -e GF_AUTH_ANONYMOUS_ENABLED=false \
  -e GF_ANALYTICS_REPORTING_ENABLED=false -e GF_ANALYTICS_CHECK_FOR_UPDATES=false \
  -e GF_PLUGINS_PLUGIN_ADMIN_ENABLED=false -e GF_NEWS_NEWS_FEED_ENABLED=false \
  --restart always \
  grafana/grafana:11.3.0 >/dev/null
docker start cinema_grafana >/dev/null
wait_for cinema_grafana docker exec cinema_grafana wget -q -O /dev/null http://127.0.0.1:3000/api/health
docker exec -e GRAFANA_ADMIN_PASSWORD cinema_grafana sh -c 'grafana cli admin reset-admin-password "$GRAFANA_ADMIN_PASSWORD"' >/dev/null 2>&1 \
  || echo "!!! Не удалось применить пароль Grafana (вход со старым паролем admin)"

# ---------- Мониторинг ИБ: Elasticsearch + Kibana + Filebeat (Log Zone 10.10.5.0/28) ----------
# Filebeat читает журналы ВСЕХ контейнеров стенда (json-файлы Docker) и отправляет их в Elasticsearch по TLS.
# В Kibana - поиск по журналам и два правила: АЛЕРТ (сбой компонента) и ВАРНИНГ (подбор пароля / отказы доступа).
# Elasticsearch не публикуется на хост; Kibana - только на 127.0.0.1. ELK требует ~2,5 ГБ памяти Docker.
if [ "$SIEM" = 1 ]; then
  ELK_VERSION=${ELK_VERSION:-8.15.3}
  secret ELASTIC_PASSWORD           # пользователь elastic (вход в Kibana); постоянный: хранится в томе es_data
  secret KIBANA_ENCRYPTION_KEY      # ключ шифрования правил и коннекторов Kibana; постоянный
  if [ "${#ELASTIC_PASSWORD}" -lt 8 ]; then echo "!!! ELASTIC_PASSWORD короче 8 символов"; exit 1; fi
  if [ "${#KIBANA_ENCRYPTION_KEY}" -lt 32 ]; then echo "!!! KIBANA_ENCRYPTION_KEY короче 32 символов"; exit 1; fi
  secret KIBANA_SYSTEM_PASSWORD     # служебный пользователь Kibana -> Elasticsearch
  secret FILEBEAT_PASSWORD          # Filebeat -> Elasticsearch (только запись в cinema-logs-*)
  export HOST_KIBANA_PORT
  docker volume create es_data >/dev/null 2>&1 || true
  docker volume create filebeat_data >/dev/null 2>&1 || true
  docker volume create docker_logs >/dev/null 2>&1 || true

  docker create --name cinema_elasticsearch \
    --network cinema_log_net --ip 10.10.5.2 \
    --memory 1g \
    -e discovery.type=single-node -e cluster.name=cinema-siem -e node.name=cinema-es \
    -e ES_JAVA_OPTS="-Xms512m -Xmx512m" -e ELASTIC_PASSWORD \
    -e xpack.security.enabled=true -e xpack.license.self_generated.type=basic \
    -e xpack.security.http.ssl.enabled=true \
    -e xpack.security.http.ssl.key=certs/siem.key \
    -e xpack.security.http.ssl.certificate=certs/siem.crt \
    -e xpack.security.http.ssl.certificate_authorities=certs/ca.crt \
    -e xpack.security.transport.ssl.enabled=false \
    -e xpack.ml.enabled=false -e ingest.geoip.downloader.enabled=false -e node.store.allow_mmap=false \
    -v "$(pwd)/certs/live:/usr/share/elasticsearch/config/certs:ro" \
    -v es_data:/usr/share/elasticsearch/data \
    --restart always \
    docker.elastic.co/elasticsearch/elasticsearch:$ELK_VERSION >/dev/null
  docker start cinema_elasticsearch >/dev/null
  export ES_AUTH="elastic:$ELASTIC_PASSWORD"
  wait_for_slow cinema_elasticsearch docker exec -e ES_AUTH cinema_elasticsearch sh -c \
    'curl -fsS --cacert config/certs/ca.crt -u "$ES_AUTH" "https://127.0.0.1:9200/_cluster/health?wait_for_status=yellow&timeout=2s"'
  bash ./siem/setup.sh es

  docker create --name cinema_kibana \
    --network cinema_log_net --ip 10.10.5.3 \
    --memory 1500m \
    -p 127.0.0.1:${HOST_KIBANA_PORT}:5601 \
    -e KIBANA_SYSTEM_PASSWORD -e KIBANA_ENCRYPTION_KEY -e HOST_KIBANA_PORT \
    -v "$(pwd)/siem/kibana/kibana.yml:/usr/share/kibana/config/kibana.yml:ro" \
    -v "$(pwd)/certs/live:/certs:ro" \
    --restart always \
    docker.elastic.co/kibana/kibana:$ELK_VERSION >/dev/null
  docker start cinema_kibana >/dev/null

  # Сборщик журналов через Docker API: на Docker Desktop (WSL2) bind-mount
  # /var/lib/docker/containers с хоста может быть пустым, поэтому журналы
  # читаются через docker.sock и складываются в том docker_logs.
  docker create --name cinema_logshipper \
    --network none \
    --user root \
    --memory 128m \
    --no-healthcheck \
    -v "$(pwd)/siem/logshipper.py:/logshipper.py:ro" \
    -v /var/run/docker.sock:/var/run/docker.sock:ro \
    -v docker_logs:/out \
    --restart always \
    --entrypoint python \
    cinema_booking_app /logshipper.py >/dev/null
  docker start cinema_logshipper >/dev/null
  wait_for cinema_logshipper docker exec cinema_logshipper test -f /out/.ready

  # Filebeat: root нужен только для чтения json-журналов Docker; всё смонтировано только на чтение.
  docker create --name cinema_filebeat \
    --network cinema_log_net --ip 10.10.5.4 \
    --user root \
    -e FILEBEAT_USER=cinema_filebeat -e FILEBEAT_PASSWORD \
    -v "$(pwd)/siem/filebeat/filebeat.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$(pwd)/certs/live:/certs:ro" \
    -v docker_logs:/var/lib/docker/containers:ro \
    -v /var/run/docker.sock:/var/run/docker.sock:ro \
    -v filebeat_data:/usr/share/filebeat/data \
    --restart always \
    docker.elastic.co/beats/filebeat:$ELK_VERSION -e --strict.perms=false -environment container >/dev/null
  docker start cinema_filebeat >/dev/null

  # Kibana готова к созданию правил, когда alerting здоров и ключ шифрования постоянный
  wait_for_slow cinema_kibana docker exec -e ES_AUTH cinema_kibana sh -c \
    'curl -fsS -u "$ES_AUTH" http://127.0.0.1:5601/api/alerting/_health | grep -q "\"has_permanent_encryption_key\":true"'
  bash ./siem/setup.sh kibana
fi

docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
echo ""
echo "API (только HTTPS):  https://localhost:${HOST_WAF_PORT}   (через WAF -> HAProxy; открытого HTTP-порта нет)"
echo "  пример:            curl --cacert certs/live/ca.crt https://localhost:${HOST_WAF_PORT}/health"
echo "  вход:              curl --cacert certs/live/ca.crt -X POST https://localhost:${HOST_WAF_PORT}/auth/login -H 'Content-Type: application/json' -d '{\"username\":\"$ADMIN_USER\",\"password\":\"...\"}'"
echo "Статистика HAProxy:  https://localhost:${HOST_STATS_PORT}/stats   (curl --cacert certs/live/ca.crt)"
echo "Prometheus:          http://localhost:${HOST_PROM_PORT}          (цели: /targets, тревоги: /alerts)"
echo "Grafana:             http://localhost:${HOST_GRAFANA_PORT}          admin / пароль: GRAFANA_ADMIN_PASSWORD из .env или siem/.secrets/GRAFANA_ADMIN_PASSWORD"
if [ "$SIEM" = 1 ]; then
echo "Kibana (ИБ):         http://localhost:${HOST_KIBANA_PORT}          elastic / пароль: ELASTIC_PASSWORD из .env или siem/.secrets/ELASTIC_PASSWORD"
echo "Проверка ИБ:         ./test_siem.sh          журналы всех компонентов, варнинг и алерт"
fi
echo "Проверка метрик:     ./test_prometheus.sh    цели, системные и свои метрики, Grafana"
echo "Проверка ДЗ 8:       ./test_waf.sh           WAF: лимит 10 req/min и свои правила"
echo "Проверка защиты:     ./test_security.sh      Нагрузочный тест: ./loadtest.sh 30 50 мой_сценарий"
echo "Сертификаты:         ./certs/pki.sh status   Замена/отзыв: ./rotate_certs.sh (см. docs/tls.md)"
