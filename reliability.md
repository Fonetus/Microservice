# Параметры обслуживания Cinema Booking System

## 1. SLA / SLO / SLI

### SLA (Service Level Agreement)
**Целевая доступность:** 99.9% (три девятки)

| Период | Допустимый простой |
|--------|--------------------|
| Год    | 8.76 часа          |
| Месяц  | 43.2 минуты        |
| Неделя | 10.08 минуты       |
| День   | 1.44 минуты        |

### SLO (Service Level Objective)

| Метрика                      | Целевое значение |
|------------------------------|------------------|
| Доступность API              | 99.9%            |
| p95 latency POST /movies     | < 500 мс         |
| p95 latency GET /movies/{id} | < 100 мс         |
| Error rate (5xx)             | < 1%             |

### SLI (Service Level Indicator) — Фактические метрики
- **Uptime:** процент успешных запросов за период
- **Latency:** время ответа сервиса (p50, p95, p99)
- **Error rate:** доля 5xx ответов от общего числа запросов

---

## 2. MTBF / MTTR

### MTBF (Mean Time Between Failures) — Среднее время между отказами
**Расчёт:** При доступности 99.9% и MTTR = 1 час:
MTBF = (Uptime × MTTR) / (1 - Uptime) = (0.999 × 1) / 0.001 = 999 часов


### MTTR (Mean Time To Repair)
**Целевое значение:** 1 час
**Стратегия достижения:**
- Автоматический restart контейнеров через Docker (`--restart: always`)
- Health checks для раннего обнаружения сбоев
- Резервные копии БД для быстрого восстановления данных
- Watchdog-скрипт для мониторинга и перезапуска в WSL2

### RTO / RPO
| Метрика | Значение | Описание |
|---------|----------|----------|
| RTO (Recovery Time Objective) | 1 час | Допустимое время простоя до восстановления |
| RPO (Recovery Point Objective) | 24 часа | Допустимая потеря данных при ежедневном бэкапе |

---

### 3. CLI (Critical Level Indicator)
| Компонент      | Критический порог              | Действие                          |
|----------------|--------------------------------|-----------------------------------|
| PostgreSQL     | CPU > 90% более 5 мин          | Алерт + масштабирование           |
| PostgreSQL     | Диск > 85%                     | Алерт + очистка старых бэкапов    |
| Redis          | Память > 80%                   | Алерт + очистка кэша              |
| RabbitMQ       | Очередь > 10000 сообщений      | Алерт + добавление consumer       |
| booking-service| Error rate > 5%                | Алерт + rollback                  |
| booking-service| p95 latency > 1000 мс          | Алерт + анализ узких мест         |

---

## 4. Отказоустойчивость компонентов

### booking-service
- **Restart policy:** `always` (автоматический перезапуск при падении)
- **Health check:** HTTP GET /health каждые 30 секунд
- **Graceful shutdown:** корректное закрытие соединений при остановке

### PostgreSQL
- **Restart policy:** `always`
- **Volume:** данные сохраняются между перезапусками
- **Backup:** ежедневный полный бэкап + очистка старых бэкапов в /backups
- **Automatic recovery:** встроенный механизм восстановления после аварийного завершения

### Redis
- **Restart policy:** `always`
- **Данные:** кэш восстанавливаем, потеря не критична

### RabbitMQ
- **Restart policy:** `always`
- **Durable queues:** сообщения сохраняются при перезапуске

## 5. Ограничения тестовой среды

В проекте используется Docker Desktop на Windows с WSL2.

**Известное ограничение:** политика `--restart always` не всегда корректно срабатывает в WSL2 при внезапном падении контейнера.

**Решение:** watchdog-скрипт (`watchdog.sh`), который мониторит состояние контейнеров и автоматически перезапускает их при падении.

В production-среде (нативный Linux) штатный механизм Docker работает без дополнительных инструментов.

## 6. Как измеряются SLI и пороги

С появлением мониторинга показатели из разделов 1 и 3 считаются автоматически (`docs/monitoring.md`):

| Показатель | Метрика / правило |
|------------|-------------------|
| Доступность | `up`, `haproxy_server_status` -> тревоги `TargetDown`, `AppReplicaDown` |
| Error rate 5xx | `cinema_http_requests_total{status=~"5.."}` -> `HttpServerErrors` (> 5%) |
| p95 GET /movies/{id} < 100 мс | `cinema_http_request_duration_seconds` -> `SlowMovieReads` |
| Диск > 85%, Redis > 80%, очередь RabbitMQ | `HostDiskAlmostFull`, `RedisMemoryHigh`, `RabbitQueueBacklog` |
| Сбой компонента (для MTTR важно узнать сразу) | АЛЕРТ Kibana по журналам (`docs/siem.md`) |
