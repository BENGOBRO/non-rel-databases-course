#!/usr/bin/env bash
# Настройка MinIO. Скрипт идемпотентный и выполняется при каждом docker compose up.
set -euo pipefail

mc alias set local http://minio:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null
mc ready local

# Рабочие документы: история версий, шифрование на диске, правила хранения старых версий
mc mb --ignore-existing local/documents
mc version enable local/documents
mc encrypt set sse-s3 local/documents
mc ilm import local/documents < /init/lifecycle-documents.json
# незавершённые составные загрузки MinIO удаляет сам (правило AbortIncompleteMultipartUpload не поддерживается)
mc admin config set local api stale_uploads_expiry=24h stale_uploads_cleanup_interval=6h >/dev/null

# Архив подписанных документов: WORM в режиме COMPLIANCE — удалить версию или сократить срок
# до его окончания не может никто, включая root
if ! mc stat local/archive >/dev/null 2>&1; then
  mc mb --with-lock local/archive
fi
mc retention set --default COMPLIANCE "${ARCHIVE_RETENTION_DAYS}d" local/archive
mc encrypt set sse-s3 local/archive

# Политики и пользователи с минимальными правами
mc admin policy create local docflow-app /init/policies/docflow-app.json
mc admin policy create local auditor /init/policies/auditor.json
mc admin user add local docflow-app "$S3_APP_SECRET"
mc admin user add local auditor "$S3_AUDITOR_SECRET"
mc admin policy attach local docflow-app --user docflow-app 2>/dev/null || true
mc admin policy attach local auditor --user auditor 2>/dev/null || true

# Токен для Prometheus (JWT, подписан ключом root)
mc admin prometheus generate local | while read -r k v; do
  if [[ $k == bearer_token: ]]; then echo "$v"; fi
done > /secrets/minio.token
chmod 644 /secrets/minio.token

mc admin info local
echo "minio-init: готово"
