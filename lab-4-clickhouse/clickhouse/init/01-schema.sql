-- Факты: одна строка на действие покупателя, в заказе — одна строка на позицию.
CREATE TABLE shop.events
(
    event_time     DateTime64(3, 'Europe/Moscow') CODEC(Delta(8), ZSTD(1)),
    event_type     Enum8('view_product' = 1, 'add_to_cart' = 2, 'begin_checkout' = 3, 'purchase' = 4, 'refund' = 5),
    session_id     UInt64 CODEC(Delta(8), ZSTD(1)),
    user_id        UInt32 CODEC(ZSTD(1)),
    order_id       UInt64 CODEC(Delta(8), ZSTD(1)),
    product_id     UInt32 CODEC(ZSTD(1)),
    category       LowCardinality(String),
    channel        LowCardinality(String),
    device         LowCardinality(String),
    region         LowCardinality(String),
    payment_method LowCardinality(String),
    quantity       UInt16 CODEC(ZSTD(1)),
    price          Decimal(10, 2) CODEC(ZSTD(1)),
    discount       Decimal(10, 2) CODEC(ZSTD(1)),
    amount         Decimal(12, 2) CODEC(ZSTD(1)),
    cost           Decimal(12, 2) CODEC(ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(event_time)
ORDER BY (event_type, toDate(event_time), category, product_id, event_time)
TTL toDate(event_time) + INTERVAL 25 MONTH DELETE
SETTINGS non_replicated_deduplication_window = 1000, ttl_only_drop_parts = 1;
