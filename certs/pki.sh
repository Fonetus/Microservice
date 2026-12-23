#!/bin/bash
# Учебная PKI проекта: свой CA, листовые сертификаты (edge - для WAF и HAProxy, app - для реплик,
# siem - для Elasticsearch в Log Zone: по TLS к нему ходят Kibana и Filebeat),
# отзыв сертификатов и список отзыва (CRL). Нужен только openssl.
#
#   ./certs/pki.sh init                 создать CA и выпустить оба сертификата (один раз)
#   ./certs/pki.sh issue edge|app|siem|all   выпустить сертификат заново (плановая замена, 90 дней)
#   ./certs/pki.sh revoke edge|app|siem|файл.crt [причина]   отозвать сертификат и обновить CRL
#   ./certs/pki.sh crl                  перевыпустить список отзыва (CRL живёт 365 дней)
#   ./certs/pki.sh status               сроки действия сертификатов и CRL
#
# Структура (всё сгенерированное в .gitignore, в репозиторий не попадает):
#   certs/ca/    ПРИВАТНОЕ: ключ CA, база выданных сертификатов, архив старых сертификатов.
#                В контейнеры НЕ монтируется. Для боевой системы хранить офлайн или в HSM/Vault.
#   certs/live/  ПУБЛИЧНОЕ + рабочие ключи листовых сертификатов; эта папка монтируется в контейнеры
#                только на чтение: ca.crt, ca.crl, edge.pem (сертификат+ключ для HAProxy),
#                app.crt и app.key (для реплик).
set -euo pipefail
cd "$(dirname "$0")/.."

CA=certs/ca; LIVE=certs/live
export OPENSSL_CONF=certs/openssl-ca.cnf
export SAN=DNS:localhost        # значение по умолчанию: openssl читает весь конфиг целиком; в issue() SAN задаётся явно
LEAF_DAYS=${LEAF_DAYS:-90}        # срок жизни листового сертификата: короткий срок - главная защита, если отзыв не дошёл
CA_DAYS=${CA_DAYS:-3650}
CRL_DAYS=${CRL_DAYS:-365}

command -v openssl >/dev/null || { echo "Нужен openssl"; exit 1; }

# Что попадает в сертификат (subjectAltName). Современные клиенты проверяют SAN, а не CN.
san_for() {
  case $1 in
    edge) echo "DNS:cinema.local,DNS:localhost,IP:127.0.0.1,IP:10.10.1.2,IP:10.10.1.3,IP:10.10.2.14" ;;
    app)  echo "DNS:cinema-app,DNS:localhost,IP:127.0.0.1" ;;
    siem) echo "DNS:cinema-siem,DNS:localhost,IP:127.0.0.1,IP:10.10.5.2" ;;
    *) echo "неизвестный сертификат: $1 (edge, app или siem)" >&2; exit 1 ;;
  esac
}
cn_for() { case $1 in edge) echo cinema.local ;; app) echo cinema-app ;; siem) echo cinema-siem ;; esac; }

init_ca() {
  if [ -f $CA/ca.key ]; then echo "CA уже существует ($CA/ca.crt)"; return; fi
  mkdir -p $CA/newcerts $CA/archive $LIVE
  chmod 700 $CA
  : > $CA/index.txt; echo 1000 > $CA/serial; echo 01 > $CA/crlnumber
  ( umask 077; openssl genrsa -out $CA/ca.key 4096 2>/dev/null )
  openssl req -x509 -new -key $CA/ca.key -sha256 -days "$CA_DAYS" -subj "/CN=Cinema Booking Demo CA" \
    -config certs/openssl-ca.cnf -extensions v3_ca -out $CA/ca.crt
  cp $CA/ca.crt $LIVE/ca.crt
  gen_crl
  echo "CA создан: $CA/ca.crt (срок $CA_DAYS дн.)"
}

gen_crl() {
  openssl ca -gencrl -crldays "$CRL_DAYS" -out $CA/ca.crl 2>/dev/null
  cp $CA/ca.crl $LIVE/ca.crl
}

