# Мониторинг ИБ: ELK (Elasticsearch + Kibana + Filebeat)

## Почему ELK

Из трёх вариантов задания (Splunk, ELK, Graylog) выбран ELK:

- **Splunk** - закрытый продукт: бесплатная лицензия ограничена по объёму и без алертов, образ тяжёлый.
- **Graylog** требует три сервиса (Graylog, MongoDB, OpenSearch) и настройку через собственный API.
- **ELK** в бесплатной лицензии Basic даёт всё нужное: сбор журналов (Filebeat), хранение и поиск
  (Elasticsearch), интерфейс и правила оповещения (Kibana Alerting) с коннекторами **Index** и **Server log**.

Logstash не используется: разбор журналов (JSON приложения, аудит ModSecurity, имя компонента) делают
процессоры Filebeat - это на один сервис и ~1 ГБ памяти меньше.

## Схема

```
 Все контейнеры cinema_* ── stdout/stderr ──> json-файлы Docker /var/lib/docker/containers
                                                     │ (только чтение)
 Log Zone 10.10.5.0/28                               v
 ┌──────────────────────────────────────────────────────────────┐
 │ Filebeat .4 ──TLS, cinema_filebeat (только запись)──> Elasticsearch .2 │
 │                                                       ^  индекс cinema-logs-ГГГГ.ММ.ДД
 │ Kibana .3 ──TLS, kibana_system───────────────────────┘  индекс cinema-security-alerts
 │   правила: АЛЕРТ и ВАРНИНГ (каждые 30 с) -> коннекторы Index и Server log
 └──────────────────────────────────────────────────────────────┘
 Kibana UI: http://localhost:15601 (elastic / пароль)     Elasticsearch на хост не публикуется
```

## 1. Подсистема мониторинга ИБ

| Контейнер | Образ | Настройка |
|-----------|-------|-----------|
| `cinema_elasticsearch` | elasticsearch 8.15.3 | single-node, security включена, HTTP только по TLS (сертификат `siem` из PKI проекта, `certs/pki.sh`), куча 512 МБ, данные в томе `es_data` |
| `cinema_kibana` | kibana 8.15.3 | `siem/kibana/kibana.yml`: подключение к ES по TLS с проверкой по CA, постоянный ключ шифрования правил, телеметрия выключена |
| `cinema_filebeat` | filebeat 8.15.3 | `siem/filebeat/filebeat.yml` |

Пользователи Elasticsearch (создаёт `siem/setup.sh es`):

| Пользователь | Права | Кто |
|--------------|-------|-----|
| `elastic` | суперпользователь | вход в Kibana, настройка |
| `kibana_system` | служебная роль Kibana | Kibana -> Elasticsearch |
| `cinema_filebeat` | роль `cinema_filebeat_writer`: только `create_doc`/`create_index` в `cinema-logs-*` и загрузка шаблона | Filebeat. Даже украденный пароль не позволяет читать или удалять журналы |

Пароли - в `.env` (`ELASTIC_PASSWORD`) или генерируются один раз в `siem/.secrets/` (в `.gitignore`).
`ELASTIC_PASSWORD` применяется только при **первом** запуске Elasticsearch (хранится в томе `es_data`);
чтобы сменить его позже: `docker volume rm es_data` или API `_security/user/elastic/_password`.

## 2. Экспорт журналов всех компонентов

Filebeat читает json-журналы Docker всех контейнеров, по ID находит имя контейнера (`add_docker_metadata`)
и оставляет только `cinema_*`. Поля, по которым удобно искать:

| Поле | Пример | Откуда |
|------|--------|--------|
| `cinema.component` | `waf`, `haproxy`, `booking_app`, `postgres`, `redis`, `rabbitmq`, `prometheus`, `grafana`, `elasticsearch`, `kibana`, ... | имя контейнера без `cinema_` и номера реплики |
| `cinema.zone` | `public`, `internal`, `data`, `monitor`, `log` | зона по компоненту |
| `container.name` | `cinema_booking_app_2` | Docker |
| `app.level`, `app.logger`, `app.event`, `app.kv.*`, `app.msg`, `app.instance` | `WARNING`, `security`, `login_failed`, `app.kv.ip: 10.10.1.10` | приложение пишет JSON (`JsonLogFormatter` в `app.py`) |
| `modsec.transaction.*` | правила ModSecurity, сработавшие на запрос | аудит WAF в JSON |

