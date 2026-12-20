#!/bin/bash
set -e
mkdir -p certs
cd certs

# CA (корневой сертификат)
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout ca.key -out ca.crt \
  -days 365 -subj "/CN=Cinema Booking CA"

# Сертификат сервера (SAN обязателен!)
openssl req -newkey rsa:2048 -nodes \
  -keyout server.key -out server.csr \
  -subj "/CN=cinema.local"

openssl x509 -req -in server.csr \
  -CA ca.crt -CAkey ca.key -CAcreateserial \
  -out server.crt -days 365 \
  -extfile <(printf "subjectAltName=DNS:cinema.local,DNS:localhost,IP:127.0.0.1")

echo "!!! Сертификаты сгенерированы в certs/"
chmod +x certs/generate.sh
./certs/generate.sh