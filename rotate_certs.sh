#!/bin/bash
# Замена сертификатов TLS на РАБОТАЮЩЕЙ системе (подробности и обоснование: docs/tls.md).
#
#   ./rotate_certs.sh edge|app|all            плановая замена (например, за 30 дней до истечения)
#   ./rotate_certs.sh compromised edge|app    сертификат/ключ скомпрометирован: замена + отзыв старого
#   ./rotate_certs.sh crl                     перевыпустить CRL (раз в год, срок жизни CRL - 365 дней) и применить
#
# edge: WAF (публичный вход) и HAProxy перечитывают сертификат по HUP, без обрыва соединений.
# app:  реплики перезапускаются по одной; пока одна перезапускается, остальные обслуживают запросы.
#       При REPLICAS=1 будет короткий простой.
cd "$(dirname "$0")"
set -e

app_ready() {
  docker exec "$1" python -c "import ssl,urllib.request as u; c=ssl.create_default_context(cafile='/certs/ca.crt'); c.check_hostname=False; u.urlopen('https://127.0.0.1:8000/health', timeout=2, context=c)" >/dev/null 2>&1
}

apply_edge() {
  echo ">>> WAF и HAProxy: перечитываем сертификат входа и CRL (HUP)"
  docker kill -s HUP cinema_waf >/dev/null
  docker kill -s HUP cinema_haproxy >/dev/null
  sleep 2
  if command -v openssl >/dev/null; then
    served=$(echo | openssl s_client -connect 127.0.0.1:8443 -servername cinema.local 2>/dev/null | openssl x509 -noout -serial | cut -d= -f2)
    mine=$(openssl x509 -in certs/live/edge.crt -noout -serial | cut -d= -f2)
    [ "$served" == "$mine" ] && echo "    WAF отдаёт новый сертификат (№ $served)" || { echo "!!! WAF всё ещё отдаёт сертификат № $served, а выпущен № $mine"; exit 1; }
  fi
}

apply_app() {
  local apps; apps=$(docker ps --format '{{.Names}}' | grep -E '^cinema_booking_app_[0-9]+$' | sort -V)
  for a in $apps; do
    echo ">>> перезапуск $a"
    docker restart "$a" >/dev/null
    for _ in $(seq 1 60); do app_ready "$a" && break; sleep 2; done
    app_ready "$a" || { echo "!!! $a не поднялся; остановлено, остальные реплики не тронуты"; docker logs --tail 20 "$a"; exit 1; }
    sleep 6   # HAProxy вернёт реплику в ротацию после 2 успешных проверок (rise 2 x inter 2s)
  done
}

apply_crl() { echo ">>> WAF и HAProxy: применяем обновлённый CRL"; docker kill -s HUP cinema_waf >/dev/null; docker kill -s HUP cinema_haproxy >/dev/null; }

rotate() {   # rotate edge|app [revoke_old]
  local n=$1 old
  old=$(mktemp); cp "certs/live/$n.crt" "$old"
  ./certs/pki.sh issue "$n"
  [ "$n" == edge ] && apply_edge || apply_app
  # Отзываем старый сертификат только ПОСЛЕ того, как новый уже работает: иначе HAProxy, получив CRL,
  # признал бы все реплики со старым сертификатом недоступными раньше, чем они получат новый.
  if [ "${2:-}" == revoke_old ]; then ./certs/pki.sh revoke "$old"; apply_crl; fi
  rm -f "$old"
}

case "${1:-}" in
  edge)  rotate edge ;;
  app)   rotate app ;;
  all)   rotate edge; rotate app ;;
  compromised)
    case "${2:-}" in edge|app) rotate "$2" revoke_old ;; *) echo "compromised edge|app"; exit 1 ;; esac ;;
  crl)   ./certs/pki.sh crl; apply_crl ;;
  *) sed -n '2,12p' "$0"; exit 1 ;;
esac
echo ""
./certs/pki.sh status