Изменение в `app.py`: журнал теперь пишется одной JSON-строкой на событие. Сообщения журнала безопасности
(`seclog`) имеют вид `событие ключ=значение ...` - первое слово становится `app.event`, пары - `app.kv`.
Шум (health checks `GET /health` каждые 2 с) отбрасывается ещё в Filebeat.

Полезные запросы в Kibana -> Discover, data view **«Cinema: журналы всех компонентов»** (KQL):

```
app.logger : "security"                                   все события ИБ приложения
app.event : ("login_failed" or "login_blocked")           подбор пароля
app.event : "acl_denied"                                  отказы по ACL
cinema.component : "waf" and modsec.transaction.messages.details.ruleId : ("1001" or "1002")   блокировки WAF (SQLi, сканеры)
cinema.component : "haproxy" and message : "DOWN"         реплики, выведенные из балансировки
cinema.component : "postgres" and message : "authentication failed"   подбор пароля к БД
```

## 3. Уведомления: один АЛЕРТ и один ВАРНИНГ

Оба правила - тип **Elasticsearch query**, выполняются каждые 30 секунд по окну в 1 минуту, учитывают
только новые записи (`excludeHitsFromPreviousRun`). Определения - `siem/kibana/rule_*.json`.

| | АЛЕРТ (сбой) | ВАРНИНГ (нештатная ситуация) |
|-|--------------|------------------------------|
| Правило | `[АЛЕРТ] Сбой компонента Cinema Booking` | `[ВАРНИНГ] Нештатная активность: подбор пароля / отказы доступа` |
| Условие | хотя бы 1 событие: HAProxy `is DOWN` / `has no server available`; приложение `ERROR`/`CRITICAL`; PostgreSQL `PANIC` или остановка; остановка Redis или RabbitMQ | 5 и более событий `app.logger=security` уровня `WARNING` за минуту: неудачные входы, блокировка входа, отказы ACL и RBAC |
| Почему так | отказ компонента означает простой или деградацию - нужна реакция сразу | единичная ошибка пароля - норма, серия - признак подбора или сканирования, нужно посмотреть |
| Уведомление | `severity: critical` в индекс `cinema-security-alerts` + запись уровня `error` в журнал Kibana | `severity: warning` в индекс + запись уровня `warn` в журнал Kibana |

Уведомление приходит один раз при срабатывании (`onActionGroupChange`), а не каждые 30 секунд.
Где смотреть: Kibana -> Stack Management -> Rules (история срабатываний); Discover -> data view
**«Cinema: уведомления ИБ»**; `docker logs cinema_kibana | grep CINEMA`.

Почему коннекторы Index и Server log: только они входят в бесплатную лицензию Basic. Email, Slack,
Telegram (webhook) требуют платной подписки; при её наличии достаточно добавить коннектор в `actions` правил.

## 4. Проверка

```bash
./run.sh                 # поднимает ELK последним (Kibana стартует 1-2 минуты)
./test_siem.sh           # журналы всех компонентов, правила, ВАРНИНГ (6 неверных паролей) и
                         # АЛЕРТ (остановка последней реплики, затем она запускается снова)
./test_siem.sh --no-failure   # без остановки реплики
```

Вручную: 6 раз войти с неверным паролем -> через 30-60 с варнинг; `docker stop cinema_booking_app_3` ->
через ~10 с HAProxy пишет `is DOWN` -> через 30-60 с алерт.

Повторно применить настройки ELK на работающей системе: `./siem/setup.sh all`.

## Ограничения и требования

- Нужно ~2,5 ГБ памяти под ELK (Elasticsearch 1 ГБ, Kibana 1,5 ГБ); всей системе - не меньше 6 ГБ у Docker.
  На слабой машине: `SIEM=0 ./run.sh` (всё, кроме ELK).
- Если Elasticsearch падает с ошибкой `vm.max_map_count`, на Windows выполните
  `wsl -d docker-desktop sysctl -w vm.max_map_count=262144` (в `run.sh` уже включён `node.store.allow_mmap=false`).
- Filebeat получает `docker.sock` (только чтение) для имён контейнеров и работает от root для чтения
  журналов Docker. Это осознанный компромисс: у контейнера нет опубликованных портов и сетей, кроме Log Zone.
- Kibana UI работает по HTTP на `127.0.0.1`, как Prometheus и Grafana. Трафик Kibana/Filebeat ->
  Elasticsearch шифруется (это же условие для Kibana Alerting: ключи API требуют TLS).
- Срок хранения журналов не ограничен политикой ILM (учебный стенд); старые дневные индексы удаляются
  вручную в Kibana -> Stack Management -> Index Management.
