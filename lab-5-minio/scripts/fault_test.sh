#!/usr/bin/env bash
# Отказы под нагрузкой: замена дисков пустыми (EC:2), остановка MinIO. Затем проверка целостности.
set -uo pipefail
export LC_ALL=en_US.UTF-8
cd "$(dirname "$0")/.."
set -a; source .env; set +a
API=http://127.0.0.1:8101
ts() { date +%H:%M:%S; }
mcx() { docker compose exec -T minio mc "$@" 2>&1; }
mcx alias set root http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null

drives() { # состояние дисков по данным MinIO
  mcx admin info root --json | python3 -c '
import json, sys
d = json.load(sys.stdin)["info"]["servers"][0]["drives"]
print(" ".join(x["path"].lstrip("/") + "=" + x["state"] + ("(heal)" if x.get("healing") else "") for x in d))'
}
probe() { # загрузка и скачивание одного файла через API
  head -c 200000 /dev/urandom > /tmp/probe.bin
  local r code id dl
  r=$(curl -s -m 20 -w ' %{http_code}' -F file=@/tmp/probe.bin -F title=probe -F doc_type=memo -F department=it -F author=fault $API/documents)
  code=${r##* }
  id=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["id"])' "${r% *}" 2>/dev/null)
  if [[ -n $id ]]; then
    dl=$(curl -s -m 20 -L --connect-to minio:9000:127.0.0.1:9100 -o /dev/null -w '%{http_code}' $API/documents/$id/download)
  else
    old=$(docker compose exec -T postgres psql -U docflow_owner -d docflow -tAc "SELECT id FROM documents WHERE status = 'draft' ORDER BY random() LIMIT 1")
    dl=$(curl -s -m 20 -L --connect-to minio:9000:127.0.0.1:9100 -o /dev/null -w '%{http_code}' $API/documents/$old/download)
  fi
  echo "загрузка HTTP $code, скачивание HTTP $dl"
}
wipe() { # диск заменён новым пустым
  for d in "$@"; do docker compose exec -T minio bash -c "rm -rf /$d/* /$d/.minio.sys"; done
}
wait_healed() {
  local start=$SECONDS
  while ((SECONDS - start < 900)); do
    local s; s=$(drives)
    [[ $s != *heal* && $s != *offline* && $s != *unformatted* ]] && { echo "  $(ts) диски восстановлены за $((SECONDS - start)) с: $s"; return; }
    sleep 5
  done
  echo "  $(ts) восстановление не завершилось за 15 минут: $(drives)"
}
k6_errors() {
  curl -s --data-urlencode "query=sum(increase(k6_http_reqs_total{testid=\"fault\",expected_response=\"false\"}[$1])) or vector(0)" \
    http://127.0.0.1:9091/api/v1/query | python3 -c 'import json,sys; print(round(float(json.load(sys.stdin)["data"]["result"][0]["value"][1])))'
}

echo "== Фоновая нагрузка: 40 итераций/с"
mkdir -p loadtest/results
./scripts/loadtest.sh fault link 40 14m 30s > /dev/null 2>&1 &
k6pid=$!
sleep 60
echo "  $(ts) диски: $(drives)"
echo "  $(ts) $(probe)"

echo "== 1. Замена одного диска пустым (/data4)"
wipe data4
echo "  $(ts) /data4 очищен"
sleep 15
echo "  $(ts) диски: $(drives)"
echo "  $(ts) $(probe)"
wait_healed
echo "  ошибок k6 за шаг: $(k6_errors 3m)"

echo "== 2. Одновременная замена двух дисков (/data3, /data4)"
wipe data3 data4
echo "  $(ts) /data3 и /data4 очищены"
sleep 10
echo "  $(ts) диски: $(drives)"
for i in 1 2 3; do echo "  $(ts) $(probe)"; sleep 10; done
wait_healed
echo "  $(ts) $(probe)"
echo "  ошибок k6 за шаг: $(k6_errors 5m)"

echo "== 3. Остановка MinIO на 30 с"
docker compose stop minio >/dev/null 2>&1; echo "  $(ts) MinIO остановлен"
sleep 5; echo "  $(ts) $(probe)"; echo "  $(ts) /health: $(curl -s $API/health)"
sleep 25
docker compose start minio >/dev/null 2>&1; echo "  $(ts) MinIO запущен"
start=$SECONDS
until [[ $(curl -s -o /dev/null -w '%{http_code}' $API/health) == 200 ]]; do sleep 1; done
echo "  $(ts) сервис снова здоров через $((SECONDS - start)) с после запуска"
mcx alias set root http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null
echo "  $(ts) $(probe)"
sleep 30
echo "  ошибок k6 за шаг: $(k6_errors 1m)"

echo "== Окончание нагрузки"
docker kill --signal=INT $(docker ps -q --filter name=minio-lab-k6-run) >/dev/null 2>&1
wait $k6pid 2>/dev/null
grep -E '^(mode|link|s3_get|upload_small|download_total)' loadtest/results/fault.txt | sed 's/^/  /'

echo "== Целостность после отказов"
sample=$(docker compose exec -T postgres psql -U docflow_owner -d docflow -tAc \
  "SELECT id FROM documents WHERE status <> 'deleted' ORDER BY random() LIMIT 200")
mismatch=0; errors=0; versions=0
for id in $sample; do
  r=$(curl -s -X POST "$API/documents/$id/verify")
  n=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(len(d["versions"]), int(not d["ok"]))' "$r" 2>/dev/null) || { errors=$((errors + 1)); continue; }
  versions=$((versions + ${n% *})); mismatch=$((mismatch + ${n#* }))
done
echo "  проверено 200 документов, $versions версий: расхождений $mismatch, ошибок чтения $errors"
echo "  диски: $(drives)"
