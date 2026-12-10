#!/bin/bash

echo "============================================="
echo "Network Isolation Test - Cinema Booking"
echo "============================================="
echo ""

check_tcp() {
    local src_container=$1
    local dst_ip=$2
    local dst_port=$3
    local expected=$4

    result=$(docker exec $src_container python3 -c "
import socket
s = socket.socket()
s.settimeout(2)
try:
    s.connect(('$dst_ip', $dst_port))
    print('OPEN')
except:
    print('CLOSED')
finally:
    s.close()
" 2>/dev/null)

    if [ "$result" == "OPEN" ] && [ "$expected" == "ALLOWED" ]; then
        echo "+ ALLOWED  - $src_container -> $dst_ip:$dst_port"
    elif [ "$result" == "CLOSED" ] && [ "$expected" == "DENIED" ]; then
        echo "+ DENIED   - $src_container -> $dst_ip:$dst_port (isolation works)"
    else
        echo "- SECURITY ERROR - $src_container -> $dst_ip:$dst_port (expected $expected, got $result)"
    fi
}

echo "1. Testing ALLOWED connections (booking-service -> Data Zone)..."
echo "---------------------------------------------------------------"
check_tcp "cinema_booking_app" "10.10.3.2" "5432" "ALLOWED"
check_tcp "cinema_booking_app" "10.10.3.3" "6379" "ALLOWED"
check_tcp "cinema_booking_app" "10.10.3.4" "5672" "ALLOWED"

echo ""
echo "2. Testing DENIED connections (Data Zone -> Internal Zone)..."
echo "---------------------------------------------------------------"
check_tcp "cinema_postgres" "10.10.2.2" "8000" "DENIED"
check_tcp "cinema_redis" "10.10.2.2" "8000" "DENIED"
check_tcp "cinema_rabbitmq" "10.10.2.2" "8000" "DENIED"

echo ""
echo "3. Testing DENIED connections (Data Zone internal isolation)..."
echo "---------------------------------------------------------------"
check_tcp "cinema_postgres" "10.10.3.3" "6379" "DENIED"
check_tcp "cinema_postgres" "10.10.3.4" "5672" "DENIED"
check_tcp "cinema_redis" "10.10.3.2" "5432" "DENIED"

echo ""
echo "4. Showing FireWall rules inside containers..."
echo "---------------------------------------------------------------"
echo "Postgres OUTPUT chain:"
docker exec cinema_postgres iptables -L OUTPUT -n

echo ""
echo "Redis OUTPUT chain:"
docker exec cinema_redis iptables -L OUTPUT -n

echo ""
echo "============================================="
echo "Test Complete"
echo "============================================="