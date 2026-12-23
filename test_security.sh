#!/bin/bash
# Проверка встроенных мер защиты (ДЗ 7): TLS, RBAC, ACL. Запускать при работающей системе (./run.sh).
# Клиенты запускаются во временных контейнерах из образа приложения в Public Zone с фиксированными IP:
#   10.10.1.8 - "рабочее место администратора", 10.10.1.9 - "посторонний клиент", которого ACL будет отсекать.
# Код возврата = число проваленных проверок.
cd "$(dirname "$0")"
BASE=https://10.10.1.3:8443   # ДЗ 8: публичный вход через WAF
FAILED=0

docker network inspect cinema_public_net >/dev/null 2>&1 || { echo "Система не запущена: сначала ./run.sh"; exit 1; }
[ -f .env ] || { echo "Нет .env"; exit 1; }
ADMIN_USER=$(tr -d '\r' < .env | sed -n 's/^ADMIN_USER=//p' | tail -1); ADMIN_USER=${ADMIN_USER:-admin}
ADMIN_PASSWORD=$(tr -d '\r' < .env | sed -n 's/^ADMIN_PASSWORD=//p' | tail -1)
export ADMIN_USER ADMIN_PASSWORD
ACL_WAIT=${ACL_WAIT:-5}    # ACL_CACHE_TTL приложения (3 с) + запас: реплики перечитывают правила не мгновенно

# client IP команда [VAR=значение ...]: выполняет tests/security_client.py в контейнере с заданным IP
client() {
  local ip=$1 cmd=$2; shift 2
  docker run --rm --network cinema_public_net --ip "$ip" \
    -v "$(pwd)/tests:/tests:ro" -v "$(pwd)/certs/live:/certs:ro" \
    -e BASE="$BASE" -e CA=/certs/ca.crt -e ADMIN_USER -e ADMIN_PASSWORD "$@" \
    --entrypoint python cinema_booking_app /tests/security_client.py $cmd
}
expect() {   # expect "описание" ожидаемое полученное
  if [ "$2" == "$3" ]; then echo "+ OK    $1 (HTTP $3)"; else echo "- FAIL  $1 (ожидалось $2, получено ${3:-ничего})"; FAILED=$((FAILED + 1)); fi
}

echo "============================================="
echo "Security Test - Cinema Booking (TLS, RBAC, ACL)"
echo "============================================="
echo ""
echo "1. TLS"
echo "---------------------------------------------"
client 10.10.1.8 tls || FAILED=$((FAILED + $?))

echo ""
echo "2. RBAC (роли и права)"
echo "---------------------------------------------"
client 10.10.1.8 rbac || FAILED=$((FAILED + $?))

echo ""
echo "3. ACL по IP-адресам"
echo "---------------------------------------------"
expect "до настройки ACL посторонний клиент 10.10.1.9 допущен (401: нужен токен)" 401 "$(client 10.10.1.9 probe)"

R=$(client 10.10.1.8 "acl-add deny 10.10.1.9/32"); RID=${R#* }
expect "admin добавил deny 10.10.1.9/32" 201 "${R%% *}"
sleep "$ACL_WAIT"
expect "10.10.1.9 теперь получает 403 (запрос не дошёл до логики приложения)" 403 "$(client 10.10.1.9 probe)"
expect "10.10.1.8 не затронут (401: нужен токен)" 401 "$(client 10.10.1.8 probe)"
expect "подделка X-Forwarded-For не помогает (HAProxy перезаписывает заголовок)" 403 "$(client 10.10.1.9 probe -e PROBE_XFF=10.10.1.8)"
expect "правило удалено" 204 "$(client 10.10.1.8 "acl-del $RID")"
sleep "$ACL_WAIT"
expect "после удаления правила 10.10.1.9 снова допущен" 401 "$(client 10.10.1.9 probe)"

# Защита от самоблокировки (ACL пуст): правила, закрывающие доступ самому администратору, отклоняются
R=$(client 10.10.1.8 "acl-add allow 10.10.1.99/32")
expect "белый список без адреса самого admin отклонён (самоблокировка)" 409 "${R%% *}"
R=$(client 10.10.1.8 "acl-add deny 10.10.1.8/32")
expect "запрет на адрес самого admin отклонён (самоблокировка)" 409 "${R%% *}"

R=$(client 10.10.1.8 "acl-add allow 10.10.1.8/32"); RID=${R#* }
expect "admin добавил allow 10.10.1.8/32 (режим белого списка)" 201 "${R%% *}"
sleep "$ACL_WAIT"
expect "10.10.1.9 не в белом списке: 403" 403 "$(client 10.10.1.9 probe)"
expect "10.10.1.8 в белом списке: 401 (нужен токен)" 401 "$(client 10.10.1.8 probe)"
expect "правило allow удалено" 204 "$(client 10.10.1.8 "acl-del $RID")"
sleep "$ACL_WAIT"
expect "ACL снова пуст: 10.10.1.9 допущен" 401 "$(client 10.10.1.9 probe)"

echo ""
echo "4. Открытого HTTP-порта нет"
echo "---------------------------------------------"
PY_CHECK="
import socket, sys
s = socket.socket(); s.settimeout(2)
try:
    s.connect((sys.argv[1], int(sys.argv[2]))); print('OPEN')
except Exception:
    print('CLOSED')
"
r=$(docker run --rm --network cinema_public_net --ip 10.10.1.9 --entrypoint python cinema_booking_app -c "$PY_CHECK" 10.10.1.2 8000)
expect "HAProxy:8000 (старый открытый порт) закрыт" CLOSED "$r"
r=$(docker run --rm --network cinema_public_net --ip 10.10.1.9 --entrypoint python cinema_booking_app -c "$PY_CHECK" 10.10.1.2 8443)
expect "HAProxy:8443 из Public Zone закрыт (вход только через WAF)" CLOSED "$r"
r=$(docker run --rm --network cinema_public_net --ip 10.10.1.9 --entrypoint python cinema_booking_app -c "$PY_CHECK" 10.10.1.3 8443)
expect "WAF:8443 (HTTPS) доступен" OPEN "$r"
if timeout 2 bash -c "echo > /dev/tcp/127.0.0.1/8000" 2>/dev/null; then r=OPEN; else r=CLOSED; fi
expect "хост 127.0.0.1:8000 закрыт" CLOSED "$r"

echo ""
echo "============================================="
if [ "$FAILED" -eq 0 ]; then echo "Test Complete: all checks passed"; else echo "Test Complete: $FAILED check(s) FAILED"; fi
echo "============================================="
exit "$FAILED"
