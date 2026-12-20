#!/bin/bash
# Нагрузочный тест через HAProxy.
# Использование: ./loadtest.sh [секунд=30] [соединений=50] [метка=run] [доля_записи=0.1]
# Тест запускается во временном контейнере в Public Zone (10.10.1.8) из образа приложения
# (в нём уже есть Python), поэтому ничего устанавливать не нужно. Результат сохраняется
# в loadtest/results/ (файлы для отчёта).
# ДЗ 7: тест ходит по HTTPS (проверка сертификата по certs/live/ca.crt) и входит под ADMIN_USER из .env.
cd "$(dirname "$0")"
DURATION=${1:-30}; CONC=${2:-50}; LABEL=${3:-run}; WRITE=${4:-0.1}

docker network inspect cinema_public_net >/dev/null 2>&1 || { echo "Система не запущена: сначала ./run.sh"; exit 1; }
[ -f .env ] || { echo "Нет .env"; exit 1; }
# Логин и пароль берём из .env, но передаём в контейнер через окружение (не в командной строке, чтобы не светить в ps)
LT_USER=$(tr -d '\r' < .env | sed -n 's/^ADMIN_USER=//p' | tail -1); LT_USER=${LT_USER:-admin}
LT_PASSWORD=$(tr -d '\r' < .env | sed -n 's/^ADMIN_PASSWORD=//p' | tail -1)
export LT_USER LT_PASSWORD
mkdir -p loadtest/results
OUT="loadtest/results/${LABEL}_$(date +%Y%m%d_%H%M%S).txt"

docker run --rm --network cinema_public_net --ip 10.10.1.8 \
  -v "$(pwd)/loadtest:/loadtest:ro" -v "$(pwd)/certs/live:/certs:ro" \
  -e LT_USER -e LT_PASSWORD \
  --entrypoint python cinema_booking_app \
  /loadtest/loadtest.py https://10.10.1.2:8443 --cacert /certs/ca.crt \
  --duration "$DURATION" --concurrency "$CONC" --write-share "$WRITE" --label "$LABEL" | tee "$OUT"

echo ""
echo "Результат сохранён: $OUT"
