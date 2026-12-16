FROM python:3.10-slim

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py .

# Запуск без прав root
RUN useradd --system --no-create-home appuser
USER appuser

EXPOSE 8000

# Docker помечает контейнер unhealthy, если /health не отвечает
# (статус виден в `docker ps`; сам по себе контейнер при этом не перезапускается)
HEALTHCHECK --interval=30s --timeout=3s --start-period=20s --retries=3 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2)"

CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8000"]
