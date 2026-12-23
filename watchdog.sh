#!/bin/bash

echo "Watchdog started - monitoring containers..."

while true; do
    # Список обновляется каждый цикл: HAProxy, WAF, все реплики, хранилища, а также Prometheus, Grafana и ELK
    for container in $(docker ps -a --format '{{.Names}}' | grep -E '^cinema_(haproxy|waf|booking_app(_[0-9]+)?|postgres|redis|rabbitmq|prometheus|grafana|elasticsearch|kibana|filebeat)$'); do
        status=$(docker inspect -f '{{.State.Status}}' $container 2>/dev/null)

        if [ "$status" != "running" ]; then
            echo " $container is $status - restarting..."
            docker start $container
            sleep 5
        fi
    done

    sleep 10
done
