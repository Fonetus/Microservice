#!/bin/bash
# Проверка мониторинга ИБ (Elasticsearch + Kibana + Filebeat):
#  1) журналы ВСЕХ компонентов системы попадают в Elasticsearch (индекс cinema-logs-*);
#  2) оба правила Kibana созданы и включены;
#  3) ВАРНИНГ: 6 неверных паролей подряд -> правило «нештатная активность» -> уведомление;
#  4) АЛЕРТ: остановка одной реплики -> HAProxy пишет «is DOWN» -> правило «сбой компонента» -> уведомление.
#     Реплика затем запускается обратно. Пропустить этот шаг: ./test_siem.sh --no-failure
# Уведомления проверяются в индексе cinema-security-alerts (коннектор Index) и в журнале Kibana
# (коннектор Server log). Код возврата = число проваленных проверок.
cd "$(dirname "$0")"
FAILED=0
PY=$(command -v python3 || command -v python)
docker inspect cinema_kibana >/dev/null 2>&1 || { echo "ELK не запущен: ./run.sh (без SIEM=0)"; exit 1; }

ok()   { echo "+ OK    $1"; }
fail() { echo "- FAIL  $1"; FAILED=$((FAILED + 1)); }
secret_value() {
  local v
  # Значение из .env: убрать CR, пробелы по краям, inline-комментарий (пробел + #) и кавычки.
  v=$(tr -d '\r' < .env 2>/dev/null | sed -n "s/^[[:space:]]*$1=//p" | tail -1)
  v=$(printf '%s' "$v" | sed -e 's/[[:space:]]\{1,\}#.*$//' \
    -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")
  [ -z "$v" ] && [ -s "siem/.secrets/$1" ] && v=$(tr -d '\r\n' < "siem/.secrets/$1")
  printf '%s' "$v"
}
export ES_AUTH="elastic:$(secret_value ELASTIC_PASSWORD)"
es() {   # es METHOD PATH [тело JSON]
  printf '%s' "${3:-}" | docker exec -i -e ES_AUTH cinema_elasticsearch sh -c \
    'curl -sS --cacert config/certs/ca.crt -u "$ES_AUTH" -H "Content-Type: application/json" -X "$0" "https://127.0.0.1:9200$1" --data-binary @-' "$1" "$2"
}
kb() {
  docker exec -e ES_AUTH cinema_kibana sh -c 'curl -sS -u "$ES_AUTH" "http://127.0.0.1:5601$0"' "$1"
}
jget() { "$PY" -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>/dev/null; }
# ждёт уведомление уровня $1, созданное после момента $2 (ISO), не дольше $3 секунд
wait_alert() {
  local sev=$1 since=$2 limit=$3 n
  for _ in $(seq 1 $((limit / 5))); do
    n=$(es POST /cinema-security-alerts/_count "{\"query\":{\"bool\":{\"filter\":[{\"term\":{\"severity\":\"$sev\"}},{\"range\":{\"@timestamp\":{\"gte\":\"$since\"}}}]}}}" | jget 'd["count"]')
    [ "${n:-0}" -gt 0 ] && return 0
    sleep 5
  done
  return 1
}

echo "============================================="
echo "SIEM Test - Cinema Booking (ELK)"
echo "============================================="

echo ""
echo "1. Журналы компонентов в Elasticsearch (за последние 24 ч)"
echo "---------------------------------------------"
comps=$(es POST "/cinema-logs-*/_search" '{"size":0,"query":{"range":{"@timestamp":{"gte":"now-24h"}}},"aggs":{"c":{"terms":{"field":"cinema.component","size":50}}}}' \
  | jget '"\n".join("%s %s" % (b["key"], b["doc_count"]) for b in d["aggregations"]["c"]["buckets"])')
printf '%s\n' "$comps" | sed 's/^/   /'
for c in waf haproxy booking_app postgres redis rabbitmq prometheus grafana elasticsearch kibana; do
  if printf '%s\n' "$comps" | grep -q "^$c "; then ok "есть журналы: $c"; else fail "нет журналов: $c"; fi
done
sec=$(es POST "/cinema-logs-*/_count" '{"query":{"bool":{"filter":[{"term":{"app.logger":"security"}}]}}}' | jget 'd["count"]')
echo "   событий журнала безопасности приложения (app.logger=security): ${sec:-0}"

echo ""
echo "2. Правила Kibana"
echo "---------------------------------------------"
for id in 5c1e9a7b-3d2f-4e8a-b6c4-0f9e8d7c6b01 5c1e9a7b-3d2f-4e8a-b6c4-0f9e8d7c6b02; do
  info=$(kb "/api/alerting/rule/$id" | jget '"%s|%s|%s" % (d["name"], d["enabled"], d.get("execution_status", {}).get("status"))')
  name=${info%%|*}; rest=${info#*|}
  if [ "${rest%%|*}" = True ]; then ok "$name (последний запуск: ${rest#*|})"; else fail "правило $id не найдено или выключено"; fi
done

echo ""
echo "3. ВАРНИНГ: подбор пароля (6 неверных паролей с 10.10.1.10 через WAF)"
echo "---------------------------------------------"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
codes=$(docker run --rm --network cinema_public_net --ip 10.10.1.10 -v "$(pwd)/certs/live:/certs:ro" \
  --entrypoint python cinema_booking_app -c '
import json, ssl, urllib.request as u, urllib.error as e
c = ssl.create_default_context(cafile="/certs/ca.crt"); c.check_hostname = False
out = []
for i in range(6):
    r = u.Request("https://10.10.1.3:8443/auth/login", method="POST",
                  data=json.dumps({"username": "siem_probe", "password": "wrong-%d" % i}).encode(),
                  headers={"Content-Type": "application/json"})
    try:
        out.append(str(u.urlopen(r, context=c, timeout=5).status))
    except e.HTTPError as x:
        out.append(str(x.code))
print(" ".join(out))')
echo "   коды ответов: $codes   (401 - неверный пароль, 429 - вход заблокирован)"
echo "   ждём уведомление (правило выполняется раз в 30 с, до 150 с) ..."
if wait_alert warning "$since" 150; then ok "ВАРНИНГ записан в cinema-security-alerts"; else fail "ВАРНИНГ не появился за 150 с"; fi

if [ "${1:-}" != "--no-failure" ]; then
  echo ""
  echo "4. АЛЕРТ: сбой реплики (остановка последней реплики)"
  echo "---------------------------------------------"
  victim=$(docker ps --format '{{.Names}}' | grep -E '^cinema_booking_app_[0-9]+$' | sort -V | tail -1)
  [ "$(docker ps --format '{{.Names}}' | grep -cE '^cinema_booking_app_[0-9]+$')" -lt 2 ] && echo "   (одна реплика: на время теста API будет недоступен)"
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  docker stop "$victim" >/dev/null && echo "   остановлена $victim"
  echo "   ждём уведомление (до 150 с) ..."
  if wait_alert critical "$since" 150; then ok "АЛЕРТ записан в cinema-security-alerts"; else fail "АЛЕРТ не появился за 150 с"; fi
  docker start "$victim" >/dev/null && echo "   $victim запущена снова"
fi

echo ""
echo "5. Уведомления в журнале Kibana (коннектор Server log)"
echo "---------------------------------------------"
docker logs --since 10m cinema_kibana 2>&1 | grep -E "CINEMA (WARNING|CRITICAL)" | tail -4 | cut -c1-220 | sed 's/^/   /'
echo ""
echo "   Последние уведомления (индекс cinema-security-alerts):"
es POST /cinema-security-alerts/_search '{"size":4,"sort":[{"@timestamp":"desc"}]}' \
  | jget '"\n".join("   %s  %-8s %s (совпадений: %s)" % (h["_source"]["@timestamp"], h["_source"]["severity"], h["_source"]["rule"], h["_source"]["matched"]) for h in d["hits"]["hits"])'

echo ""
echo "============================================="
[ "$FAILED" -eq 0 ] && echo "Test Complete: all checks passed" || echo "Test Complete: $FAILED check(s) FAILED"
echo "============================================="
exit "$FAILED"
