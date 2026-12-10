#!/bin/bash

echo "=== Остановка контейнеров ==="
docker stop cinema_booking_app cinema_postgres cinema_redis cinema_rabbitmq

echo "=== Удаление контейнеров ==="
docker rm cinema_booking_app cinema_postgres cinema_redis cinema_rabbitmq

echo "=== Удаление сетей ==="
docker network rm cinema_internal_net cinema_data_net 2>/dev/null || true

echo "=== Готово ==="
docker ps