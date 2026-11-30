#!/bin/bash
set -e
clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --multiquery <<SQL
CREATE SETTINGS PROFILE dashboards SETTINGS
    readonly = 2,
    max_execution_time = 30,
    max_memory_usage = 1500000000,
    max_threads = 2;

CREATE USER shop_writer IDENTIFIED WITH sha256_password BY '$CH_WRITER_PASSWORD';
GRANT INSERT ON shop.events TO shop_writer;
GRANT SELECT(event_time) ON shop.events TO shop_writer;

CREATE USER shop_reader IDENTIFIED WITH sha256_password BY '$CH_READER_PASSWORD'
    SETTINGS PROFILE dashboards;
GRANT SELECT ON shop.* TO shop_reader;
SQL
