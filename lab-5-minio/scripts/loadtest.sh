#!/usr/bin/env bash
# Нагрузочный прогон: ./scripts/loadtest.sh <имя> <link|proxy> <целевой RPS> [удержание] [разгон]
# Пример: ./scripts/loadtest.sh link link 120 3m; READ_ONLY=1 — без загрузок, MAX_VUS — предел VU
set -euo pipefail
cd "$(dirname "$0")/.."
name=$1 mode=$2 rps=$3 hold=${4:-3m} ramp=${5:-2m}

# файлы для загрузки: случайные байты, как у PDF и сканов, которые почти не сжимаются
mkdir -p loadtest/data loadtest/results
for f in small-40k:40 small-120k:120 small-300k:300 small-800k:800 medium-3m:3072 large-24m:24576; do
  [[ -f loadtest/data/${f%%:*}.bin ]] || head -c $((${f##*:} * 1024)) /dev/urandom > "loadtest/data/${f%%:*}.bin"
done

date -u +%FT%TZ > "loadtest/results/$name.start"
docker compose --profile loadtest run --rm -e MODE="$mode" -e TARGET_RPS="$rps" -e HOLD="$hold" -e RAMP="$ramp" \
  -e SUMMARY="$name" -e MAX_VUS="${MAX_VUS:-400}" -e READ_ONLY="${READ_ONLY:-0}" k6 run -q -o experimental-prometheus-rw --tag testid="$name" /scripts/docs.js \
  2>&1 | grep -v 'level=warning' | tee "loadtest/results/$name.txt" || true
date -u +%FT%TZ > "loadtest/results/$name.end"
