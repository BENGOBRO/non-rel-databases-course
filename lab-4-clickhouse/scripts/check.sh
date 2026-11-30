#!/usr/bin/env bash
# Проверка стенда: схема, права, целостность данных, загрузка и Grafana.
set -uo pipefail
export LC_ALL=en_US.UTF-8
cd "$(dirname "$0")/.."
set -a; source .env; set +a
URL=http://127.0.0.1:8123/
failed=0
q() { ./scripts/ch.sh "$1" TSV; }
line() { local n; n=$(printf %s "$1" | wc -m); printf '  %s%*s %s\n' "$1" $(( n < 52 ? 52 - n : 0 )) '' "$2"; }
expect() { # название, ожидаемое, фактическое
  if [[ "$3" == "$2" ]]; then line "$1" "ok ($3)"; else line "$1" "ОШИБКА: ожидалось $2, получено $3"; failed=1; fi
}
# пользователь, пароль, SQL, ожидание: + разрешено, - отклонено
access() {
  local code
  code=$(curl -s -o /tmp/ch_lab_answer.$$ -w '%{http_code}' -u "$1:$2" "$URL" --data-binary "$3")
  local got=-; [[ $code == 200 ]] && got=+
  local text; text=$(head -c 46 /tmp/ch_lab_answer.$$ | tr '\n' ' '); rm -f /tmp/ch_lab_answer.$$
  if [[ $got == "$4" ]]; then line "[$1] $3" "$got $text"; else line "[$1] $3" "ОШИБКА: $got $text"; failed=1; fi
}

echo "== Контейнеры"
docker compose ps --format '  {{.Service}}: {{.State}} {{.Status}}' | grep -v renderer
echo "== ClickHouse"
line "версия" "$(q 'SELECT version()')"
line "часовой пояс сервера" "$(q 'SELECT timezone()')"
line "движок shop.events" "$(q "SELECT engine FROM system.tables WHERE database = 'shop' AND name = 'events'")"
line "ключ партиционирования" "$(q "SELECT partition_key FROM system.tables WHERE database = 'shop' AND name = 'events'")"
line "ключ сортировки" "$(q "SELECT sorting_key FROM system.tables WHERE database = 'shop' AND name = 'events'")"
line "движок витрины" "$(q "SELECT engine FROM system.tables WHERE database = 'shop' AND name = 'funnel_hourly'")"

echo "== Матрица доступа (+ разрешено, - отклонено)"
access shop_writer "$CH_WRITER_PASSWORD" "SELECT max(event_time) FROM shop.events" +
access shop_writer "$CH_WRITER_PASSWORD" "SELECT sum(amount) FROM shop.events" -
access shop_writer "$CH_WRITER_PASSWORD" "DROP TABLE shop.events" -
access shop_writer "$CH_WRITER_PASSWORD" "INSERT INTO shop.funnel_hourly (hour) VALUES (now())" -
access shop_reader "$CH_READER_PASSWORD" "SELECT count() FROM shop.events" +
access shop_reader "$CH_READER_PASSWORD" "SELECT count() FROM shop.funnel_hourly" +
access shop_reader "$CH_READER_PASSWORD" "INSERT INTO shop.events (event_type) VALUES ('refund')" -
access shop_reader "$CH_READER_PASSWORD" "ALTER TABLE shop.events DELETE WHERE 1" -
access shop_reader "$CH_READER_PASSWORD" "SELECT count() FROM system.users" -
access default "" "SELECT 1" -
access shop_reader "wrong-password" "SELECT 1" -

echo "== Целостность данных (до начала текущего часа)"
BOUND="toStartOfHour(now()) - INTERVAL 1 HOUR"
raw=$(q "SELECT count() FROM shop.events WHERE event_type != 'refund' AND event_time < $BOUND")
rollup=$(q "SELECT sum(events) FROM shop.funnel_hourly WHERE event_type != 'refund' AND hour < $BOUND")
expect "витрина и сырые события: число событий" "$raw" "$rollup"
expect "события из будущего" 0 "$(q "SELECT count() FROM shop.events WHERE event_time > now64(3) + INTERVAL 5 SECOND")"
expect "дубли позиций заказа" 0 "$(q "SELECT count() FROM (SELECT order_id, product_id FROM shop.events WHERE event_type = 'purchase' GROUP BY order_id, product_id HAVING count() > 1)")"
expect "покупки без пользователя" 0 "$(q "SELECT count() FROM shop.events WHERE event_type = 'purchase' AND user_id = 0")"
expect "сумма позиции = цена × количество − скидка" 0 "$(q "SELECT count() FROM shop.events WHERE event_type = 'purchase' AND amount != price * quantity - discount")"
expect "возвраты без покупки" 0 "$(q "SELECT count() FROM shop.events WHERE event_type = 'refund' AND order_id NOT IN (SELECT order_id FROM shop.events WHERE event_type = 'purchase')")"

echo "== Дедупликация повторной вставки"
q "DROP TABLE IF EXISTS shop.dedup_check"
q "CREATE TABLE shop.dedup_check AS shop.events"
row="1763000000.000	refund	1	1	1	40	Смартфоны	Email	Десктоп	Южный	СБП	1	10.00	0.00	10.00	5.00"
for _ in 1 2 3; do
  printf '%s\n' "$row" | curl -sS -u "shop_admin:$CH_ADMIN_PASSWORD" "$URL?query=INSERT%20INTO%20shop.dedup_check%20FORMAT%20TSV&insert_deduplication_token=check-1" --data-binary @-
done
expect "3 вставки с одним токеном дают строк" 1 "$(q 'SELECT count() FROM shop.dedup_check')"
q "DROP TABLE shop.dedup_check"

echo "== Поток данных"
before=$(q "SELECT count() FROM shop.events")
start=$SECONDS; while (( SECONDS - start < 20 )); do :; done
after=$(q "SELECT count() FROM shop.events")
line "новых событий за 20 с" "$((after - before))"
[[ $after -gt $before ]] || { line "поток" "ОШИБКА: нет новых событий"; failed=1; }
line "задержка последнего события, с" "$(q "SELECT dateDiff('second', max(event_time), now64(3)) FROM shop.events")"
line "всего событий" "$after"
line "активных кусков в shop.events" "$(q "SELECT count() FROM system.parts WHERE database = 'shop' AND table = 'events' AND active")"

echo "== Grafana"
AUTH="admin:$GRAFANA_ADMIN_PASSWORD"
line "версия" "$(curl -s http://127.0.0.1:3001/api/health | python3 -c 'import sys,json; print(json.load(sys.stdin)["version"])')"
line "источник ClickHouse" "$(curl -s -u "$AUTH" http://127.0.0.1:3001/api/datasources/uid/clickhouse/health | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["status"], "-", d["message"])')"
line "дашборд" "$(curl -s -u "$AUTH" http://127.0.0.1:3001/api/dashboards/uid/shop-business | python3 -c 'import sys,json; d=json.load(sys.stdin)["dashboard"]; print(d["title"], "-", sum(p["type"]!="row" for p in d["panels"]), "панели")')"

(( failed == 0 )) && echo "ИТОГ: все проверки пройдены" || { echo "ИТОГ: есть ошибки"; exit 1; }
