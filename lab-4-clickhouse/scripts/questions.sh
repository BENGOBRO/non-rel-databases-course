#!/usr/bin/env bash
# Ответы на вопросы аналитики: каждый запрос из sql/questions.sql выполняется отдельно.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
import re, subprocess
text = open("sql/questions.sql", encoding="utf8").read()
for block in re.split(r"(?m)^(?=-- \d+\.)", text):
    if not block.strip():
        continue
    title, sql = block.split("\n", 1)
    print("==", title[3:])
    print(subprocess.run(["./scripts/ch.sh", sql.strip().rstrip(";")], capture_output=True, text=True, check=True).stdout)
PY
