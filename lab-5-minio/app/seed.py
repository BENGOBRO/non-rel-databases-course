"""Наполнение СЭД синтетическими документами через API сервиса."""

import json
import math
import os
import random
import time
import urllib.error
import urllib.request
import uuid
from concurrent.futures import ThreadPoolExecutor

API = os.environ.get("API_URL", "http://app:8000")
DOCS = int(os.environ.get("SEED_DOCS", "4000"))
THREADS = int(os.environ.get("SEED_THREADS", "8"))
SEED = int(os.environ.get("SEED", "42"))

DEPARTMENTS = {"accounting": 30, "legal": 20, "sales": 20, "procurement": 15, "hr": 10, "it": 5}
TYPES = {"invoice": 30, "contract": 20, "act": 20, "order": 10, "memo": 10, "scan": 10}
TITLES = {
    "invoice": "Счёт на оплату № {n}", "contract": "Договор поставки № {n}", "act": "Акт выполненных работ № {n}",
    "order": "Приказ № {n}", "memo": "Служебная записка № {n}", "scan": "Скан первичных документов № {n}",
}
AUTHORS = ["Иванова А. С.", "Петров Д. В.", "Смирнова Е. Н.", "Кузнецов И. П.", "Соколова М. А.", "Попов К. Ю."]


def file_size(rnd: random.Random, doc_type: str) -> int:
    # логнормальное распределение: много небольших файлов и редкие крупные сканы
    if doc_type == "scan":
        return int(min(60e6, max(200e3, rnd.lognormvariate(math.log(2.5e6), 0.8))))
    return int(min(15e6, max(8e3, rnd.lognormvariate(math.log(120e3), 1.0))))


def content(rnd: random.Random, size: int) -> bytes:
    return b"%PDF-1.7\n" + rnd.randbytes(size - 9)


def request(method: str, path: str, fields: dict | None = None, file: tuple | None = None) -> dict:
    body, headers = b"", {}
    if fields is not None:
        boundary = uuid.uuid4().hex
        parts = []
        for k, v in fields.items():
            parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
        if file:
            name, data, ctype = file
            parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{name}"\r\n'
                         f'Content-Type: {ctype}\r\n\r\n'.encode() + data + b"\r\n")
        body = b"".join(parts) + f"--{boundary}--\r\n".encode()
        headers["Content-Type"] = f"multipart/form-data; boundary={boundary}"
    for attempt in range(5):
        try:
            req = urllib.request.Request(API + path, data=body or None, method=method, headers=headers)
            with urllib.request.urlopen(req, timeout=120) as r:
                raw = r.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            if e.code < 500 or attempt == 4:
                raise
        except OSError:
            if attempt == 4:
                raise
        time.sleep(1 + attempt)
    raise RuntimeError("unreachable")


def seed_one(n: int) -> tuple[int, int, str]:
    rnd = random.Random(SEED * 1_000_003 + n)
    dept = rnd.choices(list(DEPARTMENTS), weights=DEPARTMENTS.values())[0]
    doc_type = rnd.choices(list(TYPES), weights=TYPES.values())[0]
    author = rnd.choice(AUTHORS)
    ext, ctype = (".pdf", "application/pdf")
    size = file_size(rnd, doc_type)
    doc = request("POST", "/documents",
                  {"title": TITLES[doc_type].format(n=n), "doc_type": doc_type, "department": dept, "author": author},
                  (f"{doc_type}-{n}{ext}", content(rnd, size), ctype))
    files, total = 1, size

    # четверть документов дорабатывается: 1–3 новые версии
    if rnd.random() < 0.25:
        for _ in range(rnd.randint(1, 3)):
            size = max(8000, int(size * rnd.uniform(0.9, 1.2)))
            request("POST", f"/documents/{doc['id']}/versions", {"author": rnd.choice(AUTHORS)},
                    (f"{doc_type}-{n}{ext}", content(rnd, size), ctype))
            files, total = files + 1, total + size

    r = rnd.random()
    if doc_type in ("contract", "act", "invoice", "order") and r < 0.45:
        request("POST", f"/documents/{doc['id']}/sign", {"actor": author})
        state = "signed"
    elif r > 0.98:
        request("DELETE", f"/documents/{doc['id']}")
        state = "deleted"
    else:
        state = "draft"
    return files, total, state


def main() -> None:
    start = time.time()
    files = total = done = 0
    states: dict[str, int] = {}
    with ThreadPoolExecutor(THREADS) as pool:
        for f, t, state in pool.map(seed_one, range(1, DOCS + 1)):
            files, total, done = files + f, total + t, done + 1
            states[state] = states.get(state, 0) + 1
            if done % 500 == 0 or done == DOCS:
                elapsed = time.time() - start
                print(f"{done:5d} документов, {files} файлов, {total / 2**20:8.1f} МиБ, "
                      f"{elapsed:5.0f} с, {total / 2**20 / elapsed:5.1f} МиБ/с", flush=True)
    print("статусы:", json.dumps(states, ensure_ascii=False))


if __name__ == "__main__":
    main()
