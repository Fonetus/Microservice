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

# Проверка из работающего контейнера
check_tcp() {
    local src_container=$1 dst_ip=$2 dst_port=$3 expected=$4
    local result
    result=$(docker exec "$src_container" python3 -c "$PY_CHECK" "$dst_ip" "$dst_port" 2>/dev/null)
    report "$src_container -> $dst_ip:$dst_port" "$expected" "$result"
}

# Проверка из временного "чужого" контейнера в зоне данных (адрес 10.10.3.9),
# которого нет в списке разрешённых: проверяет ВХОДЯЩИЕ правила хранилищ
check_tcp_intruder() {
    local dst_ip=$1 dst_port=$2 expected=$3
    local result
    result=$(docker run --rm --network cinema_data_net --ip 10.10.3.9 \
        --entrypoint python cinema_booking_app -c "$PY_CHECK" "$dst_ip" "$dst_port" 2>/dev/null)
    report "intruder(10.10.3.9) -> $dst_ip:$dst_port" "$expected" "$result"
}

# Проверка с хоста (опубликованные порты)
check_host() {
    local port=$1 expected=$2
    local result
    if timeout 2 bash -c "echo > /dev/tcp/127.0.0.1/$port" 2>/dev/null; then result="OPEN"; else result="CLOSED"; fi
    report "host -> 127.0.0.1:$port" "$expected" "$result"
}

echo "1. Testing ALLOWED connections (booking-service -> Data Zone)..."
echo "---------------------------------------------------------------"
check_tcp "cinema_booking_app" "10.10.3.2" "5432" "ALLOWED"
check_tcp "cinema_booking_app" "10.10.3.3" "6379" "ALLOWED"
check_tcp "cinema_booking_app" "10.10.3.4" "5672" "ALLOWED"

echo ""
echo "2. Testing DENIED connections (Data Zone -> Internal Zone / booking-service)..."
echo "---------------------------------------------------------------"
check_tcp "cinema_postgres" "10.10.2.2" "8000" "DENIED"
check_tcp "cinema_redis" "10.10.2.2" "8000" "DENIED"
check_tcp "cinema_rabbitmq" "10.10.2.2" "8000" "DENIED"
echo "-- адрес приложения в зоне данных (10.10.3.5) --"
check_tcp "cinema_postgres" "10.10.3.5" "8000" "DENIED"
check_tcp "cinema_redis" "10.10.3.5" "8000" "DENIED"
check_tcp "cinema_rabbitmq" "10.10.3.5" "8000" "DENIED"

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
check_tcp_intruder "10.10.3.2" "5432" "DENIED"
check_tcp_intruder "10.10.3.3" "6379" "DENIED"
check_tcp_intruder "10.10.3.4" "5672" "DENIED"

echo ""
echo "5. Testing published ports on the host..."
echo "---------------------------------------------------------------"
check_host 5432 "DENIED"
check_host 6379 "DENIED"
check_host 5672 "DENIED"
check_host 15672 "ALLOWED"   # консоль RabbitMQ, только для разработки (127.0.0.1)
check_host 8000 "ALLOWED"    # API приложения

echo ""
echo "6. Showing FireWall rules inside containers..."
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
