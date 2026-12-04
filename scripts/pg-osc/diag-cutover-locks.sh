#!/usr/bin/env bash
# §X-3 診断用 — cutover(RENAME) が実際に**何を待っているのか**を pg_locks/
# pg_stat_activity を 0.1 秒ごとに出して直接見る。
#
# なぜ必要か。負荷 0 のときは 31ms、接続が 1〜4 本のどれか 1 本でもあると ~1,032ms に
# 固定される二値的なパターンが実測で出た(§9 後続3/4) — 推測ではこれ以上
# 絞り込めない。cutover が走るその一瞬に、誰がどのロックを持っていて誰を待っているかを
# 直接見る必要がある。
#
# 使い方: トポロジーが既に起動していて、LOADERS がデフォルト値(4)程度の背景負荷を
# 掛けられる状態だと仮定する。
#   ./diag-cutover-locks.sh
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

PRIMARY_HOST=127.0.0.1; PRIMARY_PORT=5433
ROWS="${ROWS:-10000000}"
PSQL_P() { PGPASSWORD="$PGPASS" psql -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -d pgosctest -v ON_ERROR_STOP=1 -At "$@"; }
LOGDIR="${LOGDIR:-/tmp/pg-osc-scratch/probe}"; mkdir -p "$LOGDIR"
LOCKLOG="$LOGDIR/cutover-locks.log"

echo "── 元に戻す + シャドーカラム + バックフィル (まだ負荷なし) ──"
PSQL_P -c "ALTER TABLE orders ALTER COLUMN cust_id TYPE INT;" >/dev/null 2>&1
PSQL_P -c "ALTER TABLE orders DROP COLUMN IF EXISTS cust_id_new, DROP COLUMN IF EXISTS cust_id_old;" >/dev/null 2>&1
PSQL_P -c "DROP TRIGGER IF EXISTS cust_id_sync ON orders;" >/dev/null 2>&1
PSQL_P -c "DROP FUNCTION IF EXISTS cust_id_sync_fn();" >/dev/null 2>&1
PSQL_P -c "ALTER TABLE orders ADD COLUMN cust_id_new BIGINT;" >/dev/null
PSQL_P -c "UPDATE orders SET cust_id_new = cust_id;" >/dev/null
echo "完了。"

echo "── 背景負荷(接続 1 本、途切れなし) 開始 ──"
setsid bash -c '
  while true; do
    id=$(( (RANDOM * RANDOM) % '"$ROWS"' + 1 ))
    echo "UPDATE orders SET amount=amount+1 WHERE id=$id;"
  done | PGPASSWORD="'"$PGPASS"'" psql -h "'"$PRIMARY_HOST"'" -p "'"$PRIMARY_PORT"'" -U postgres -d pgosctest -v ON_ERROR_STOP=0 -At >/dev/null 2>&1
' &
LOAD_PID=$!
trap 'kill -- "-$LOAD_PID" 2>/dev/null' EXIT
sleep 2

echo "── 0.1 秒ごとの pg_locks/pg_stat_activity サンプリング開始 ──"
: > "$LOCKLOG"
( while true; do
    echo "=== $(date +%s%3N) ===" >> "$LOCKLOG"
    PSQL_P -c "
      SELECT now(), pid, mode, granted, relation::regclass, wait_event_type, wait_event
      FROM pg_locks l LEFT JOIN pg_stat_activity a USING (pid)
      WHERE relation = 'orders'::regclass;
    " >> "$LOCKLOG" 2>&1
    sleep 0.1
  done ) &
SAMPLER_PID=$!

sleep 0.5
echo "── cutover 開始 ──"
T0=$(date +%s%3N)
PSQL_P -c "
  BEGIN;
  ALTER TABLE orders RENAME COLUMN cust_id TO cust_id_old;
  ALTER TABLE orders RENAME COLUMN cust_id_new TO cust_id;
  COMMIT;
"
T1=$(date +%s%3N)
sleep 0.5

kill "$SAMPLER_PID" 2>/dev/null
kill -- "-$LOAD_PID" 2>/dev/null
trap - EXIT

echo
echo "cutover 所要(負荷 1 本): $(( T1 - T0 ))ms"
echo "ロックサンプルログ: $LOCKLOG"
PSQL_P -c "ALTER TABLE orders DROP COLUMN IF EXISTS cust_id_old;" >/dev/null 2>&1
