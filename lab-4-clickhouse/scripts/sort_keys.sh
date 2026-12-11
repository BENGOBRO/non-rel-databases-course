#!/usr/bin/env bash
# Сравнение ключей сортировки на одном снимке данных и витрины с сырыми событиями.
set -euo pipefail
cd "$(dirname "$0")/.."
q() { ./scripts/ch.sh "$1" "${2:-TSV}"; }

KEYS=(
  "a_type_date_cat|event_type, toDate(event_time), category, product_id, event_time"
  "b_type_cat_date|event_type, category, toDate(event_time), product_id, event_time"
  "c_date_type_cat|toDate(event_time), event_type, category, product_id, event_time"
  "d_time_only|event_time"
)
q "DROP DATABASE IF EXISTS keys_test"
q "CREATE DATABASE keys_test"
for item in "${KEYS[@]}"; do
  name=${item%%|*}
  q "CREATE TABLE keys_test.$name AS shop.events ENGINE = MergeTree PARTITION BY toYYYYMM(event_time) ORDER BY (${item#*|})"
  q "INSERT INTO keys_test.$name SELECT * FROM shop.events WHERE event_time < '2026-11-18 00:00:00'"
  q "OPTIMIZE TABLE keys_test.$name FINAL"
done

RANGE="event_time >= '2026-10-19 00:00:00' AND event_time < '2026-11-18 00:00:00'"
QUERIES=(
  "1_revenue_by_day|SELECT toDate(event_time) d, sum(amount) FROM TBL WHERE event_type = 'purchase' AND $RANGE GROUP BY d FORMAT Null"
  "2_one_category|SELECT toDate(event_time) d, sum(amount) FROM TBL WHERE event_type = 'purchase' AND category = 'Смартфоны' AND $RANGE GROUP BY d FORMAT Null"
  "3_top_products|SELECT product_id, sum(amount) s FROM TBL WHERE event_type = 'purchase' AND $RANGE GROUP BY product_id ORDER BY s DESC LIMIT 10 FORMAT Null"
  "4_views_one_day|SELECT category, count() FROM TBL WHERE event_type = 'view_product' AND event_time >= '2026-11-17 00:00:00' AND event_time < '2026-11-18 00:00:00' GROUP BY category FORMAT Null"
)
for item in "${KEYS[@]}"; do
  name=${item%%|*}
  for entry in "${QUERIES[@]}"; do
    query=${entry%%|*}
    sql=${entry#*|}
    sql=${sql//TBL/keys_test.$name}
    sql=${sql% FORMAT Null}
    for _ in 1 2 3 4 5; do
      q "$sql FORMAT Null SETTINGS log_comment = 'keys|$name|$query'"
    done
  done
done

# Воронка за 30 дней: сырые события и почасовая витрина
for _ in 1 2 3 4 5; do
  q "SELECT event_type, uniq(session_id) FROM keys_test.a_type_date_cat WHERE event_type != 'refund' AND $RANGE GROUP BY event_type FORMAT Null SETTINGS log_comment = 'funnel|raw'"
  q "SELECT event_type, uniqMerge(sessions) FROM shop.funnel_hourly WHERE event_type != 'refund' AND hour >= '2026-10-19 00:00:00' AND hour < '2026-11-18 00:00:00' GROUP BY event_type FORMAT Null SETTINGS log_comment = 'funnel|rollup'"
done
q "SYSTEM FLUSH LOGS"

echo "== Размер таблиц"
q "SELECT table, sum(rows) AS rows, formatReadableSize(sum(data_compressed_bytes)) AS on_disk, formatReadableSize(sum(primary_key_bytes_in_memory)) AS pk_memory, round(sum(data_uncompressed_bytes) / sum(data_compressed_bytes), 2) AS ratio FROM system.parts WHERE database = 'keys_test' AND active GROUP BY table ORDER BY table" PrettyCompactMonoBlock
echo "== Чтение: строк и время (среднее из 5 запусков, мс)"
q "SELECT splitByChar('|', log_comment)[3] AS query, splitByChar('|', log_comment)[2] AS key, round(avg(read_rows)) AS read_rows, formatReadableSize(avg(read_bytes)) AS read_bytes, round(avg(query_duration_ms), 1) AS ms FROM system.query_log WHERE type = 'QueryFinish' AND log_comment LIKE 'keys|%' AND event_time > now() - INTERVAL 30 MINUTE GROUP BY query, key ORDER BY query, key" PrettyCompactMonoBlock
echo "== Воронка за 30 дней"
q "SELECT splitByChar('|', log_comment)[2] AS source, round(avg(read_rows)) AS read_rows, formatReadableSize(avg(read_bytes)) AS read_bytes, round(avg(query_duration_ms), 1) AS ms FROM system.query_log WHERE type = 'QueryFinish' AND log_comment LIKE 'funnel|%' AND event_time > now() - INTERVAL 30 MINUTE GROUP BY source ORDER BY source" PrettyCompactMonoBlock
q "DROP DATABASE keys_test"
