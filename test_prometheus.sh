#!/bin/bash
# Проверка технического мониторинга (Prometheus + Grafana):
#  1) все цели Prometheus в состоянии up (Linux хоста, контейнеры, PostgreSQL, Redis, RabbitMQ,
#     HAProxy, nginx WAF, реплики приложения, Grafana, сам Prometheus);
#  2) встроенные метрики каждой системы и свои метрики приложения действительно собираются;
#  3) правила тревог загружены;
#  4) Grafana работает, видит Prometheus и дашборд «Cinema Booking - технический мониторинг».
# Код возврата = число проваленных проверок. Запускать при работающей системе (./run.sh).
cd "$(dirname "$0")"
FAILED=0
PY=$(command -v python3 || command -v python)
docker inspect cinema_prometheus >/dev/null 2>&1 || { echo "Система не запущена: сначала ./run.sh"; exit 1; }

ok()   { echo "+ OK    $1"; }
fail() { echo "- FAIL  $1"; FAILED=$((FAILED + 1)); }
prom() { docker exec cinema_prometheus wget -q -O - "http://127.0.0.1:9090$1"; }
urlq() { "$PY" -c 'import sys, urllib.parse as u; print(u.quote(sys.argv[1]))' "$1"; }
# значение из .env или siem/.secrets (без inline-комментариев, пробелов и кавычек)
secret_value() {
  local v
  v=$(tr -d '\r' < .env 2>/dev/null | sed -n "s/^[[:space:]]*$1=//p" | tail -1)
  v=$(printf '%s' "$v" | sed -e 's/[[:space:]]\{1,\}#.*$//' \
    -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")
  [ -z "$v" ] && [ -s "siem/.secrets/$1" ] && v=$(tr -d '\r\n' < "siem/.secrets/$1")
  printf '%s' "$v"
}

echo "============================================="
echo "Prometheus + Grafana Test - Cinema Booking"
echo "============================================="

echo ""
echo "1. Цели Prometheus (ждём до 60 с, пока пройдёт первый сбор)"
echo "---------------------------------------------"
for _ in $(seq 1 12); do
  targets=$(prom "/api/v1/targets?state=active")
  down=$(printf '%s' "$targets" | "$PY" -c 'import json,sys; print(sum(t["health"]!="up" for t in json.load(sys.stdin)["data"]["activeTargets"]))' 2>/dev/null)
  [ "$down" = 0 ] && break
  sleep 5
done
printf '%s' "$targets" | "$PY" -c '
import json, sys
for t in sorted(json.load(sys.stdin)["data"]["activeTargets"], key=lambda t: t["labels"]["job"]):
    mark = "+ OK   " if t["health"] == "up" else "- DOWN "
    print("%s %-12s %-20s %s" % (mark, t["labels"]["job"], t["labels"]["instance"], t.get("lastError", "")))'
if [ "$down" = 0 ]; then ok "все цели up"; else fail "целей не в состоянии up: ${down:-?}"; fi

echo ""
echo "2. Метрики по системам"
echo "---------------------------------------------"
check_metric() {   # check_metric "описание" "PromQL"
  local n
  n=$(prom "/api/v1/query?query=$(urlq "count($2)")" | "$PY" -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else 0)' 2>/dev/null)
  if [ "${n:-0}" != 0 ]; then ok "$1: $2 (рядов: $n)"; else fail "$1: нет данных по $2"; fi
}
check_metric "Linux хоста"        'node_cpu_seconds_total'
check_metric "Linux хоста"        'node_memory_MemAvailable_bytes'
check_metric "Контейнеры (cgroups)" 'container_memory_working_set_bytes{name=~"cinema_.*"}'
check_metric "PostgreSQL"         'pg_up == 1'
check_metric "PostgreSQL"         'pg_stat_database_xact_commit'
check_metric "Redis"              'redis_up == 1'
check_metric "RabbitMQ"           'rabbitmq_queue_messages_ready'
check_metric "HAProxy"            'haproxy_server_status{proxy="be_booking"}'
check_metric "nginx WAF"          'nginx_connections_active'
check_metric "Grafana"            'grafana_build_info'
check_metric "Приложение"         'cinema_app_info'
check_metric "Приложение"         'cinema_http_requests_total'
check_metric "Приложение"         'cinema_http_request_duration_seconds_bucket'
check_metric "Приложение"         'cinema_db_pool_connections'
check_metric "Приложение"         'cinema_events_published_total'

echo ""
echo "   Пример: свои метрики реплики 1 (порт 8001, Internal Zone)"
docker exec cinema_booking_app_1 python -c "import urllib.request as u; print(u.urlopen('http://127.0.0.1:8001/metrics', timeout=3).read().decode())" 2>/dev/null \
  | grep -E '^cinema_(http_requests_total|db_pool|cache|security|login|movies)' | head -12 | sed 's/^/   /'

echo ""
echo "3. Правила тревог"
echo "---------------------------------------------"
rules=$(prom "/api/v1/rules" | "$PY" -c 'import json,sys; g=json.load(sys.stdin)["data"]["groups"]; print(sum(len(x["rules"]) for x in g))' 2>/dev/null)
if [ "${rules:-0}" -gt 0 ]; then ok "загружено правил: $rules"; else fail "правила не загружены"; fi
firing=$(prom "/api/v1/alerts" | "$PY" -c 'import json,sys; a=json.load(sys.stdin)["data"]["alerts"]; print(", ".join(sorted({x["labels"]["alertname"] for x in a if x["state"]=="firing"})) or "нет")' 2>/dev/null)
echo "   сейчас сработали: $firing"

echo ""
echo "4. Grafana"
echo "---------------------------------------------"
if docker exec cinema_grafana wget -q -O - http://127.0.0.1:3000/api/health | grep -q '"database": *"ok"'; then ok "Grafana отвечает"; else fail "Grafana не отвечает"; fi
export GRAFANA_ADMIN_PASSWORD; GRAFANA_ADMIN_PASSWORD=$(secret_value GRAFANA_ADMIN_PASSWORD)
gapi() {
  docker exec -e GRAFANA_ADMIN_PASSWORD cinema_grafana sh -c \
    'wget -q -O - --header "Authorization: Basic $(printf "admin:%s" "$GRAFANA_ADMIN_PASSWORD" | base64 | tr -d "\n")" "http://127.0.0.1:3000$0"' "$1"
}
if gapi /api/datasources/uid/prometheus/health | grep -q '"status": *"OK"'; then ok "источник данных Prometheus работает"; else fail "источник данных Prometheus недоступен"; fi
if gapi "/api/search?query=Cinema" | grep -q 'cinema-overview'; then ok "дашборд cinema-overview загружен"; else fail "дашборд не найден"; fi

echo ""
echo "============================================="
[ "$FAILED" -eq 0 ] && echo "Test Complete: all checks passed" || echo "Test Complete: $FAILED check(s) FAILED"
echo "============================================="
exit "$FAILED"
