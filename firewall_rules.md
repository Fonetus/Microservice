# FireWall Rules для Cinema Booking System

## Сетевая топология

| Зона | Подсеть | Компоненты | IP-адреса |
|------|---------|------------|-----------|
| Public Zone | 10.10.1.0/28 | WAF (NGINX + ModSecurity/CRS), HAProxy (frontend только внутри) | WAF 10.10.1.3 (публичный вход), HAProxy 10.10.1.2 (10.10.1.1 - шлюз Docker) |
| Internal Zone | 10.10.2.0/28 | booking-service, реплики 1..N; HAProxy и WAF (второй интерфейс) | реплики 10.10.2.2 ... 10.10.2.(1+N), HAProxy 10.10.2.14, WAF 10.10.2.11 |
| Data Zone | 10.10.3.0/28 | postgres, redis, rabbitmq; реплики booking-service (второй интерфейс); экспортеры и Prometheus (второй интерфейс) | 10.10.3.2, 10.10.3.3, 10.10.3.4; реплики 10.10.3.5 ... 10.10.3.(4+N); postgres-exporter 10.10.3.12, redis-exporter 10.10.3.13, Prometheus 10.10.3.14 |
| Monitor Zone | 10.10.4.0/28 | Prometheus, node-exporter, cAdvisor, postgres/redis/nginx-экспортеры, Grafana | Prometheus .2, node .3, cAdvisor .4, postgres-exp .5, redis-exp .6, nginx-exp .7, Grafana .8 |
| Log Zone | 10.10.5.0/28 | Elasticsearch, Kibana, Filebeat (мониторинг ИБ) | Elasticsearch .2, Kibana .3, Filebeat .4 |

Число реплик N задаётся при запуске (`REPLICAS`, по умолчанию 3, максимум 7: адреса .12-.14 в Internal и Data заняты экспортерами и Prometheus). Двухинтерфейсные контейнеры: HAProxy и WAF
соединяют Public и Internal, реплики - Internal и Data. Прямой путь из Public в Internal и Data отсутствует.

---

## FireWall Rules для WAF и HAProxy (Public/Internal Zone)

| Hostname | Direction | Proto | SRC IP | SRC Port | DST IP | DST Port | Обоснование |
|----------|-----------|-------|--------|----------|--------|----------|-------------|
| waf | IN | TCP | internet | * | 10.10.1.3 | 8443 | Публичная точка входа (ДЗ 8): TLS terminates на WAF, лимит 10 req/min и ModSecurity/CRS. На хосте по умолчанию проброшен как 18443->8443 (Windows резервирует 8404/8443). Открытого HTTP-порта нет |
| waf | OUT | TCP | 10.10.2.11 | * | 10.10.2.14 | 8443 | Проксирование на HAProxy по TLS, сертификат проверяется по CA |
| waf | OUT | * | 10.10.1.3 | * | 10.10.3.0/28 | * | **ЗАПРЕЩЕНО** - маршрута в Data Zone нет |
| haproxy | IN | TCP | 10.10.2.11 (WAF) | * | 10.10.2.14 | 8443 | frontend слушает только внутренний интерфейс: обойти WAF из Public Zone нельзя |
| haproxy | IN | TCP | 127.0.0.1 (хост) | * | 10.10.1.2 | 8404 | Страница статистики, только с локальной машины |
| haproxy | OUT | TCP | 10.10.2.14 | * | реплики 10.10.2.2 ... | 8000 | Проксирование запросов и health checks (`GET /health`) на реплики; соединение шифруется (TLS), сертификат реплики проверяется по CA и CRL |
| haproxy | OUT | * | 10.10.2.14 | * | 10.10.3.0/28 | * | **ЗАПРЕЩЕНО** - маршрута в Data Zone нет, балансировщик не обращается к хранилищам |

Балансировщик больше не публичный вход: его frontend слушает `10.10.2.14`, наружу выставлен только WAF. Сегментация по-прежнему
опирается на Docker-сети, таймауты (`timeout http-request 10s` против slowloris), `maxconn` на реплику и health checks.
WAF добавляет разбор HTTP: лимит 10 запросов/минуту с адреса и свои правила поверх OWASP CRS (см. раздел ДЗ 8 ниже).

---

## FireWall Rules для booking-service (Internal Zone)

