-- Почасовая витрина воронки: состояния uniq объединяются за любой период без чтения сырых событий.
CREATE TABLE shop.funnel_hourly
(
    hour       DateTime('Europe/Moscow') CODEC(Delta(4), ZSTD(1)),
    event_type Enum8('view_product' = 1, 'add_to_cart' = 2, 'begin_checkout' = 3, 'purchase' = 4, 'refund' = 5),
    channel    LowCardinality(String),
    device     LowCardinality(String),
    region     LowCardinality(String),
    sessions   AggregateFunction(uniq, UInt64),
    events     SimpleAggregateFunction(sum, UInt64)
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(hour)
ORDER BY (event_type, hour, channel, device, region);

-- DEFINER: у пользователя-писателя нет прав на чтение столбцов и запись в витрину
CREATE MATERIALIZED VIEW shop.funnel_hourly_mv TO shop.funnel_hourly
DEFINER = CURRENT_USER SQL SECURITY DEFINER AS
SELECT
    toStartOfHour(event_time) AS hour,
    event_type,
    channel,
    device,
    region,
    uniqState(session_id) AS sessions,
    count() AS events
FROM shop.events
WHERE event_type != 'refund'
GROUP BY hour, event_type, channel, device, region;
