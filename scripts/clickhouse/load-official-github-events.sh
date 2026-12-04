#!/usr/bin/env bash
# ClickHouse 公式 github_events データセット(30億件+, 圧縮約 75GB / RAW 300GB+)のロード
# 表の基準でいう「公式 s3 バケットから直接 Import」方式。
#
# 注意: 全データにはディスク 200GB+ と数時間が必要。
# 小規模な実習は Java ローダー(gradle :clickhouse-lab:bootRun --args="load ...")を推奨。
set -euo pipefail

C=tuninglab-clickhouse

# 公式ドキュメント(https://ghe.clickhouse.tech/)のスキーマ+データロードをコンテナ内で実行
docker exec -it "$C" clickhouse-client --user tuner --password tuner --multiquery --query "
CREATE DATABASE IF NOT EXISTS github;

-- スキーマ/データ: ClickHouse が公開したスナップショットを使用
-- (最新の案内は https://ghe.clickhouse.tech/ 'How to build this yourself' を参照)
CREATE TABLE IF NOT EXISTS github.github_events ENGINE = MergeTree ORDER BY (event_type, repo_name, created_at)
AS SELECT * FROM s3('https://datasets-documentation.s3.eu-west-3.amazonaws.com/github/github_events.native.zst', 'Native')
LIMIT 0;

INSERT INTO github.github_events
SELECT * FROM s3('https://datasets-documentation.s3.eu-west-3.amazonaws.com/github/github_events.native.zst', 'Native');
"

echo "ロード完了。確認: SELECT count() FROM github.github_events"