| Hostname | Direction | Proto | SRC IP | SRC Port | DST IP | DST Port | Обоснование |
|----------|-----------|-------|--------|----------|--------|----------|-------------|
| booking-service | IN | TCP | 10.10.2.14 (HAProxy) | * | реплика 10.10.2.x | 8000 | Запросы от балансировщика и его health checks, только по TLS (прямой доступ из интернета и Public Zone отсутствует) |
| booking-service | OUT | TCP | реплика 10.10.3.x | * | 10.10.3.2 | 5432 | Доступ к PostgreSQL (явное разрешение) |
| booking-service | OUT | TCP | реплика 10.10.3.x | * | 10.10.3.3 | 6379 | Доступ к Redis (явное разрешение) |
| booking-service | OUT | TCP | реплика 10.10.3.x | * | 10.10.3.4 | 5672 | Доступ к RabbitMQ (явное разрешение) |
| booking-service | OUT | ICMP | реплика 10.10.3.x | * | 10.10.3.0/28 | * | Диагностика сети |

---

## FireWall Rules для postgres (Data Zone)

| Hostname | Direction | Proto | SRC IP | SRC Port | DST IP | DST Port | Обоснование |
|----------|-----------|-------|--------|----------|--------|----------|-------------|
| postgres | IN | TCP | реплика 10.10.3.x | * | 10.10.3.2 | 5432 | Приём запросов от booking-service (явное разрешение) |
| postgres | OUT | TCP | 10.10.3.2 | * | 10.10.2.0/28 | * | **ЗАПРЕЩЕНО** - DROP (принцип минимальности; в список запрета входят и все адреса реплик 10.10.3.5 ...) |
| postgres | OUT | TCP | 10.10.3.2 | * | 10.10.3.3 | * | **ЗАПРЕЩЕНО** - DROP (изоляция в Data Zone) |
| postgres | OUT | TCP | 10.10.3.2 | * | 10.10.3.4 | * | **ЗАПРЕЩЕНО** - DROP (изоляция в Data Zone) |
| postgres | OUT | ICMP | 10.10.3.2 | * | 10.10.2.0/28 | * | **ЗАПРЕЩЕНО** - DROP |

---

## FireWall Rules для redis (Data Zone)

| Hostname | Direction | Proto | SRC IP | SRC Port | DST IP | DST Port | Обоснование |
|----------|-----------|-------|--------|----------|--------|----------|-------------|
| redis | IN | TCP | реплика 10.10.3.x | * | 10.10.3.3 | 6379 | Приём запросов от booking-service (явное разрешение) |
| redis | OUT | TCP | 10.10.3.3 | * | 10.10.2.0/28 | * | **ЗАПРЕЩЕНО** - DROP (принцип минимальности; в список запрета входят и все адреса реплик 10.10.3.5 ...) |
| redis | OUT | TCP | 10.10.3.3 | * | 10.10.3.2 | * | **ЗАПРЕЩЕНО** - DROP (изоляция в Data Zone) |
| redis | OUT | TCP | 10.10.3.3 | * | 10.10.3.4 | * | **ЗАПРЕЩЕНО** - DROP (изоляция в Data Zone) |

---

## FireWall Rules для rabbitmq (Data Zone)

| Hostname | Direction | Proto | SRC IP | SRC Port | DST IP | DST Port | Обоснование |
|----------|-----------|-------|--------|----------|--------|----------|-------------|
| rabbitmq | IN | TCP | реплика 10.10.3.x | * | 10.10.3.4 | 5672 | Приём запросов от booking-service (явное разрешение) |
| rabbitmq | IN | TCP | любой (публикуется на 127.0.0.1 хоста) | * | 10.10.3.4 | 15672 | Management UI (только для разработки) |
| rabbitmq | OUT | TCP | 10.10.3.4 | * | 10.10.2.0/28 | * | **ЗАПРЕЩЕНО** - DROP (принцип минимальности; в список запрета входят и все адреса реплик 10.10.3.5 ...) |
| rabbitmq | OUT | TCP | 10.10.3.4 | * | 10.10.3.2 | * | **ЗАПРЕЩЕНО** - DROP (изоляция в Data Zone) |
| rabbitmq | OUT | TCP | 10.10.3.4 | * | 10.10.3.3 | * | **ЗАПРЕЩЕНО** - DROP (изоляция в Data Zone) |

---

## ДЗ 7: уровни защиты поверх сетевых правил

Сетевые правила (сегментация и iptables) отвечают на вопрос «кто может достучаться до порта». Встроенные меры приложения отвечают на вопросы «кто именно обращается» и «что ему разрешено»:

| Уровень | Мера | Где описано |
|---------|------|-------------|
| Сеть | Зоны Public/Internal/Data, iptables на хранилищах | выше |
| Адрес клиента | ACL приложения: allow/deny по IP-адресам и сетям | `docs/acl.md` |
| Канал | TLS 1.2+ на входе (HAProxy), повторное шифрование до реплик с проверкой сертификата и CRL | `docs/tls.md` |
| Личность и права | Вход по паролю, токены, RBAC: роли admin, manager, viewer, auditor и свои роли | `docs/rbac.md` |

