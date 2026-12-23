#!/bin/bash

echo "=== Остановка контейнеров ==="
CONTAINERS=$(docker ps -a --format '{{.Names}}' | grep -E '^cinema_(haproxy|waf|booking_app(_[0-9]+)?|postgres|redis|rabbitmq|prometheus|node_exporter|postgres_exporter|redis_exporter|nginx_exporter|cadvisor|grafana|elasticsearch|kibana|filebeat)$' || true)

if [ -n "$CONTAINERS" ]; then
    docker stop $CONTAINERS

    echo "=== Удаление контейнеров ==="
    docker rm $CONTAINERS
fi

echo "=== Удаление сетей ==="
docker network rm cinema_public_net cinema_internal_net cinema_data_net cinema_monitor_net cinema_log_net 2>/dev/null || true
# Тома с данными (postgres_data, prometheus_data, grafana_data, es_data, filebeat_data) не удаляются

echo "=== Готово ==="
docker ps
