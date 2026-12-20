# Шаблон конфигурации HAProxy. run.sh подставляет в него алгоритм балансировки и список реплик
# (по двойным подчёркиваниям вокруг слов BALANCE и SERVERS) и сохраняет результат
# в haproxy/haproxy.generated.cfg: именно этот файл монтируется в контейнер.
#
# ДЗ 7: весь входящий трафик только по TLS.
#   клиент --TLS 1.2+--> [HAProxy: завершение TLS, сертификат edge] --TLS, проверка сертификата--> реплика
# Открытого порта 8000 у HAProxy нет вообще. Сертификаты и CRL лежат в /certs (папка certs/live).

global
    log stdout format raw local0
    maxconn 2000
    # Минимум TLS 1.2 и для клиентов, и для соединений до реплик; без session tickets
    ssl-default-bind-options ssl-min-ver TLSv1.2 no-tls-tickets
    ssl-default-server-options ssl-min-ver TLSv1.2

defaults
    mode http
    log global
    option httplog
    option dontlognull
    option redispatch              # если выбранная реплика недоступна, повторяем запрос на другой
    retries 2
    timeout connect 1s
    timeout client 15s
    timeout server 15s
    timeout http-request 10s       # агрессивный таймаут против slowloris: заголовки запроса должны прийти за 10 с
    timeout http-keep-alive 5s

# Единая точка входа (Public Zone): клиенты обращаются только сюда, только по HTTPS
frontend fe_booking
    bind *:8443 ssl crt /certs/edge.pem
    # Адрес клиента для ACL приложения. Заголовок ПЕРЕЗАПИСЫВАЕТСЯ: то, что прислал сам клиент, отбрасывается,
    # иначе можно было бы подделать X-Forwarded-For и обойти ACL.
    http-request set-header X-Forwarded-For %[src]
    http-request set-header X-Forwarded-Proto https
    default_backend be_booking

# Пул реплик booking-service (Internal Zone). Соединение до реплики тоже шифруется (re-encrypt):
# HAProxy проверяет, что реплика предъявила сертификат, подписанный нашим CA, с именем cinema-app,
# и что он не в списке отзыва (crl-file). Реплика с отозванным или чужим сертификатом получает статус DOWN.
backend be_booking
    balance __BALANCE__
    option httpchk
    http-check send meth GET uri /health
    http-check expect status 200
    # Активные health checks: проверка раз в 2 с, 3 неудачи подряд - узел выводится из ротации,
    # 2 успеха подряд - возвращается (пороги из лекции 6). maxconn ограничивает очередь к одной реплике.
    default-server check inter 2s fall 3 rise 2 maxconn 200 ssl verify required ca-file /certs/ca.crt crl-file /certs/ca.crl verifyhost cinema-app sni str(cinema-app)
__SERVERS__

# Страница статистики: состояние реплик, число запросов, ошибки. Публикуется только на 127.0.0.1, тоже по TLS
listen stats
    bind *:8404 ssl crt /certs/edge.pem
    stats enable
    stats uri /stats
    stats refresh 5s
