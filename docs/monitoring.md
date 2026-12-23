# Технический мониторинг: Prometheus + Grafana

## Схема

```
                    Monitor Zone 10.10.4.0/28
 ┌──────────────────────────────────────────────────────────────────┐
 │ Prometheus .2 ──scrape──> node-exporter .3   (Linux хоста)       │
 │      │                    cAdvisor .4        (каждый контейнер)  │
 │      │                    postgres-exp .5 ──(Data .12)──> PostgreSQL 10.10.3.2:5432
 │      │                    redis-exp .6    ──(Data .13)──> Redis 10.10.3.3:6379
 │      │                    nginx-exp .7    ──(Internal .12)──> WAF stub_status 10.10.2.11:8080
 │      │                    Grafana .8  <── дашборды ── браузер 127.0.0.1:13000
 │      ├─(Internal .13)──> реплики 10.10.2.x:8001 (свои метрики), HAProxy 10.10.2.14:8405
 │      └─(Data .14)──────> RabbitMQ 10.10.3.4:15692 (встроенный плагин)
 └──────────────────────────────────────────────────────────────────┘
 UI Prometheus: http://localhost:19090      Grafana: http://localhost:13000 (admin)
```

Prometheus сам ходит за метриками (pull) раз в 15 секунд и хранит их 7 дней в томе `prometheus_data`.
Метрики снимаются напрямую с компонентов во внутренних сетях, мимо WAF и его лимита 10 запросов/минуту.
Порты экспортеров на хост не публикуются; наружу (только на `127.0.0.1`) открыты UI Prometheus и Grafana.

## 1. Встроенные метрики всех систем

| Система | Откуда | Примеры метрик |
|---------|--------|----------------|
| Linux хоста Docker | `node-exporter` (смонтированы `/proc`, `/sys`, `/` только на чтение) | `node_cpu_seconds_total`, `node_memory_MemAvailable_bytes`, `node_filesystem_avail_bytes`, `node_network_*` |
| Linux каждого контейнера | `cAdvisor` (cgroups) | `container_cpu_usage_seconds_total`, `container_memory_working_set_bytes`, `container_network_*` по имени контейнера `cinema_*` |
| PostgreSQL | `postgres_exporter` под ролью `cinema_monitor` (только `pg_monitor`) | `pg_up`, `pg_stat_database_numbackends`, `pg_stat_database_xact_commit/rollback`, блокировки |
| Redis | `redis_exporter` (INFO) | `redis_up`, `redis_memory_used_bytes`, `redis_commands_processed_total`, `redis_connected_clients` |
| RabbitMQ | встроенный плагин `rabbitmq_prometheus` | `rabbitmq_queue_messages_ready`, `rabbitmq_queue_messages_unacked`, `rabbitmq_connections` |
| HAProxy | встроенный `prometheus-exporter` (frontend `fe_prometheus`) | `haproxy_server_status`, `haproxy_server_sessions_total`, `haproxy_backend_http_responses_total` |
| nginx (WAF) | `stub_status` -> `nginx-prometheus-exporter` | `nginx_connections_active`, `nginx_http_requests_total` |
| Prometheus, Grafana | собственные `/metrics` | `prometheus_*`, `grafana_*` |

## 2. Свои метрики приложения

Библиотека `prometheus_client`, отдельный HTTP-сервер на порту `8001` каждой реплики (`app.py`).

| Метрика | Тип | Что показывает |
|---------|-----|----------------|
| `cinema_http_requests_total{method,endpoint,status}` | Counter | Запросы по маршруту и коду ответа (endpoint - шаблон маршрута, без id) |
| `cinema_http_request_duration_seconds` | Histogram | Задержка; p95/p99 считаются в PromQL |
| `cinema_http_requests_in_flight` | Gauge | Запросы в обработке |
| `cinema_login_attempts_total{result}` | Counter | Входы: success / failure / blocked |
| `cinema_auth_denied_total`, `cinema_acl_denied_total` | Counter | Отказы RBAC и ACL |
| `cinema_cache_accesses_total{result}` | Counter | Попадания и промахи кэша Redis |
| `cinema_movies_created_total`, `cinema_events_published_total` | Counter | Бизнес-события |
| **новое** `cinema_events_consumed_total{result}` | Counter | Сообщения, полученные consumer из RabbitMQ (ok / invalid) |
| **новое** `cinema_db_pool_connections`, `cinema_db_pool_idle_connections` | Gauge | Пул соединений asyncpg: открыто и свободно |
| **новое** `cinema_security_events_total{event,level}` | Counter | Каждая запись журнала безопасности (login_failed, acl_denied, ...) - мост между метриками и мониторингом ИБ |

