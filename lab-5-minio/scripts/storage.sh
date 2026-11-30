#!/usr/bin/env bash
# Объём данных: логический (по метаданным), в бакетах и на дисках, раскладка объекта по дискам.
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a
mcr() { docker compose exec -T minio "$@" 2>&1; }
mcr mc alias set root http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null

echo "== Метаданные (PostgreSQL)"
docker compose exec -T postgres psql -U docflow_owner -d docflow -c "
SELECT v.bucket, d.status, count(DISTINCT d.id) AS documents, count(*) AS versions,
       pg_size_pretty(sum(v.size_bytes)) AS size, pg_size_pretty(avg(v.size_bytes)::bigint) AS avg,
       pg_size_pretty(percentile_cont(0.5) WITHIN GROUP (ORDER BY v.size_bytes)::bigint) AS median,
       pg_size_pretty(max(v.size_bytes)) AS max
  FROM documents d JOIN document_versions v ON v.document_id = d.id
 GROUP BY ROLLUP (v.bucket, d.status) ORDER BY 1, 2"

echo "== Бакеты (mc du)"
mcr mc du --versions root/documents; mcr mc du root/documents; mcr mc du --versions root/archive

echo "== Диски"
mcr du -sm /data1 /data2 /data3 /data4
logical=$(docker compose exec -T postgres psql -U docflow_owner -d docflow -tAc "SELECT sum(size_bytes) FROM document_versions")
disk=$(mcr du -sb /data1 /data2 /data3 /data4 | python3 -c 'import sys; print(sum(int(l.split()[0]) for l in sys.stdin))')
python3 -c "import sys; l, d = map(int, sys.argv[1:]); print(f'логический объём {l/2**20:.0f} МиБ, на дисках {d/2**20:.0f} МиБ, коэффициент {d/l:.2f}')" "$logical" "$disk"

echo "== Раскладка объектов по дискам"
for q in "size_bytes < 100000" "size_bytes > 20000000"; do
  read -r key size <<<"$(docker compose exec -T postgres psql -U docflow_owner -d docflow -tAc "
    SELECT d.s3_key || ' ' || v.size_bytes FROM documents d JOIN document_versions v ON v.document_id = d.id
     WHERE v.bucket = 'documents' AND d.current_version = 1 AND d.status = 'draft' AND $q LIMIT 1")"
  echo "-- $key ($size байт)"
  mcr bash -c "shopt -s globstar; for d in /data1 /data2 /data3 /data4; do
      for f in \$d/documents/$key/**; do [[ -f \$f ]] && stat -c '%n %s' \$f; done; done" \
    | python3 -c '
import sys
for line in sys.stdin:
    path, size = line.split()
    print(f"   {path:<70} {int(size):>11_} байт".replace("_", " "))'
done
