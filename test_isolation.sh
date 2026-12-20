#!/bin/bash

echo "============================================="
echo "Network Isolation Test - Cinema Booking"
echo "============================================="
echo ""

FAILED=0

report() {
    local label=$1 expected=$2 result=$3
    if [ "$result" == "OPEN" ] && [ "$expected" == "ALLOWED" ]; then
        echo "+ ALLOWED  - $label"
    elif [ "$result" == "CLOSED" ] && [ "$expected" == "DENIED" ]; then
        echo "+ DENIED   - $label (isolation works)"
    else
        echo "- SECURITY ERROR - $label (expected $expected, got ${result:-no result})"
        FAILED=$((FAILED + 1))
    fi
}

PY_CHECK="
import socket, sys
s = socket.socket()
s.settimeout(2)
try:
    s.connect((sys.argv[1], int(sys.argv[2])))
    print('OPEN')
except Exception:
    print('CLOSED')
finally:
    s.close()
"

# Реплики приложения и их адреса в Internal и Data Zone
APPS=$(docker ps --format '{{.Names}}' | grep -E '^cinema_booking_app_[0-9]+$' | sort -V)
if [ -z "$APPS" ]; then echo "Реплики приложения не запущены: сначала ./run.sh"; exit 1; fi
net_ip() { docker inspect -f "{{(index .NetworkSettings.Networks \"$2\").IPAddress}}" "$1"; }

# Проверка из работающего контейнера
check_tcp() {
    local src_container=$1 dst_ip=$2 dst_port=$3 expected=$4
    local result
    result=$(docker exec "$src_container" python3 -c "$PY_CHECK" "$dst_ip" "$dst_port" 2>/dev/null)
    report "$src_container -> $dst_ip:$dst_port" "$expected" "$result"
}

# Проверка из временного "чужого" контейнера в указанной сети (его адреса нет в списках разрешённых)
check_tcp_intruder() {
    local network=$1 src_ip=$2 dst_ip=$3 dst_port=$4 expected=$5
    local result
    result=$(docker run --rm --network "$network" --ip "$src_ip" \
        --entrypoint python cinema_booking_app -c "$PY_CHECK" "$dst_ip" "$dst_port" 2>/dev/null)
    report "intruder($network, $src_ip) -> $dst_ip:$dst_port" "$expected" "$result"
}

# Проверка с хоста (опубликованные порты)
check_host() {
    local port=$1 expected=$2
    local result
    if timeout 2 bash -c "echo > /dev/tcp/127.0.0.1/$port" 2>/dev/null; then result="OPEN"; else result="CLOSED"; fi
    report "host -> 127.0.0.1:$port" "$expected" "$result"
}

echo "1. Testing ALLOWED connections (each replica -> Data Zone)..."
echo "---------------------------------------------------------------"
for app in $APPS; do
    check_tcp "$app" "10.10.3.2" "5432" "ALLOWED"
    check_tcp "$app" "10.10.3.3" "6379" "ALLOWED"
    check_tcp "$app" "10.10.3.4" "5672" "ALLOWED"
done

echo ""
echo "2. Testing DENIED connections (Data Zone -> every replica, both addresses)..."
echo "---------------------------------------------------------------"
for app in $APPS; do
    internal_ip=$(net_ip "$app" cinema_internal_net)   # 10.10.2.x
    data_ip=$(net_ip "$app" cinema_data_net)           # 10.10.3.x
    for store in cinema_postgres cinema_redis cinema_rabbitmq; do
        check_tcp "$store" "$internal_ip" "8000" "DENIED"
        check_tcp "$store" "$data_ip" "8000" "DENIED"
    done
done

echo ""
echo "3. Testing DENIED connections (Data Zone internal isolation)..."
echo "---------------------------------------------------------------"
check_tcp "cinema_postgres" "10.10.3.3" "6379" "DENIED"
check_tcp "cinema_postgres" "10.10.3.4" "5672" "DENIED"
check_tcp "cinema_redis" "10.10.3.2" "5432" "DENIED"
check_tcp "cinema_redis" "10.10.3.4" "5672" "DENIED"
check_tcp "cinema_rabbitmq" "10.10.3.2" "5432" "DENIED"
check_tcp "cinema_rabbitmq" "10.10.3.3" "6379" "DENIED"

echo ""
echo "4. Testing DENIED incoming connections (foreign host in Data Zone -> storages)..."
echo "---------------------------------------------------------------"
check_tcp_intruder cinema_data_net 10.10.3.14 "10.10.3.2" "5432" "DENIED"
check_tcp_intruder cinema_data_net 10.10.3.14 "10.10.3.3" "6379" "DENIED"
check_tcp_intruder cinema_data_net 10.10.3.14 "10.10.3.4" "5672" "DENIED"

echo ""
echo "5. Public Zone: only HAProxy is reachable, replicas and storages are not..."
echo "---------------------------------------------------------------"
check_tcp_intruder cinema_public_net 10.10.1.9 "10.10.1.2" "8443" "ALLOWED"   # вход через HAProxy (только HTTPS)
check_tcp_intruder cinema_public_net 10.10.1.9 "10.10.1.2" "8000" "DENIED"    # открытого HTTP-порта нет
for app in $APPS; do
    check_tcp_intruder cinema_public_net 10.10.1.9 "$(net_ip "$app" cinema_internal_net)" "8000" "DENIED"
done
check_tcp_intruder cinema_public_net 10.10.1.9 "10.10.3.2" "5432" "DENIED"
check_tcp_intruder cinema_public_net 10.10.1.9 "10.10.3.3" "6379" "DENIED"

echo ""
echo "6. Testing published ports on the host..."
echo "---------------------------------------------------------------"
check_host 5432 "DENIED"
check_host 6379 "DENIED"
check_host 5672 "DENIED"
check_host 15672 "ALLOWED"   # консоль RabbitMQ, только для разработки (127.0.0.1)
check_host 8443 "ALLOWED"    # API через HAProxy, только HTTPS
check_host 8000 "DENIED"     # открытого HTTP нет
check_host 8404 "ALLOWED"    # статистика HAProxy (127.0.0.1, тоже HTTPS)

echo ""
echo "7. Showing FireWall rules inside containers..."
echo "---------------------------------------------------------------"
for c in cinema_postgres cinema_redis cinema_rabbitmq; do
    echo "$c INPUT/OUTPUT chains:"
    docker exec "$c" iptables -S
    echo ""
done

echo "============================================="
if [ "$FAILED" -eq 0 ]; then
    echo "Test Complete: all checks passed"
else
    echo "Test Complete: $FAILED check(s) FAILED"
fi
echo "============================================="
exit "$FAILED"
