# Отзыв и замена сертификатов

## Плановая ротация (раз в год)

1. Сгенерировать новый сертификат:
```bash
  ./certs/generate.sh
```
2. Заменить файлы в папке `certs/` (server.pem, server.crt, server.key).
3. Перезапустить HAProxy:
```bash
  docker restart cinema_haproxy
```
4. Проверить:
```bash
   openssl s_client -connect localhost:8000 -servername cinema.local </dev/null | openssl x509 -noout -dates
```