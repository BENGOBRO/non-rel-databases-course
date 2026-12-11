"""Генератор событий интернет-магазина: догоняет историю и продолжает писать поток в реальном времени."""
import gzip
import heapq
import http.client
import itertools
import logging
import math
import os
import random
import time
import urllib.parse
import uuid
from datetime import datetime, timedelta, timezone

CH_HOST = os.environ.get("CH_HOST", "clickhouse")
CH_PORT = int(os.environ.get("CH_PORT", "8123"))
CH_USER = os.environ.get("CH_USER", "shop_writer")
CH_PASSWORD = os.environ["CH_PASSWORD"]
HISTORY_DAYS = int(os.environ.get("HISTORY_DAYS", "120"))
SESSIONS_PER_DAY = int(os.environ.get("SESSIONS_PER_DAY", "25000"))
BATCH_ROWS = int(os.environ.get("BATCH_ROWS", "100000"))
FLUSH_SECONDS = float(os.environ.get("FLUSH_SECONDS", "5"))

MSK = timezone(timedelta(hours=3))
PRODUCTS = 50000
USERS = 300000
REFUND_WINDOW_DAYS = 15
COLUMNS = ("event_time", "event_type", "session_id", "user_id", "order_id", "product_id", "category",
           "channel", "device", "region", "payment_method", "quantity", "price", "discount", "amount", "cost")

# название, вес спроса, цена от и до (руб.), наценка, доля возвратов
CATEGORIES = [
    ("Смартфоны", 9, 9000, 50000, .12, .035), ("Ноутбуки", 5, 25000, 50000, .10, .04),
    ("Планшеты", 3, 9000, 45000, .12, .035), ("Телевизоры", 3, 15000, 50000, .13, .04),
    ("Наушники", 7, 800, 18000, .30, .06), ("Умные часы", 3, 2500, 30000, .24, .05),
    ("Фототехника", 1.5, 8000, 50000, .14, .04), ("Игровые консоли", 1.5, 18000, 50000, .09, .03),
    ("Мониторы", 2, 9000, 45000, .14, .04), ("Комплектующие ПК", 3, 1500, 50000, .13, .05),
    ("Периферия", 4, 500, 12000, .32, .05), ("Сетевое оборудование", 1.5, 900, 15000, .28, .04),
    ("Холодильники", 1.5, 22000, 50000, .16, .03), ("Стиральные машины", 1.5, 20000, 50000, .16, .03),
    ("Посудомоечные машины", .8, 22000, 50000, .17, .03), ("Пылесосы", 2.5, 3000, 35000, .22, .05),
    ("Кофемашины", 1.2, 6000, 50000, .21, .04), ("Мелкая кухонная техника", 3.5, 900, 12000, .29, .05),
    ("Климатическая техника", 1, 2500, 50000, .20, .03), ("Посуда", 2.5, 300, 7000, .42, .03),
    ("Текстиль для дома", 2, 400, 9000, .46, .07), ("Мебель", 1.8, 3500, 50000, .31, .06),
    ("Освещение", 1.2, 400, 12000, .40, .04), ("Инструменты", 2.2, 700, 30000, .27, .03),
    ("Садовая техника", 1, 1500, 45000, .25, .03), ("Автотовары", 2, 300, 20000, .30, .04),
    ("Шины и диски", .8, 4000, 40000, .18, .03), ("Спорттовары", 2.4, 500, 35000, .33, .05),
    ("Велосипеды", .7, 12000, 50000, .24, .04), ("Туризм", 1.2, 600, 25000, .36, .05),
    ("Мужская одежда", 3, 900, 15000, .52, .16), ("Женская одежда", 4.5, 800, 18000, .55, .19),
    ("Детская одежда", 2.2, 400, 7000, .50, .12), ("Обувь", 3.5, 1200, 16000, .48, .18),
    ("Косметика", 3.5, 250, 7000, .48, .02), ("Парфюмерия", 1.6, 1200, 18000, .44, .02),
    ("Игрушки", 2.2, 300, 12000, .40, .03), ("Книги", 1.6, 250, 3000, .33, .01),
    ("Зоотовары", 2, 200, 8000, .31, .01), ("Продукты питания", 3, 100, 2500, .22, .005),
]
CATEGORY_WEIGHTS = list(itertools.accumulate(c[1] for c in CATEGORIES))

# значение, доля трафика, множитель конверсии
CHANNELS = [("Органика", .34, 1.0), ("Контекстная реклама", .24, .85), ("Прямой заход", .18, 1.3),
            ("Соцсети", .11, .55), ("Email", .08, 1.6), ("Партнёры", .05, .9)]
DEVICES = [("Мобильный", .58, .72), ("Десктоп", .36, 1.42), ("Планшет", .06, .95)]
REGIONS = [("Центральный", .36), ("Приволжский", .17), ("Северо-Западный", .13), ("Сибирский", .10),
           ("Уральский", .09), ("Южный", .09), ("Дальневосточный", .03), ("Северо-Кавказский", .03)]
