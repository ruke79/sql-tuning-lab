-- GitHub Archive イベントログ - ClickHouse MergeTree
-- 単一の大容量イベントテーブル (Columnar OLAP)
--
-- チューニングの核心:
--   ORDER BY (= Primary Key) 句がデータの並び/スキップインデックスを決める。
--   schema-orderby-variant.sql と比較し、同じクエリの read granule 数の違いを観察すること。

CREATE DATABASE IF NOT EXISTS gharchive;

DROP TABLE IF EXISTS gharchive.github_events;

CREATE TABLE gharchive.github_events (
    event_id     UInt64,
    event_type   LowCardinality(String),
    actor_login  String,
    repo_name    String,
    created_at   DateTime,
    action       LowCardinality(String),
    number       UInt32 DEFAULT 0,          -- issue/PR 番号
    title        String DEFAULT '',          -- issue/PR タイトル
    language     LowCardinality(String) DEFAULT '',
    ref          String DEFAULT '',
    ref_type     LowCardinality(String) DEFAULT '',
    push_size    UInt16 DEFAULT 0,
    comment_len  UInt32 DEFAULT 0
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(created_at)
ORDER BY (event_type, repo_name, created_at);
