FROM python:3.10-slim

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py .

# Запуск без прав root
RUN useradd --system --no-create-home appuser
USER appuser

EXPOSE 8000

# Приложение отвечает ТОЛЬКО по TLS. Сертификат и ключ монтируются в /certs (см. certs/pki.sh и run.sh);
# если их нет, uvicorn не стартует: открытого HTTP-режима нет, тихого отката на него тоже.
# --no-proxy-headers: адрес клиента приложение определяет само (app.py: client_ip), доверяя только HAProxy.
# Docker помечает контейнер unhealthy, если /health не отвечает. Проверка идёт по TLS с проверкой
# цепочки по нашему CA; имя хоста не сверяется, так как запрос идёт на 127.0.0.1 внутри контейнера.
HEALTHCHECK --interval=30s --timeout=3s --start-period=20s --retries=3 \
  CMD python -c "import ssl,urllib.request as u; c=ssl.create_default_context(cafile='/certs/ca.crt'); c.check_hostname=False; u.urlopen('https://127.0.0.1:8000/health', timeout=2, context=c)"

CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8000", \
     "--ssl-keyfile", "/certs/app.key", "--ssl-certfile", "/certs/app.crt", \
     "--no-proxy-headers", "--no-server-header"]