PAYMENTS = [("Карта", .52), ("СБП", .30), ("Рассрочка", .10), ("При получении", .08)]

HOUR_WEIGHTS = [.9, .5, .3, .2, .2, .4, .9, 1.8, 3.0, 4.2, 5.0, 5.5, 5.8, 5.6, 5.4, 5.3, 5.5, 6.0, 6.8, 7.5, 8.0, 7.2,
                5.0, 2.5]
HOUR_SHARE = [w / sum(HOUR_WEIGHTS) for w in HOUR_WEIGHTS]
WEEKDAY_FACTOR = [1.0, 1.02, 1.03, 1.05, .97, .92, 1.01]

# Распродажа 11.11 и сбой оплаты в мобильном приложении
SALE_DAYS = {(11, 9): 1.4, (11, 10): 1.5, (11, 11): 2.3}
INCIDENT_FROM = datetime(2026, 10, 21, 14, tzinfo=MSK).timestamp()
INCIDENT_TO = datetime(2026, 10, 21, 20, tzinfo=MSK).timestamp()
EPOCH = datetime(2026, 1, 1, tzinfo=MSK).timestamp()


def build_catalog():
    prices, costs = [0] * (PRODUCTS + 1), [0] * (PRODUCTS + 1)
    for pid in range(1, PRODUCTS + 1):
        name, _, low, high, margin, _ = CATEGORIES[pid % 40]
        position = (pid * 0.6180339887) % 1
        price = max(round(low * (high / low) ** position / 10) * 10 - 1, 99)
        spread = 0.8 + 0.4 * ((pid * 0.7548776662) % 1)
        prices[pid] = price * 100
        costs[pid] = int(price * 100 * (1 - margin * spread))
    return prices, costs


PRICES, COSTS = build_catalog()
SEQ = itertools.count()


def pick(rng, items):
    x = rng.random()
    for item in items:
        x -= item[1]
        if x <= 0:
            return item
    return items[-1]


def pick_product(rng, category_index):
    # популярность внутри категории неравномерная, как в нагрузочном тесте лабораторной № 3
    rank = int(1250 * rng.random() ** 4)
    return 40 * (rank + 1) if category_index == 0 else 40 * rank + category_index


def pick_user(rng):
    return int(USERS * rng.random() ** 2) + 1


def money(kopecks):
    return f"{kopecks // 100}.{kopecks % 100:02d}"


def row(ts, event_type, sid, user, order, product, channel, device, region, payment="", qty=0, discount=0, amount=0,
        cost=0):
    category = CATEGORIES[product % 40][0] if product else ""
    return (ts, next(SEQ), event_type, sid, user, order, product, category, channel, device, region, payment, qty,
            PRICES[product] if product else 0, discount, amount, cost)


def session(rng, start, sid, order_id, sale):
    channel, _, channel_conv = pick(rng, CHANNELS)
    device, _, device_conv = pick(rng, DEVICES)
    region = pick(rng, REGIONS)[0]
    conv = channel_conv * device_conv * (1.3 if sale else 1)
    user = pick_user(rng) if rng.random() < .6 else 0
    favourite = rng.choices(range(40), cum_weights=CATEGORY_WEIGHTS)[0]
    views = 1 + int(rng.expovariate(1 / 3.5))
    rows, cart, t = [], [], start
    for _ in range(views):
        category = favourite if rng.random() < .7 else rng.choices(range(40), cum_weights=CATEGORY_WEIGHTS)[0]
        product = pick_product(rng, category)
        rows.append(row(t, "view_product", sid, user, 0, product, channel, device, region))
        t += rng.expovariate(1 / 35)
        if rng.random() < .04 * conv and all(product != p for p, _ in cart):
            qty = rng.choices((1, 2, 3), (85, 12, 3))[0]
            cart.append((product, qty))
            rows.append(row(t, "add_to_cart", sid, user, 0, product, channel, device, region, qty=qty,
                            amount=PRICES[product] * qty))
            t += rng.expovariate(1 / 20)
    if not cart or rng.random() > min(.85, .5 * math.sqrt(conv)):
        return rows
    total = sum(PRICES[p] * q for p, q in cart)
    rows.append(row(t, "begin_checkout", sid, user, 0, 0, channel, device, region, amount=total))
    t += rng.expovariate(1 / 60)

    pay_rate = .62
    if device == "Мобильный" and INCIDENT_FROM <= t < INCIDENT_TO:
        pay_rate = .12
    if rng.random() > pay_rate:
        return rows

    user = user or pick_user(rng)
    payment = pick(rng, PAYMENTS)[0]
    for product, qty in cart:
        gross = PRICES[product] * qty
        percent = .20 if sale else (rng.choice((.05, .10, .15)) if rng.random() < .3 else 0)
        discount = int(gross * percent)
        amount, cost = gross - discount, COSTS[product] * qty
        rows.append(row(t, "purchase", sid, user, order_id, product, channel, device, region, payment, qty, discount,
                        amount, cost))
        if rng.random() < CATEGORIES[product % 40][5]:
            returned = t + rng.uniform(86400, 14 * 86400)
            rows.append(row(returned, "refund", sid, user, order_id, product, channel, device, region, payment, qty,
                            discount, amount, cost))
    return rows


