-- Materialized View 実験: 日別/リポジトリ別のイベント集計を MV で事前集計
-- run コマンドの mv_daily_repo_stats と q02_daily_events 元クエリの時間を比較する。

DROP TABLE IF EXISTS gharchive.daily_repo_stats;
DROP VIEW IF EXISTS gharchive.daily_repo_stats_mv;

CREATE TABLE gharchive.daily_repo_stats (
    day          Date,
    repo_name    String,
    event_type   LowCardinality(String),
    cnt          UInt64
)
ENGINE = SummingMergeTree(cnt)
ORDER BY (day, repo_name, event_type);

CREATE MATERIALIZED VIEW gharchive.daily_repo_stats_mv
TO gharchive.daily_repo_stats
AS SELECT
    toDate(created_at) AS day,
    repo_name,
    event_type,
    count() AS cnt
FROM gharchive.github_events
GROUP BY day, repo_name, event_type;

-- 既存データのバックフィル
INSERT INTO gharchive.daily_repo_stats
SELECT toDate(created_at), repo_name, event_type, count()
FROM gharchive.github_events
GROUP BY 1, 2, 3;
