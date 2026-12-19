#!/bin/bash
# Нагрузочный тест через HAProxy.
# Использование: ./loadtest.sh [секунд=30] [соединений=50] [метка=run] [доля_записи=0.1]
# Тест запускается во временном контейнере в Public Zone (10.10.1.8) из образа приложения
# (в нём уже есть Python), поэтому ничего устанавливать не нужно. Результат сохраняется
# в loadtest/results/ (файлы для отчёта).
cd "$(dirname "$0")"
DURATION=${1:-30}; CONC=${2:-50}; LABEL=${3:-run}; WRITE=${4:-0.1}

docker network inspect cinema_public_net >/dev/null 2>&1 || { echo "Система не запущена: сначала ./run.sh"; exit 1; }
mkdir -p loadtest/results
OUT="loadtest/results/${LABEL}_$(date +%Y%m%d_%H%M%S).txt"

docker run --rm --network cinema_public_net --ip 10.10.1.8 \
  -v "$(pwd)/loadtest:/loadtest:ro" \
  --entrypoint python cinema_booking_app \
  /loadtest/loadtest.py http://10.10.1.2:8000 \
  --duration "$DURATION" --concurrency "$CONC" --write-share "$WRITE" --label "$LABEL" | tee "$OUT"

echo ""
echo "Результат сохранён: $OUT"