def generate_hour(hour_ts, after, pending):
    hour_index = int(hour_ts // 3600)
    moment = datetime.fromtimestamp(hour_ts, MSK)
    day_index = int((hour_ts + 3 * 3600) // 86400)
    rng = random.Random(hour_index)
    sale = SALE_DAYS.get((moment.month, moment.day))
    noise = random.Random(day_index).uniform(.92, 1.08)
    trend = 1 + .002 * (hour_ts - EPOCH) / 86400
    expected = SESSIONS_PER_DAY * HOUR_SHARE[moment.hour] * WEEKDAY_FACTOR[moment.weekday()] * noise * trend * (sale or 1)
    count = int(expected + rng.random())
    for number in range(count):
        start = hour_ts + rng.random() * 3600
        unique = hour_index * 100000 + number
        for item in session(rng, start, unique, unique, sale):
            # время хранится с точностью до миллисекунды
            if item[0] >= after + .0005:
                heapq.heappush(pending, item)


def encode(rows):
    lines = []
    for r in rows:
        lines.append("\t".join((f"{r[0]:.3f}", r[2], str(r[3]), str(r[4]), str(r[5]), str(r[6]), r[7], r[8], r[9],
                                r[10], r[11], str(r[12]), money(r[13]), money(r[14]), money(r[15]), money(r[16]))))
    return gzip.compress(("\n".join(lines) + "\n").encode(), compresslevel=1)


def request(query, body=None, **params):
    params["query"] = query
    headers = {"X-ClickHouse-User": CH_USER, "X-ClickHouse-Key": CH_PASSWORD}
    if body is not None:
        headers["Content-Encoding"] = "gzip"
    conn = http.client.HTTPConnection(CH_HOST, CH_PORT, timeout=60)
    try:
        conn.request("POST", "/?" + urllib.parse.urlencode(params), body=body or b"", headers=headers)
        response = conn.getresponse()
        text = response.read().decode(errors="replace")
    finally:
        conn.close()
    if response.status != 200:
        raise RuntimeError(f"HTTP {response.status}: {text[:300]}")
    return text.strip()


def insert(rows):
    # При повторе отправляется тот же токен: ClickHouse отбросит блок, если первая попытка всё же записалась
    token = uuid.uuid4().hex
    body = encode(rows)
    query = f"INSERT INTO shop.events ({', '.join(COLUMNS)}) FORMAT TSV"
    delay = 1
    while True:
        try:
            request(query, body, insert_deduplication_token=token)
            return
        except (OSError, http.client.HTTPException, RuntimeError) as error:
            logging.warning("вставка не удалась, повтор через %s с: %s", delay, error)
            time.sleep(delay)
            delay = min(delay * 2, 30)


def last_event_time():
    delay = 1
    while True:
        try:
            return int(request("SELECT toUnixTimestamp64Milli(max(event_time)) FROM shop.events")) / 1000
        except (OSError, http.client.HTTPException, RuntimeError, ValueError) as error:
            logging.warning("ClickHouse недоступен: %s", error)
            time.sleep(delay)
            delay = min(delay * 2, 30)


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    after = last_event_time()
    if after:
        # События детерминированы: пересчитываем прошлые часы, чтобы продолжить незавершённые сессии и возвраты
        hour = int((after - REFUND_WINDOW_DAYS * 86400) // 3600) * 3600
    else:
        after = hour = int((time.time() - HISTORY_DAYS * 86400) // 3600) * 3600
    logging.info("старт с %s", datetime.fromtimestamp(after, MSK).isoformat())
    pending, buffer = [], []
    last_flush = last_report = time.time()
    written = 0
    while True:
        now = time.time()
        if hour <= now:
            generate_hour(hour, after, pending)
            hour += 3600
        horizon = min(now, hour)
        while pending and pending[0][0] <= horizon:
            buffer.append(heapq.heappop(pending))
        if len(buffer) >= BATCH_ROWS or (buffer and now - last_flush >= FLUSH_SECONDS):
            insert(buffer)
            written += len(buffer)
            buffer = []
            last_flush = now
        if now - last_report >= 30:
            logging.info("записано %d событий, догнали %s", written,
                         datetime.fromtimestamp(horizon, MSK).strftime("%Y-%m-%d %H:%M"))
            last_report = now
        if hour > now:
            time.sleep(1)


if __name__ == "__main__":
    main()
