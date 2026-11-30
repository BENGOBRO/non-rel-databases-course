#!/usr/bin/env bash
# Снимок дашборда Grafana: ./scripts/screenshots.sh <файл> [from] [to] [доп. параметры URL]
# Нужен renderer: docker compose --profile screenshots up -d renderer
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a
out=$1; from=${2:-now-30d}; to=${3:-now}; extra=${4:-}; height=${HEIGHT:-2900}
curl -sf -u "admin:$GRAFANA_ADMIN_PASSWORD" -o "$out" \
  "http://127.0.0.1:3001/render/d/shop-business/x?from=$from&to=$to&width=1600&height=$height&kiosk=true&tz=Europe/Moscow&timeout=90$extra"
