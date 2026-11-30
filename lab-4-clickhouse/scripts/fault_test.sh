#!/usr/bin/env bash
# Отказы: остановка ClickHouse и перезапуск генератора во время записи потока.
set -euo pipefail
cd "$(dirname "$0")/.."
q() { ./scripts/ch.sh "$1" "${2:-TSV}"; }
pause() { local s=$SECONDS; while (( SECONDS - s < $1 )); do :; done; }
wait_ch() { until q "SELECT 1" >/dev/null 2>&1; do pause 1; done; }
dups="SELECT count() FROM (SELECT session_id, event_type, product_id, event_time FROM shop.events WHERE event_time >= now() - INTERVAL 1 HOUR GROUP BY session_id, event_type, product_id, event_time HAVING count() > 1)"

echo "== 1. Остановка ClickHouse на 40 с"
from=$(q "SELECT toString(now())")
docker compose stop clickhouse >/dev/null 2>&1
echo "  остановлен: $(date '+%H:%M:%S')"
pause 40
docker compose start clickhouse >/dev/null 2>&1
wait_ch
echo "  запущен:    $(date '+%H:%M:%S')"
pause 45
docker compose logs generator --since 3m 2>/dev/null | grep -c 'вставка не удалась' | sed 's/^/  неудачных попыток вставки: /'
echo "  дублей событий за час: $(q "$dups")"
echo "  событий по 20-секундным интервалам (время события):"
q "SELECT toStartOfInterval(toDateTime(event_time), INTERVAL 20 SECOND) AS t, count() AS events FROM shop.events WHERE event_time >= toDateTime('$from') - INTERVAL 40 SECOND AND event_time < now() - INTERVAL 10 SECOND AND event_type != 'refund' GROUP BY t ORDER BY t" PrettyCompactMonoBlock

echo "== 2. Перезапуск генератора"
from=$(q "SELECT toString(now())")
docker compose restart generator >/dev/null 2>&1
pause 75
docker compose logs generator --since 5m 2>/dev/null | grep 'старт с' | tail -1 | sed 's/^.*INFO /  /'
echo "  дублей событий за час: $(q "$dups")"
q "SELECT toStartOfInterval(toDateTime(event_time), INTERVAL 20 SECOND) AS t, count() AS events FROM shop.events WHERE event_time >= toDateTime('$from') - INTERVAL 40 SECOND AND event_time < now() - INTERVAL 10 SECOND AND event_type != 'refund' GROUP BY t ORDER BY t" PrettyCompactMonoBlock
