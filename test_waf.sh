#!/bin/bash
# Проверка ДЗ 8: WAF NGINX + ModSecurity/CRS.
#  1) лимит 10 запросов в минуту с одного IP (ожидаем 10x200 и 2x429),
#  2) SQLi -> 403 + запись правила 1001 в логе,
#  3) сканер по User-Agent -> 403 + запись правила 1002 в логе,
#  4) легитимный запрос проходит (401 без токена - значит WAF не переблокировал),
#  5) обход WAF напрямую на HAProxy из Public Zone закрыт.
# Код возврата = число проваленных проверок. Запускать при работающей системе (./run.sh).
cd "$(dirname "$0")"
BASE=https://10.10.1.3:8443
RATE_IP=${RATE_IP:-10.10.1.7}   # свободный адрес в cinema_public_net; не используется другими тестами
FAILED=0

docker network inspect cinema_public_net >/dev/null 2>&1 || { echo "Система не запущена: сначала ./run.sh"; exit 1; }
[ -f tests/security_client.py ] || { echo "Нет tests/security_client.py"; exit 1; }
docker image inspect cinema_booking_app >/dev/null 2>&1 || { echo "Нет образа cinema_booking_app: сначала ./run.sh"; exit 1; }

client() {   # client <ip> <команды security_client.py>
  local ip=$1; shift
  docker run --rm --network cinema_public_net --ip "$ip" \
    -v "$(pwd)/tests:/tests:ro" -v "$(pwd)/certs/live:/certs:ro" \
    -e BASE="$BASE" -e CA=/certs/ca.crt \
    --entrypoint python cinema_booking_app /tests/security_client.py "$@"
}
expect() {   # expect "описание" ожидаемое полученное
  if [ "$2" == "$3" ]; then echo "+ OK    $1 (${3})"; else echo "- FAIL  $1 (ожидалось $2, получено ${3:-ничего})"; FAILED=$((FAILED + 1)); fi
}
log_has() {
  if docker logs cinema_waf 2>&1 | grep -q "$2"; then echo "+ OK    $1"; else echo "- FAIL  $1 (строки '$2' в логе нет)"; FAILED=$((FAILED + 1)); fi
}

echo "============================================="
echo "WAF Test - Cinema Booking (ДЗ 8)"
echo "============================================="
echo ""
echo "0. WAF доступен"
echo "---------------------------------------------"
expect "GET /health через WAF" 200 "$(client 10.10.1.9 raw GET /health)"

echo ""
echo "1. Лимит: не более 10 запросов в минуту с $RATE_IP"
echo "---------------------------------------------"
# Все 12 запросов идут в одном процессе - иначе между запусками контейнеров
# успеет пройти больше 6 секунд и ведро пополнится.
codes=$(client "$RATE_IP" burst 12 GET /health)
n200=$(echo "$codes" | tr ' ' '\n' | grep -c '^200$')
n429=$(echo "$codes" | tr ' ' '\n' | grep -c '^429$')
expect "первые 10 запросов: 200" 10 "$n200"
expect "следующие 2 запроса: 429" 2 "$n429"
echo "  коды: $codes"
echo "  (если проверка повторяется в течение 60 с, задайте другой RATE_IP=10.10.1.X)"

echo ""
echo "2. Свои правила ModSecurity"
echo "---------------------------------------------"
SQLI="/movies?id=1%27%20OR%20%271%27%3D%271"
expect "SQLi в ARGS -> 403" 403 "$(client 10.10.1.9 raw GET "$SQLI")"
log_has "правило 1001 сработало и попало в лог" "SQLi in args"
expect "User-Agent sqlmap -> 403" 403 "$(client 10.10.1.9 raw GET /health sqlmap/1.7)"
log_has "правило 1002 сработало и попало в лог" "scanner UA"

echo ""
echo "3. Легитимный трафик не сломан"
echo "---------------------------------------------"
expect "GET /movies без токена доходит до приложения" 401 "$(client 10.10.1.9 raw GET /movies)"

echo ""
echo "4. Обход WAF закрыт"
echo "---------------------------------------------"
PY_CHECK="
import socket, sys
s = socket.socket(); s.settimeout(2)
try:
    s.connect((sys.argv[1], int(sys.argv[2]))); print('OPEN')
except Exception:
    print('CLOSED')
"
r=$(docker run --rm --network cinema_public_net --ip 10.10.1.9 --entrypoint python cinema_booking_app -c "$PY_CHECK" 10.10.1.2 8443)
expect "HAProxy:8443 из Public Zone закрыт" CLOSED "$r"
r=$(docker run --rm --network cinema_public_net --ip 10.10.1.9 --entrypoint python cinema_booking_app -c "$PY_CHECK" 10.10.1.3 8443)
expect "WAF:8443 из Public Zone открыт" OPEN "$r"

echo ""
echo "============================================="
if [ "$FAILED" -eq 0 ]; then echo "Test Complete: all checks passed"; else echo "Test Complete: $FAILED check(s) FAILED"; fi
echo "============================================="
exit "$FAILED"
