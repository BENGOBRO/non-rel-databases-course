#!/usr/bin/env bash
# Жизненный цикл документа через API: версии, ссылки, удаление и восстановление, подпись, WORM.
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a
API=http://127.0.0.1:8101
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# подписанные ссылки выдаются на адрес minio:9000 — с хоста он доступен как 127.0.0.1:9100
dl() { curl -s -L --connect-to minio:9000:127.0.0.1:9100 -o "$2" -w '%{http_code}' "$1"; }
sha() { shasum -a 256 "$1" | cut -c1-16; }
field() { python3 -c 'import json,sys; print(json.loads(sys.argv[1])[sys.argv[2]])' "$1" "$2"; }
mcr() { docker compose exec -T minio mc "$@" 2>&1; }
mcr alias set root http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null

head -c 250000 /dev/urandom > "$tmp/v1.pdf"; head -c 260000 /dev/urandom > "$tmp/v2.pdf"

echo "== 1. Загрузка договора и новой версии"
r=$(curl -s -F "file=@$tmp/v1.pdf;filename=Договор поставки.pdf;type=application/pdf" -F title='Договор поставки № 77' \
       -F doc_type=contract -F department=legal -F author='Иванова А. С.' $API/documents)
echo "$r"; id=$(field "$r" id); key=$(field "$r" key)
curl -s -F "file=@$tmp/v2.pdf;filename=Договор поставки.pdf;type=application/pdf" -F author='Петров Д. В.' $API/documents/$id/versions; echo
echo "  sha256: v1 $(sha "$tmp/v1.pdf")  v2 $(sha "$tmp/v2.pdf")"

echo "== 2. Скачивание по временной ссылке"
curl -s -o /dev/null -D - "$API/documents/$id/download" | python3 -c '
import sys
for line in sys.stdin:
    if line.lower().startswith(("http/", "location")):
        print("  " + line.strip()[:150] + ("..." if len(line) > 150 else ""))'
echo "  текущая версия: HTTP $(dl "$API/documents/$id/download" "$tmp/d2") sha256 $(sha "$tmp/d2")"
echo "  версия 1:       HTTP $(dl "$API/documents/$id/download?version=1" "$tmp/d1") sha256 $(sha "$tmp/d1")"
curl -s -L --connect-to minio:9000:127.0.0.1:9100 -o /dev/null -D - "$API/documents/$id/download" \
  | grep -iE '^(content-disposition|x-amz-server-side-encryption|x-amz-version-id):' | sed 's/^/  /'

echo "== 3. Удаление и восстановление"
echo "  DELETE: HTTP $(curl -s -o /dev/null -w '%{http_code}' -X DELETE $API/documents/$id)," \
     "карточка после удаления: HTTP $(curl -s -o /dev/null -w '%{http_code}' $API/documents/$id)"
echo "  версии объекта в MinIO:"; mcr ls --versions root/documents/$key | sed 's/^/    /'
curl -s -X POST -F actor='Иванова А. С.' $API/documents/$id/restore; echo
echo "  после восстановления: HTTP $(dl "$API/documents/$id/download" "$tmp/d3") sha256 $(sha "$tmp/d3")"

echo "== 4. Подпись: копия в архив с Object Lock"
curl -s -X POST -F actor='Смирнова Е. Н.' $API/documents/$id/sign; echo
echo "  новая версия: $(curl -s -F "file=@$tmp/v1.pdf" -F author=x $API/documents/$id/versions)"
echo "  удаление:     $(curl -s -X DELETE $API/documents/$id)"
ver=$(curl -s $API/documents/$id | python3 -c 'import json,sys; print(json.load(sys.stdin)["versions"][-1]["s3_version_id"])')
mcr retention info --version-id "$ver" root/archive/$key | sed 's/^/  /'
echo "  root удаляет версию в архиве:"; mcr rm --version-id "$ver" --bypass root/archive/$key | sed 's/^/    /' || true

echo "== 5. Крупный скан: составная загрузка"
head -c 45000000 /dev/urandom > "$tmp/scan.pdf"
r=$(curl -s -w ' %{time_total}' -F "file=@$tmp/scan.pdf;filename=scan.pdf;type=application/pdf" -F title='Скан накладных' \
       -F doc_type=scan -F department=accounting -F author='Попов К. Ю.' $API/documents)
echo "  ${r% *}"; echo "  время загрузки: ${r##* } с"; sid=$(field "${r% *}" id); skey=$(field "${r% *}" key)
mcr stat root/documents/$skey | grep -E 'Size|ETag|Encryption|X-Amz-Meta-Sha256' | sed 's/^/  /'
echo "  проверка: $(curl -s -X POST $API/documents/$sid/verify)"
echo "  скачивание: HTTP $(dl "$API/documents/$sid/download" "$tmp/s") sha256 $(sha "$tmp/s"), исходный $(sha "$tmp/scan.pdf")"

echo "== 6. Журнал действий по договору"
docker compose exec -T postgres psql -U docflow_owner -d docflow -c \
  "SELECT to_char(at, 'HH24:MI:SS') AS at, action, actor, details FROM audit_log WHERE document_id = '$id' ORDER BY id"
