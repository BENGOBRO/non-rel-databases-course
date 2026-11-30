#!/usr/bin/env bash
# Возврат к исходному набору данных перед прогоном: пересоздать MinIO и PostgreSQL и заново наполнить.
# Prometheus и Grafana не трогаются, история метрик сохраняется.
set -euo pipefail
cd "$(dirname "$0")/.."
docker compose rm -sf app minio minio-init postgres >/dev/null 2>&1
docker volume rm -f minio-lab_disk1 minio-lab_disk2 minio-lab_disk3 minio-lab_disk4 minio-lab_pgdata >/dev/null
docker compose up -d --wait >/dev/null 2>&1
docker compose --profile tools run --rm seed | tail -2
