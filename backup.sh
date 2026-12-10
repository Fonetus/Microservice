#!/bin/bash
set -o pipefail

# Конфигурация
CONTAINER="cinema_postgres"
DB_USER="cinema_user"
DB_NAME="cinema_db"
BACKUP_DIR="/backups"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_FILE="${BACKUP_DIR}/backup_${TIMESTAMP}.sql.gz"

echo "=== Начало резервного копирования ==="
echo "Время: $(date)"
echo "Контейнер: ${CONTAINER}"
echo "База данных: ${DB_NAME}"

# Создание директории (если нет)
docker exec ${CONTAINER} mkdir -p ${BACKUP_DIR}

# Создание дампа с проверкой через pipefail
docker exec ${CONTAINER} sh -c "
  set -o pipefail
  pg_dump -U ${DB_USER} -d ${DB_NAME} --clean --if-exists | gzip > ${BACKUP_FILE}
"

EXIT_CODE=$?

if [ ${EXIT_CODE} -ne 0 ]; then
  echo " Ошибка pg_dump: код ${EXIT_CODE}"
  exit 1
fi

# Проверка размера файла
FILE_SIZE=$(docker exec ${CONTAINER} stat -c%s ${BACKUP_FILE} 2>/dev/null)

if [ -z "${FILE_SIZE}" ] || [ "${FILE_SIZE}" -eq 0 ]; then
  echo " Файл пустой или не создан"
  exit 1
fi

# Проверка целостности архива
docker exec ${CONTAINER} gzip -t ${BACKUP_FILE}
if [ $? -ne 0 ]; then
  echo " Архив повреждён"
  exit 1
fi

# Проверка содержимого (первые 3 строки)
HEADER=$(docker exec ${CONTAINER} zcat ${BACKUP_FILE} | head -3)
if ! echo "${HEADER}" | grep -q "PostgreSQL database dump"; then
  echo " Невалидный дамп"
  exit 1
fi

echo " Бэкап успешно создан"
echo "Файл: ${BACKUP_FILE}"
echo "Размер: ${FILE_SIZE} байт"
echo "=== Завершено ==="