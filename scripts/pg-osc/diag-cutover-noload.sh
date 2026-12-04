#!/usr/bin/env bash
# §X-3 診断用 — 背景負荷を**まったく掛けずに** cutover(RENAME) のブロッキングだけを単独で測る。
# 「~1,032ms の固定コストは背景負荷と無関係」という仮説(§9 後続3)の検証を仕上げる:
# 負荷 0 でも ~1,032ms が出るなら、ロック競合ではなく別の固定コスト(接続確立、
# カタログキャッシュ無効化、チェックポイントなど)を疑うべきである。
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

PRIMARY_HOST=127.0.0.1; PRIMARY_PORT=5433
PSQL_P() { PGPASSWORD="$PGPASS" psql -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -d pgosctest -v ON_ERROR_STOP=1 -Atq "$@"; }

echo "── 元に戻す + シャドーカラム準備 (負荷なし) ──"
PSQL_P -c "ALTER TABLE orders ALTER COLUMN cust_id TYPE INT;" >/dev/null 2>&1
PSQL_P -c "ALTER TABLE orders DROP COLUMN IF EXISTS cust_id_new, DROP COLUMN IF EXISTS cust_id_old;" >/dev/null 2>&1
PSQL_P -c "DROP TRIGGER IF EXISTS cust_id_sync ON orders;" >/dev/null 2>&1
PSQL_P -c "DROP FUNCTION IF EXISTS cust_id_sync_fn();" >/dev/null 2>&1
PSQL_P -c "ALTER TABLE orders ADD COLUMN cust_id_new BIGINT;" >/dev/null
echo "── バックフィル(単発 UPDATE、負荷なしの状態なのでゆっくり) ──"
PSQL_P -c "UPDATE orders SET cust_id_new = cust_id;" >/dev/null
echo "完了。cutover 測定開始..."

T0=$(date +%s%3N)
PSQL_P -c "
  BEGIN;
  ALTER TABLE orders RENAME COLUMN cust_id TO cust_id_old;
  ALTER TABLE orders RENAME COLUMN cust_id_new TO cust_id;
  COMMIT;
"
T1=$(date +%s%3N)
echo
echo "cutover 所要(負荷 0): $(( T1 - T0 ))ms"

PSQL_P -c "ALTER TABLE orders DROP COLUMN IF EXISTS cust_id_old;" >/dev/null
