#!/usr/bin/env bash
# Снимок дашборда Grafana и нарезка по разделам: ./scripts/screenshots.sh <префикс> <from ISO> <to ISO> [разделы]
# Нужен renderer: docker compose --profile screenshots up -d renderer; для нарезки — Python с Pillow (PYTHON=...)
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a
prefix=$1
ms() { python3 -c "import datetime,sys; print(int(datetime.datetime.fromisoformat(sys.argv[1].replace('Z','+00:00')).timestamp()*1000))" "$1"; }
from=$(ms "$2"); to=$(ms "$3"); sections=${4:-summary,service,minio,storage,resources,k6}
full="img/.$prefix-full.png"
curl -sf -u "admin:$GRAFANA_ADMIN_PASSWORD" -o "$full" \
  "http://127.0.0.1:3002/render/d/docflow-storage/x?from=$from&to=$to&width=1600&height=${HEIGHT:-3400}&kiosk=true&tz=Europe/Moscow&timeout=120"

# границы разделов берутся из положения строк-заголовков в дашборде
"${PYTHON:-python3}" - "$full" "$prefix" "$sections" <<'PY'
import json, sys
from PIL import Image
full, prefix, wanted = sys.argv[1], sys.argv[2], sys.argv[3].split(",")
dash = json.load(open("monitoring/grafana/dashboards/docflow-storage.json"))
rows = [p["gridPos"]["y"] for p in dash["panels"] if p["type"] == "row"]
bottom = max(p["gridPos"]["y"] + p["gridPos"]["h"] for p in dash["panels"])
img = Image.open(full)
# единица сетки Grafana при ширине 1600 px — 38,2 px, сверху панель выбора времени
px = lambda y: int(65 + y * 38.2)
names = ["summary", "service", "minio", "storage", "resources", "k6"]
edges = rows + [bottom]
for name, top, end in zip(names, edges, edges[1:]):
    if name in wanted:
        img.crop((0, px(top), img.width, min(img.height, px(end)))).save(f"img/{prefix}-{name}.png", optimize=True)
PY
rm -f "$full"
ls img/ | grep "^$prefix"