Единственный открытый канал: консоль RabbitMQ `127.0.0.1:15672` (только для разработки, только loopback хоста). Хранилища (PostgreSQL, Redis, RabbitMQ) внутри Data Zone по-прежнему обмениваются с репликами без TLS: сегмент изолирован iptables. Шифрование Data Zone - следующий шаг, он описан в `docs/tls.md` (раздел «Ограничения»).

---

## ДЗ 8: наложенная защита HTTP (WAF)

| Уровень | Место | Условие | Действие | Обоснование |
|---------|-------|---------|----------|-------------|
| Лимит | nginx `limit_req` в WAF | более 10 запросов в минуту с `$remote_addr` | 429 | HTTP-флуд на витрину во время распродажи; ключ — реальный IP, так как TLS заканчивается на WAF |
| ModSecurity 1001 | `ARGS @detectSQLi` | SQL-инъекция в параметрах поиска/фильтров | 403 | Инцидент начинался с SQLi в поиске |
| ModSecurity 1002 | `REQUEST_HEADERS:User-Agent @pm sqlmap nikto nuclei` | сканер | 403 | Отсечение автоматической разведки без чёрных списков IP (NAT-safe) |

Конфиги: `waf/nginx/*.template`, `waf/rules/REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf`,
`waf/rules/REQUEST-902-CONFIG.conf` (тюнинг CRS под PATCH/DELETE и доступ по IP).
Проверка: `./test_waf.sh`. Подробности, этап внедрения и ограничения — `docs/waf.md`.
Исключение `10.10.1.8` из лимита существует только для стендовых тестов ДЗ 7, которые делают десятки запросов подряд с одного адреса.

---

## Мониторинг: Monitor Zone и Log Zone

Подробно: `docs/monitoring.md` (Prometheus + Grafana) и `docs/siem.md` (ELK).

| Hostname | Direction | Proto | SRC IP | DST IP | DST Port | Обоснование |
|----------|-----------|-------|--------|--------|----------|-------------|
| prometheus | OUT | TCP | 10.10.4.2 | 10.10.4.3-.8 | 9100, 8080, 9187, 9121, 9113, 3000 | Сбор метрик экспортеров и Grafana внутри Monitor Zone |
| prometheus | OUT | TCP | 10.10.2.13 | реплики 10.10.2.x, HAProxy 10.10.2.14 | 8001, 8405 | Свои метрики приложения и встроенный exporter HAProxy (мимо WAF и его лимита) |
| prometheus | OUT | TCP | 10.10.3.14 | 10.10.3.4 | 15692 | Встроенный exporter RabbitMQ (явное разрешение в iptables RabbitMQ) |
| postgres-exporter | OUT | TCP | 10.10.3.12 | 10.10.3.2 | 5432 | Роль `cinema_monitor` (только `pg_monitor`), явное разрешение в iptables PostgreSQL |
| redis-exporter | OUT | TCP | 10.10.3.13 | 10.10.3.3 | 6379 | Команда INFO, явное разрешение в iptables Redis |
| nginx-exporter | OUT | TCP | 10.10.2.12 | 10.10.2.11 | 8080 | `stub_status` WAF, `allow 10.10.2.12; deny all` |
| postgres / redis / rabbitmq | OUT | * | 10.10.3.2-.4 | 10.10.3.12-.14, 10.10.4.0/28, 10.10.5.0/28 | * | **ЗАПРЕЩЕНО** - DROP: хранилище отвечает экспортерам, но само к ним не подключается |
| grafana | IN | TCP | 127.0.0.1 (хост) | 10.10.4.8 | 3000 | UI только с локальной машины (`127.0.0.1:13000`) |
| filebeat | OUT | TCP | 10.10.5.4 | 10.10.5.2 | 9200 | Отправка журналов по TLS, пользователь с правом только записи в `cinema-logs-*` |
| kibana | OUT | TCP | 10.10.5.3 | 10.10.5.2 | 9200 | Kibana -> Elasticsearch по TLS (`kibana_system`) |
| kibana | IN | TCP | 127.0.0.1 (хост) | 10.10.5.3 | 5601 | UI только с локальной машины (`127.0.0.1:15601`) |
| elasticsearch | IN | TCP | любой | 10.10.5.2 | 9200 | **Не публикуется на хост**; в Log Zone нет других участников, кроме Kibana и Filebeat |

Log Zone не подключена ни к одной рабочей зоне: Filebeat читает журналы не по сети, а из файлов Docker
(`/var/lib/docker/containers`, только чтение), поэтому компрометация SIEM не даёт сетевого пути к данным.