issue() {
  local name=$1 cn san tmp
  cn=$(cn_for "$name"); san=$(san_for "$name")
  mkdir -p $LIVE; tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN
  ( umask 077; openssl genrsa -out "$tmp/key.pem" 2048 2>/dev/null )
  openssl req -new -key "$tmp/key.pem" -subj "/CN=$cn" -out "$tmp/req.csr"
  SAN="$san" openssl ca -batch -notext -days "$LEAF_DAYS" -extensions v3_leaf \
    -in "$tmp/req.csr" -out "$tmp/cert.pem" 2>/dev/null
  # Старый сертификат уходит в архив (он остаётся в базе CA, его можно отозвать по серийному номеру)
  if [ -f $LIVE/$name.crt ]; then
    cp $LIVE/$name.crt "$CA/archive/$name-$(openssl x509 -in $LIVE/$name.crt -noout -serial | cut -d= -f2).crt"
  fi
  # Файлы заменяются целиком (новые inode): контейнеры видят их, так как монтируется папка
  cp "$tmp/cert.pem" $LIVE/$name.crt.new; mv -f $LIVE/$name.crt.new $LIVE/$name.crt
  cp "$tmp/key.pem" $LIVE/$name.key.new;  mv -f $LIVE/$name.key.new $LIVE/$name.key
  # Ключи читают контейнеры под другими uid (appuser, haproxy), поэтому 644. Папка монтируется :ro.
  # В боевой системе: секрет (Docker/K8s secret, Vault) и права 0400 владельцу процесса.
  chmod 644 $LIVE/$name.crt $LIVE/$name.key
  if [ "$name" = edge ]; then
    cat $LIVE/edge.crt $LIVE/edge.key > $LIVE/edge.pem.new; chmod 644 $LIVE/edge.pem.new; mv -f $LIVE/edge.pem.new $LIVE/edge.pem
  fi
  openssl verify -CAfile $LIVE/ca.crt "$LIVE/$name.crt" >/dev/null
  echo "выпущен $name: серийный № $(openssl x509 -in $LIVE/$name.crt -noout -serial | cut -d= -f2), до $(openssl x509 -in $LIVE/$name.crt -noout -enddate | cut -d= -f2)"
}

revoke() {
  # what: edge | app (действующий сертификат из certs/live) или путь к .crt-файлу (например, старый сертификат после замены)
  local what=$1 reason=${2:-keyCompromise} file serial
  if [ -f "$what" ]; then file=$what; else file=$LIVE/$what.crt; fi
  [ -f "$file" ] || { echo "нет файла $file"; exit 1; }
  serial=$(openssl x509 -in "$file" -noout -serial | cut -d= -f2)
  openssl ca -revoke "$file" -crl_reason "$reason" 2>&1 | tail -1
  gen_crl
  echo "отозван сертификат серийный № $serial (причина: $reason), CRL обновлён."
}

status() {
  echo "CA:   $(openssl x509 -in $LIVE/ca.crt -noout -subject -enddate | tr '\n' ' ')"
  local now; now=$(date +%s)
  for n in edge app siem; do
    [ -f $LIVE/$n.crt ] || { echo "$n: нет сертификата"; continue; }
    local end left
    end=$(openssl x509 -in $LIVE/$n.crt -noout -enddate | cut -d= -f2)
    left=$(( ($(date -d "$end" +%s) - now) / 86400 ))
    printf '%-5s серийный № %s, истекает %s (осталось %s дн.)%s\n' "$n" \
      "$(openssl x509 -in $LIVE/$n.crt -noout -serial | cut -d= -f2)" "$end" "$left" \
      "$([ "$left" -lt 30 ] && echo '  <-- ПОРА МЕНЯТЬ')"
  done
  local crl_end; crl_end=$(openssl crl -in $LIVE/ca.crl -noout -nextupdate | cut -d= -f2)
  echo "CRL:  следующее обновление $crl_end (осталось $(( ($(date -d "$crl_end" +%s) - now) / 86400 )) дн.)"
  echo "Отозванные сертификаты: $(grep -c '^R' $CA/index.txt || true)"
}

case "${1:-}" in
  init)   init_ca; issue edge; issue app; issue siem ;;
  issue)  [ -f $CA/ca.key ] || { echo "Сначала: ./certs/pki.sh init"; exit 1; }
          case "${2:-}" in all) issue edge; issue app; issue siem ;; edge|app|siem) issue "$2" ;; *) echo "issue edge|app|siem|all"; exit 1 ;; esac ;;
  revoke) [ -n "${2:-}" ] || { echo "revoke edge|app|siem [причина]"; exit 1; }; revoke "$2" "${3:-keyCompromise}" ;;
  crl)    gen_crl; echo "CRL обновлён" ;;
  status) status ;;
  *) sed -n '2,14p' "$0"; exit 1 ;;
esac