## 3. Тревоги Prometheus (`prometheus/alerts.yml`)

| Тревога | Условие | Важность |
|---------|---------|----------|
| TargetDown | любая цель не отвечает 30 с | critical |
| AppReplicaDown | HAProxy вывел реплику из балансировки | critical |
| PostgresDown / RedisDown | экспортер не может подключиться к хранилищу | critical |
| HttpServerErrors | доля 5xx > 5% за 2 минуты | critical |
| SlowMovieReads | p95 `GET /movies/{id}` > 100 мс (SLO из reliability.md) | warning |
| LoginFailures | > 5 неудачных входов в минуту | warning |
| RabbitQueueBacklog | > 1000 сообщений в очередях 5 минут | warning |
| HostHighCpu / HostLowMemory / HostDiskAlmostFull | CPU > 90%, память < 10%, диск > 85% | warning |
| RedisMemoryHigh, ContainerNearMemoryLimit | > 80% maxmemory, > 90% лимита контейнера | warning |

Состояние видно в Prometheus (`/alerts`) и на дашборде Grafana. Alertmanager (рассылка) в учебный
стенд не входит: уведомления о сбоях отправляет подсистема мониторинга ИБ (см. `docs/siem.md`).

## 4. Grafana

Источник данных и дашборд подключаются автоматически (provisioning), руками в UI ничего не делается:

- `grafana/provisioning/datasources/prometheus.yml` - Prometheus `http://10.10.4.2:9090`;
- `grafana/provisioning/dashboards/dashboards.yml` + `grafana/dashboards/cinema_overview.json` -
  дашборд **«Cinema Booking - технический мониторинг»**: доступность целей, реплики в HAProxy, активные
  тревоги; RPS, задержки, 5xx, кэш, события, пул БД, события безопасности; WAF и HAProxy; PostgreSQL,
  Redis, RabbitMQ; CPU/память/диски/сеть хоста и CPU/память каждого контейнера.

Вход: `admin`, пароль - `GRAFANA_ADMIN_PASSWORD` из `.env`, иначе `siem/.secrets/GRAFANA_ADMIN_PASSWORD`
(создаётся при первом запуске). Регистрация и анонимный доступ выключены.

## 5. Проверка

```bash
./run.sh
./test_prometheus.sh      # все цели up, метрики каждой системы, правила, Grafana и дашборд
./loadtest.sh 30 20 grafana   # нагрузка, чтобы графики ожили
```

## Что исправлено в имевшейся заготовке (ДЗ 9)

1. **Конфликт адресов.** `postgres-exporter` (10.10.3.6) и `redis-exporter` (10.10.3.7) получали адреса
   реплик 2 и 3 в Data Zone: при `REPLICAS>=2` `docker network connect` падал и `run.sh` останавливался.
   Экспортеры перенесены на .12/.13, максимум реплик - 7.
2. **RabbitMQ** собирался с `10.10.3.14:15692` - это адрес самого Prometheus. Исправлено на `10.10.3.4`.
3. **Проверка конфига** `promtool` запускалась через entrypoint образа (`/bin/prometheus promtool ...`) и
   всегда завершалась ошибкой. Теперь `--entrypoint promtool`.
4. **postgres_exporter** подключался под владельцем БД приложения. Теперь отдельная роль `cinema_monitor`
   с одной встроенной ролью `pg_monitor`; пароль новый при каждом запуске.
5. **HttpServerErrors** сравнивал абсолютное число 5xx в секунду с 0.05, а подпись говорила о процентах.
   Теперь считается доля от всех ответов.
6. `run.sh` ссылался на `test_prometheus.sh`, которого не было, - тест добавлен.
7. Добавлены cAdvisor (Linux-метрики каждого контейнера), Grafana с дашбордом, три новые метрики приложения.

## Ограничения

- На Windows `node-exporter` видит виртуальную машину WSL2 Docker Desktop, а не саму Windows.
- cAdvisor работает без `--privileged` на cgroup v2 (WSL2, современные Linux). На старых системах с cgroup v1
  часть метрик может отсутствовать; тогда добавьте `--privileged` в `run.sh` осознанно.
- Метрики приложения по HTTP без TLS: порт 8001 доступен только во внутренних сетях.
