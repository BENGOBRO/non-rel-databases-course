#!/usr/bin/env bash
# Выполнить SQL от имени администратора: ./scripts/ch.sh "SELECT 1" [формат]
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a
curl -sS -u "shop_admin:$CH_ADMIN_PASSWORD" "http://127.0.0.1:8123/?default_format=${2:-PrettyCompactMonoBlock}" --data-binary "$1"
