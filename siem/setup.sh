#!/bin/bash
# Настройка подсистемы мониторинга ИБ (Elasticsearch + Kibana). Вызывается из run.sh;
# можно запустить и вручную на работающей системе, чтобы заново применить настройки:
#
#   ./siem/setup.sh es       служебные пользователи, роль Filebeat, индекс уведомлений
#   ./siem/setup.sh kibana   data views, коннекторы и два правила (алерт и варнинг)
#   ./siem/setup.sh all      оба шага
#
# Нужны переменные ELASTIC_PASSWORD, KIBANA_SYSTEM_PASSWORD, FILEBEAT_PASSWORD (run.sh экспортирует их
# из .env или из siem/.secrets). Запросы выполняются curl ВНУТРИ контейнеров elasticsearch/kibana,
# поэтому на хосте ничего ставить не нужно, а пароли не попадают в командную строку процессов.
set -euo pipefail
cd "$(dirname "$0")/.."

PY_BIN=$(command -v python3 || command -v python)
SECRETS=siem/.secrets
for v in ELASTIC_PASSWORD KIBANA_SYSTEM_PASSWORD FILEBEAT_PASSWORD; do
  if [ -z "${!v:-}" ] && [ -s "$SECRETS/$v" ]; then printf -v "$v" '%s' "$(tr -d '\r\n' < "$SECRETS/$v")"; fi
  [ -n "${!v:-}" ] || { echo "!!! нет $v (запустите ./run.sh или задайте в .env)"; exit 1; }
done
export ES_AUTH="elastic:$ELASTIC_PASSWORD"

# Фиксированные ID (UUID): повторный запуск заменяет объекты, а не плодит копии
CONN_LOG=7f3b2c1e-8a4d-4f6b-9c2e-1a5d3e7f9b01
CONN_IDX=7f3b2c1e-8a4d-4f6b-9c2e-1a5d3e7f9b02
RULE_FAILURE=5c1e9a7b-3d2f-4e8a-b6c4-0f9e8d7c6b01
RULE_WARNING=5c1e9a7b-3d2f-4e8a-b6c4-0f9e8d7c6b02

# api es|kb METHOD PATH [файл с телом | -]   печатает тело ответа, код ответа - в $API_CODE
API_CODE=
api() {
  local target=$1 method=$2 path=$3 body=${4:-} out
  local cmd
  if [ "$target" = es ]; then
    cmd='curl -sS --cacert config/certs/ca.crt -u "$ES_AUTH" -H "Content-Type: application/json" -X "$0" "https://127.0.0.1:9200$1" --data-binary @- -w "\n%{http_code}"'
    target=cinema_elasticsearch
  else
    cmd='curl -sS -u "$ES_AUTH" -H "kbn-xsrf: true" -H "Content-Type: application/json" -X "$0" "http://127.0.0.1:5601$1" --data-binary @- -w "\n%{http_code}"'
    target=cinema_kibana
  fi
  if [ -z "$body" ]; then
    out=$(docker exec -i -e ES_AUTH "$target" sh -c "$cmd" "$method" "$path" < /dev/null) || true
  elif [ "$body" = - ]; then
    out=$(docker exec -i -e ES_AUTH "$target" sh -c "$cmd" "$method" "$path") || true
  else
    out=$(docker exec -i -e ES_AUTH "$target" sh -c "$cmd" "$method" "$path" < "$body") || true
  fi
  API_CODE=${out##*$'\n'}
  printf '%s' "${out%$'\n'*}"
}
# must <ожидаемые коды через |> <описание> -- api ...
# (api вызывается без $(...), чтобы API_CODE остался в этой оболочке; тело ответа - во временном файле)
BODY_FILE=$(mktemp); trap 'rm -f "$BODY_FILE"' EXIT
must() {
  local ok=$1 what=$2; shift 3
  api "$@" > "$BODY_FILE"
  if [[ "|$ok|" == *"|$API_CODE|"* ]]; then echo "  + $what"; else
    echo "!!! $what: HTTP ${API_CODE:-нет ответа}"; head -c 1500 "$BODY_FILE"; echo; exit 1; fi
}
json() { "$PY_BIN" -c 'import json,sys; print(json.dumps(dict(a.split("=",1) for a in sys.argv[1:])))' "$@"; }

setup_es() {
  echo "SIEM: Elasticsearch - служебные пользователи и индекс уведомлений"
  json password="$KIBANA_SYSTEM_PASSWORD" | \
    must 200 "пароль kibana_system" -- es POST /_security/user/kibana_system/_password -

  # Filebeat: только запись в cinema-logs-* (и загрузка своего шаблона индекса). Ни чтения, ни удаления.
  must 200 "роль cinema_filebeat_writer" -- es PUT /_security/role/cinema_filebeat_writer - <<'JSON'
{"cluster": ["monitor", "read_ilm", "read_pipeline", "manage_index_templates"],
 "indices": [{"names": ["cinema-logs-*"],
              "privileges": ["create_doc", "create_index", "auto_configure", "view_index_metadata"]}]}
JSON
  "$PY_BIN" -c 'import json,sys; print(json.dumps({"password": sys.argv[1], "roles": ["cinema_filebeat_writer"], "full_name": "Filebeat (Cinema Booking)"}))' \
    "$FILEBEAT_PASSWORD" | must 200 "пользователь cinema_filebeat" -- es PUT /_security/user/cinema_filebeat -

  # Индекс, куда коннектор Index пишет уведомления: создаём заранее со схемой (400 = уже есть)
  must "200|400" "индекс cinema-security-alerts" -- es PUT /cinema-security-alerts siem/kibana/index_alerts_mapping.json
}

setup_kibana() {
  echo "SIEM: Kibana - data views, коннекторы, правила"
  must 200 "data view cinema-logs-*" -- kb POST /api/data_views/data_view siem/kibana/dataview_logs.json
  must 200 "data view cinema-security-alerts" -- kb POST /api/data_views/data_view siem/kibana/dataview_alerts.json

  # Сначала удаляем старые правила и коннекторы с теми же ID (404 = их ещё не было)
  for id in $RULE_FAILURE $RULE_WARNING; do must "204|404" "удалено старое правило $id" -- kb DELETE "/api/alerting/rule/$id"; done
  for id in $CONN_LOG $CONN_IDX; do must "204|404" "удалён старый коннектор $id" -- kb DELETE "/api/actions/connector/$id"; done

  must 200 "коннектор Server log (журнал Kibana)" -- kb POST "/api/actions/connector/$CONN_LOG" siem/kibana/connector_server_log.json
  must 200 "коннектор Index (cinema-security-alerts)" -- kb POST "/api/actions/connector/$CONN_IDX" siem/kibana/connector_alerts_index.json
  must 200 "правило-АЛЕРТ: сбой компонента" -- kb POST "/api/alerting/rule/$RULE_FAILURE" siem/kibana/rule_failure_alert.json
  must 200 "правило-ВАРНИНГ: подбор пароля / отказы доступа" -- kb POST "/api/alerting/rule/$RULE_WARNING" siem/kibana/rule_security_warning.json
}

case "${1:-all}" in
  es)     setup_es ;;
  kibana) setup_kibana ;;
  all)    setup_es; setup_kibana ;;
  *) sed -n '2,8p' "$0"; exit 1 ;;
esac
