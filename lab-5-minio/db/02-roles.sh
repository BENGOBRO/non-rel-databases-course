#!/usr/bin/env bash
# Роль приложения: читать и менять метаданные, журнал — только дописывать.
set -euo pipefail
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -v app_password="$PG_APP_PASSWORD" <<'SQL'
CREATE ROLE docflow_app LOGIN PASSWORD :'app_password';
GRANT USAGE ON SCHEMA public TO docflow_app;
GRANT SELECT, INSERT, UPDATE ON documents, document_versions TO docflow_app;
GRANT SELECT, INSERT ON audit_log TO docflow_app;
SQL
