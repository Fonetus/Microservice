#!/bin/bash

if [ -z "$1" ]; then
  echo "Использование: ./restore.sh <backup_file>"
  echo "Пример: ./restore.sh /backups/backup_20261210_120000.sql.gz"
  exit 1
fi

BACKUP_FILE=$1
CONTAINER="cinema_postgres"
DB_USER="cinema_user"
DB_NAME="cinema_db"

echo "=== Восстановление из бэкапа ==="
echo "Файл: ${BACKUP_FILE}"

# Проверка существования файла
docker exec ${CONTAINER} test -f ${BACKUP_FILE}
if [ $? -ne 0 ]; then
  echo " Файл не найден: ${BACKUP_FILE}"
  exit 1
fi

# Проверка целостности
docker exec ${CONTAINER} gzip -t ${BACKUP_FILE}
if [ $? -ne 0 ]; then
  echo " Архив повреждён"
  exit 1
fi

echo "  Текущая база данных будет ЗАМЕНЕНА"
read -p "Продолжить? (y/N): " confirm
if [ "${confirm}" != "y" ] && [ "${confirm}" != "Y" ]; then
  echo "Отменено"
  exit 0
fi

# Восстановление
docker exec ${CONTAINER} sh -c "zcat ${BACKUP_FILE} | psql -U ${DB_USER} -d ${DB_NAME}"

if [ $? -eq 0 ]; then
  echo " Восстановление завершено"
else
  echo " Ошибка восстановления"
  exit 1
fi