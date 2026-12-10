#!/bin/bash
set -e

docker rm -f cinema_postgres cinema_redis cinema_rabbitmq cinema_booking_app 2>/dev/null || true

docker network rm cinema_data_net cinema_internal_net 2>/dev/null || true
docker network create --driver bridge --subnet 10.10.3.0/28 cinema_data_net
docker network create --driver bridge --subnet 10.10.2.0/28 cinema_internal_net

docker volume create postgres_data 2>/dev/null || true

docker run -d \
  --name cinema_postgres \
  --network cinema_data_net --ip 10.10.3.2 \
  -e POSTGRES_USER=cinema_user -e POSTGRES_PASSWORD=cinema_secret_password -e POSTGRES_DB=cinema_db \
  -p 5432:5432 \
  -v postgres_data:/var/lib/postgresql/data \
  --restart always \
  --cap-add NET_ADMIN \
  postgres:15 \
  sh -c "apt-get update && apt-get install -y iptables python3 && \
         iptables -A OUTPUT -d 10.10.2.0/28 -j DROP && \
         iptables -A OUTPUT -d 10.10.3.3 -j DROP && \
         iptables -A OUTPUT -d 10.10.3.4 -j DROP && \
         docker-entrypoint.sh postgres"

docker run -d \
  --name cinema_redis \
  --network cinema_data_net --ip 10.10.3.3 \
  -p 6379:6379 \
  --restart always \
  --cap-add NET_ADMIN \
  redis:7 \
  sh -c "apt-get update && apt-get install -y iptables python3 && \
         iptables -A OUTPUT -d 10.10.2.0/28 -j DROP && \
         iptables -A OUTPUT -d 10.10.3.2 -j DROP && \
         iptables -A OUTPUT -d 10.10.3.4 -j DROP && \
         docker-entrypoint.sh redis-server"

docker run -d \
  --name cinema_rabbitmq \
  --network cinema_data_net --ip 10.10.3.4 \
  -p 5672:5672 -p 15672:15672 \
  -e RABBITMQ_DEFAULT_USER=admin -e RABBITMQ_DEFAULT_PASS=admin \
  --restart always \
  --cap-add NET_ADMIN \
  rabbitmq:3-management \
  sh -c "apt-get update && apt-get install -y iptables python3 && \
         iptables -A OUTPUT -d 10.10.2.0/28 -j DROP && \
         iptables -A OUTPUT -d 10.10.3.2 -j DROP && \
         iptables -A OUTPUT -d 10.10.3.3 -j DROP && \
         docker-entrypoint.sh rabbitmq-server"

sleep 60

docker build -t cinema_booking_app .

docker run -d \
  --name cinema_booking_app \
  --network cinema_internal_net --ip 10.10.2.2 \
  -p 8000:8000 \
  -e DB_HOST=10.10.3.2 -e REDIS_HOST=10.10.3.3 -e RABBITMQ_HOST=10.10.3.4 \
  --restart always \
  cinema_booking_app

docker network connect --ip 10.10.3.5 cinema_data_net cinema_booking_app

docker ps --format "table {{.Names}}\t{{.Status}}"