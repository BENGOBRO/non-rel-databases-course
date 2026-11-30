#!/usr/bin/env bash
# Проверка стенда: контейнеры, настройки бакетов, матрица доступа, WORM, ссылки, целостность, мониторинг.
set -uo pipefail
export LC_ALL=en_US.UTF-8
cd "$(dirname "$0")/.."
set -a; source .env; set +a

fail=0
pad() { local n=$((52 - ${#1})); ((n < 1)) && n=1; printf '  %s%*s%s' "$1" "$n" '' "$2"; }
ok()  { pad "$1" "$2"; echo; }
bad() { pad "$1" "$2"; echo '  <-- FAIL'; fail=1; }
expect() { # expect <описание> <ожидаемое> <фактическое>
  if [[ $3 == "$2" ]]; then ok "$1" "$3"; else bad "$1" "$3 (ожидалось $2)"; fi
}

mcx() { docker compose exec -T minio mc "$@" 2>&1; }
psql_q() { docker compose exec -T postgres psql -U docflow_owner -d docflow -tAc "$1"; }
mcx alias set root  http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null
mcx alias set app   http://127.0.0.1:9000 docflow-app "$S3_APP_SECRET" >/dev/null
mcx alias set aud   http://127.0.0.1:9000 auditor "$S3_AUDITOR_SECRET" >/dev/null
mcx alias set wrong http://127.0.0.1:9000 docflow-app wrong-secret >/dev/null

echo "== Контейнеры"
docker compose ps --format '{{.Service}}|{{.Status}}' | sort -u -t'|' -k1,1 | while IFS='|' read -r svc status; do
  ok "$svc" "$status"
done

echo "== MinIO"
ok "версия, диски, EC" "$(mcx admin info root --json | python3 -c '
import json, sys
d = json.load(sys.stdin)["info"]
s = d["servers"][0]
on = sum(x["state"] == "ok" for x in s["drives"])
print(s["version"], f"{on}/{len(s["drives"])} дисков online, чётность EC:{d["backend"]["standardSCParity"]}")')"
algo() { mcx encrypt info "root/$1" --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["encryption"]["algorithm"])'; }
expect "documents: версионирование" "Enabled" "$(mcx version info root/documents --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["versioning"]["status"])')"
expect "documents: шифрование SSE-S3" "AES256" "$(algo documents)"
ok "documents: правила жизненного цикла" "$(mcx ilm rule ls root/documents --json | python3 -c '
import json, sys
print(" ".join(r["ID"] for r in json.load(sys.stdin)["config"]["Rules"]))')"
expect "archive: Object Lock по умолчанию" "COMPLIANCE 1825DAYS" "$(mcx retention info --default root/archive --json | python3 -c '
import json,sys; d=json.load(sys.stdin); print(d["mode"], d["validity"])')"
expect "archive: шифрование SSE-S3" "AES256" "$(algo archive)"
ok "пользователи и политики" "$(mcx admin user ls root --json | python3 -c '
import json, sys
print(" ".join(f"{d["accessKey"]}:{d["policyName"]}" for d in map(json.loads, sys.stdin)))')"

echo "== Согласованность метаданных и хранилища"
listing() { mcx ls --recursive --versions "root/$1" | python3 -c '
import sys
put = dele = 0
for line in sys.stdin:
    if " check/" in line:
        continue
    put += " PUT " in line
    dele += " DEL " in line
print(put, dele)'; }
read -r put dele <<<"$(listing documents)"
expect "версии в documents: БД / MinIO" "$(psql_q "SELECT count(*) FROM document_versions WHERE bucket = 'documents'")" "$put"
expect "маркеры удаления: БД (удалено + восстановлено) / MinIO" \
  "$(psql_q "SELECT (SELECT count(*) FROM documents WHERE status = 'deleted') + (SELECT count(*) FROM audit_log WHERE action = 'restore')")" "$dele"
read -r put dele <<<"$(listing archive)"
expect "версии в archive: БД / MinIO" "$(psql_q "SELECT count(*) FROM document_versions WHERE bucket = 'archive'")" "$put"
sample=$(psql_q "SELECT id FROM documents WHERE status <> 'deleted' ORDER BY random() LIMIT 50")
mismatch=0; versions=0
for id in $sample; do
  r=$(curl -s -X POST "http://127.0.0.1:8101/documents/$id/verify")
  n=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(len(d["versions"]), int(not d["ok"]))' "$r" 2>/dev/null || echo "0 1")
  versions=$((versions + ${n% *})); mismatch=$((mismatch + ${n#* }))
done
expect "SHA-256 у 50 случайных документов ($versions версий)" "0 расхождений" "$mismatch расхождений"

draft=$(psql_q "SELECT s3_key FROM documents WHERE status = 'draft' ORDER BY created_at LIMIT 1")
read -r skey sver <<<"$(psql_q "SELECT d.s3_key || ' ' || v.s3_version_id FROM documents d JOIN document_versions v
                 ON v.document_id = d.id AND v.version = d.current_version WHERE d.status = 'signed' LIMIT 1")"

echo "== Матрица доступа S3 (+ разрешено, - отклонено)"
check_s3() { # check_s3 <описание> <ожидание> <mc args...>
  local desc=$1 want=$2; shift 2
  local out got; out=$(mcx "$@"); got=$([[ $? -eq 0 ]] && echo + || echo -)
  out=${out//$'\n'/ }; out=${out#mc: <ERROR> }
  # для отказа важна причина в конце сообщения
  [[ $got == - && ${#out} -gt 50 ]] && out="…${out: -49}"
  if [[ $got == "$want" ]]; then ok "$desc" "$got ${out:0:50}"; else bad "$desc" "$got ${out:0:50}"; fi
}
echo check > /tmp/check.txt; docker compose cp /tmp/check.txt minio:/tmp/check.txt >/dev/null 2>&1
check_s3 "[docflow-app] запись в documents"                + cp /tmp/check.txt app/documents/check/probe.txt
check_s3 "[docflow-app] чтение из documents"               + cat app/documents/check/probe.txt
pver=$(mcx stat --json root/documents/check/probe.txt | python3 -c 'import json,sys; print(json.load(sys.stdin)["versionID"])')
check_s3 "[docflow-app] удаление в documents (маркер)"     + rm app/documents/check/probe.txt
check_s3 "[docflow-app] удаление версии безвозвратно"      - rm --version-id "$pver" app/documents/check/probe.txt
check_s3 "[docflow-app] удаление всей истории префикса"    - rm --recursive --versions --force app/documents/check/
check_s3 "[docflow-app] чтение из archive"                 + stat app/archive/$skey
check_s3 "[docflow-app] удаление в archive"                - rm app/archive/$skey
check_s3 "[docflow-app] снятие удержания в archive"        - retention clear --version-id $sver app/archive/$skey
check_s3 "[docflow-app] создание бакета"                   - mb app/temp
check_s3 "[docflow-app] список пользователей"              - admin user ls app
check_s3 "[auditor] чтение из documents"                   + stat aud/documents/$draft
check_s3 "[auditor] список версий archive"                 + ls --versions aud/archive/$skey
check_s3 "[auditor] запись в documents"                    - cp /tmp/check.txt aud/documents/check/probe2.txt
check_s3 "[auditor] удаление в documents"                  - rm aud/documents/$draft
check_s3 "[auditor] снятие удержания в archive"            - retention clear --version-id $sver aud/archive/$skey
check_s3 "[неверный ключ] чтение"                          - ls wrong/documents
check_s3 "[root] снятие удержания в archive"               - retention clear --version-id $sver root/archive/$skey
check_s3 "[root] удаление версии в archive с --bypass"     - rm --version-id $sver --bypass root/archive/$skey
ok "[root] срок хранения версии в archive" "$(mcx retention info --version-id $sver root/archive/$skey --json | python3 -c '
import json,sys; d=json.load(sys.stdin); print(d["mode"], "до", d["until"][:10])')"

echo "== Прямой доступ по HTTP"
expect "объект без подписи" 403 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:9100/documents/$draft")"
link=$(mcx share download --expire 2s --json root/documents/$draft | python3 -c 'import json,sys; print(json.load(sys.stdin)["share"])')
get() { curl -s -o /dev/null -w '%{http_code}' --connect-to 127.0.0.1:9000:127.0.0.1:9100 "$1"; }
expect "ссылка на 2 с, сразу" 200 "$(get "$link")"
expect "изменена подпись" 403 "$(get "${link%?}0")"
sleep 3
expect "та же ссылка через 3 с" 403 "$(get "$link")"

echo "== Права в PostgreSQL (docflow_app)"
pg() { docker compose exec -T -e PGPASSWORD="$PG_APP_PASSWORD" postgres \
         psql -h 127.0.0.1 -U docflow_app -d docflow -tAc "$1" 2>&1 | head -1; }
check_pg() {
  local out got; out=$(pg "$3"); got=+; [[ $out == *"permission denied"* || $out == *"must be owner"* ]] && got=-
  if [[ $got == "$2" ]]; then ok "$1" "$got ${out:0:40}"; else bad "$1" "$got ${out:0:40}"; fi
}
check_pg "SELECT count(*) FROM documents"          + "SELECT count(*) FROM documents"
check_pg "UPDATE audit_log"                        - "UPDATE audit_log SET actor = actor"
check_pg "DELETE FROM documents"                   - "DELETE FROM documents WHERE false"
check_pg "DROP TABLE document_versions"            - "DROP TABLE document_versions"

echo "== Мониторинг"
targets=$(curl -s http://127.0.0.1:9091/api/v1/targets | python3 -c '
import json, sys
t = json.load(sys.stdin)["data"]["activeTargets"]
print(" ".join("{}={}".format(x["labels"]["job"], x["health"]) for x in t))
print(sum(x["health"] != "up" for x in t))')
[[ $(tail -1 <<<"$targets") -eq 0 ]] && ok "цели Prometheus" "$(head -1 <<<"$targets")" || bad "цели Prometheus" "$(head -1 <<<"$targets")"
ok "правила алертов" "$(curl -s http://127.0.0.1:9091/api/v1/rules | python3 -c '
import json, sys
r = [x for g in json.load(sys.stdin)["data"]["groups"] for x in g["rules"]]
print(len(r), "правил, firing:", [x["name"] for x in r if x["state"] == "firing"] or "нет")')"
ok "Grafana" "$(curl -s http://127.0.0.1:3002/api/health | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["database"], d["version"])')"
ok "дашборд" "$(curl -s -u "admin:$GRAFANA_ADMIN_PASSWORD" http://127.0.0.1:3002/api/dashboards/uid/docflow-storage \
  | python3 -c 'import json,sys; d=json.load(sys.stdin)["dashboard"]; print(d["title"], "- панелей:", sum(p["type"]!="row" for p in d["panels"]))')"

# убрать служебные объекты проверки (может только root)
mcx rm --recursive --versions --force root/documents/check/ >/dev/null
[[ $fail -eq 0 ]] && echo "ИТОГ: все проверки пройдены" || echo "ИТОГ: есть ошибки"
exit $fail
