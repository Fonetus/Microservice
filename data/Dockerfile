# Образ хранилища (postgres, redis, rabbitmq) с предустановленным iptables.
# Все три базовых образа основаны на Debian/Ubuntu, поэтому apt-get подходит всем.
# Сборка: docker build --build-arg BASE_IMAGE=postgres:15 -t cinema_postgres_fw data/
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

RUN apt-get update \
 && apt-get install -y --no-install-recommends iptables python3 \
 && rm -rf /var/lib/apt/lists/*

COPY fw-entrypoint.sh /usr/local/bin/fw-entrypoint.sh
RUN chmod +x /usr/local/bin/fw-entrypoint.sh

# Сначала применяются правила firewall, затем запускается штатный entrypoint образа.
# Команду запуска (postgres / redis-server / rabbitmq-server) передаёт run.sh.
ENTRYPOINT ["/usr/local/bin/fw-entrypoint.sh"]
