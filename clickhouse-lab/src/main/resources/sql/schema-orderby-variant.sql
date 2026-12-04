-- Primary Key(ORDER BY) の並び順比較実験用の変形テーブル
-- created_at 先頭: 時間範囲クエリに有利 / event_type+repo フィルタに不利
-- ロード:  INSERT INTO gharchive.github_events_by_time SELECT * FROM gharchive.github_events

DROP TABLE IF EXISTS gharchive.github_events_by_time;

CREATE TABLE gharchive.github_events_by_time
AS gharchive.github_events
ENGINE = MergeTree
PARTITION BY toYYYYMM(created_at)
ORDER BY (created_at, repo_name);
