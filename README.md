# Microservice "Cinema Booking"

Публичный вход — WAF (`https://localhost:18443` по умолчанию, NGINX + ModSecurity/CRS, лимит 10 req/min),
дальше HAProxy балансирует между репликами по mTLS. Схема зон — `firewall_rules.md`, WAF — `docs/waf.md`.

```bash
./certs/pki.sh issue edge   # после изменения SAN добавить IP WAF 10.10.1.3
./run.sh                    # поднимает WAF, HAProxy, реплики и хранилища
                            # HOST_WAF_PORT=8443 ./run.sh — если Windows не резервирует 8443
./test_waf.sh               # ДЗ 8: лимит, SQLi, сканер, обход WAF
./test_security.sh          # ДЗ 7: TLS, RBAC, ACL (теперь через WAF)
./loadtest.sh 30 50 run     # нагрузка через WAF
```

## Мониторинг

| Подсистема | Что | URL (только с этой машины) | Проверка | Описание |
|------------|-----|---------------------------|----------|----------|
| Технический | Prometheus + экспортеры (Linux, контейнеры, PostgreSQL, Redis, RabbitMQ, HAProxy, nginx) + свои метрики приложения + Grafana | Prometheus `http://localhost:19090`, Grafana `http://localhost:13000` (admin) | `./test_prometheus.sh` | `docs/monitoring.md` |
| ИБ | ELK: Filebeat собирает журналы всех контейнеров, Elasticsearch хранит, Kibana ищет и оповещает (АЛЕРТ - сбой компонента, ВАРНИНГ - подбор пароля) | Kibana `http://localhost:15601` (elastic) | `./test_siem.sh` | `docs/siem.md` |

Пароли Grafana и Kibana: `GRAFANA_ADMIN_PASSWORD` / `ELASTIC_PASSWORD` в `.env`, иначе файлы в `siem/.secrets/`
(создаются при первом запуске). Без ELK (мало памяти): `SIEM=0 ./run.sh`.
