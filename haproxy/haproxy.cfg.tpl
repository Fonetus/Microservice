# Шаблон конфигурации HAProxy. run.sh подставляет в него алгоритм балансировки и список реплик
# (по двойным подчёркиваниям вокруг слов BALANCE и SERVERS) и сохраняет результат
# в haproxy/haproxy.generated.cfg: именно этот файл монтируется в контейнер.

global
    log stdout format raw local0
    maxconn 2000

defaults
    mode http
    log global
    option httplog
    option dontlognull
    option forwardfor              # передаём реплике реальный IP клиента (X-Forwarded-For)
    option redispatch              # если выбранная реплика недоступна, повторяем запрос на другой
    retries 2
    timeout connect 1s
    timeout client 15s
    timeout server 15s
    timeout http-request 10s       # агрессивный таймаут против slowloris: заголовки запроса должны прийти за 10 с
    timeout http-keep-alive 5s

# Единая точка входа (Public Zone): клиенты обращаются только сюда
frontend fe_booking
    bind *:8000 ssl crt /usr/local/etc/haproxy/certs/server.pem \
        alpn h2,http/1.1
    http-request set-header X-Forwarded-Proto https
    default_backend be_booking

# Пул реплик booking-service (Internal Zone)
backend be_booking
    balance __BALANCE__
    option httpchk
    http-check send meth GET uri /health
    http-check expect status 200
    # Активные health checks: проверка раз в 2 с, 3 неудачи подряд - узел выводится из ротации,
    # 2 успеха подряд - возвращается (пороги из лекции 6). maxconn ограничивает очередь к одной реплике.
    default-server check inter 2s fall 3 rise 2 maxconn 200
__SERVERS__

# Страница статистики: состояние реплик, число запросов, ошибки. Публикуется только на 127.0.0.1
listen stats
    bind *:8404
    stats enable
    stats uri /stats
    stats refresh 5s
