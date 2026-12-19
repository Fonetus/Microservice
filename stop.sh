#!/bin/bash

echo "=== Остановка контейнеров ==="
CONTAINERS=$(docker ps -a --format '{{.Names}}' | grep -E '^cinema_(haproxy|booking_app(_[0-9]+)?|postgres|redis|rabbitmq)$' || true)

if [ -n "$CONTAINERS" ]; then
    docker stop $CONTAINERS

    echo "=== Удаление контейнеров ==="
    docker rm $CONTAINERS
fi

echo "=== Удаление сетей ==="
docker network rm cinema_public_net cinema_internal_net cinema_data_net 2>/dev/null || true

echo "=== Готово ==="
docker ps
