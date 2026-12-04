#!/usr/bin/env bash
# §X-3 診断用 — orders テーブルの pg_locks/pg_stat_activity を 0.1 秒ごとに出し
# 続ける。**実際の ③ の実験と同時に、別ターミナルで**動かす — 独立した診断
# スクリプト(diag-cutover-locks.sh)は条件が違うため ~1,032ms 現象を再現
# できなかった(単発 UPDATE のバックフィル + 短い待機の後に cutover)。実際の条件(バッチバックフィル全体を
# 終えてすぐ続く cutover)で見る必要がある。
#
# 使い方 — ターミナル A で:
#   ./watch-locks.sh
# ターミナル B で同時に:
#   BATCHES=10000 ONLY=3 ./t-pg-ddl.sh
# ③ が「cutoverブロック(ms)」の行を出す頃のログを見る — granted=f(待機中)
# の行、そして wait_event/wait_event_type が何かが要点である。
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh
PRIMARY_HOST=127.0.0.1; PRIMARY_PORT=5433
PSQL_P() { PGPASSWORD="$PGPASS" psql -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -d pgosctest -v ON_ERROR_STOP=1 -At "$@"; }
LOGDIR="${LOGDIR:-/tmp/pg-osc-scratch/probe}"; mkdir -p "$LOGDIR"
LOCKLOG="$LOGDIR/watch-locks-$(date +%Y%m%d-%H%M%S).log"
echo "ログ: $LOCKLOG"
: > "$LOCKLOG"
while true; do
  echo "=== $(date +%H:%M:%S.%3N) ===" >> "$LOCKLOG"
  PSQL_P -c "
    SELECT pid, mode, granted, relation::regclass, state, wait_event_type, wait_event,
           left(query, 60) AS query
    FROM pg_locks l LEFT JOIN pg_stat_activity a USING (pid)
    WHERE relation = 'orders'::regclass
       OR (query ILIKE '%RENAME COLUMN%' AND state != 'idle');
  " >> "$LOCKLOG" 2>&1
  sleep 0.1
done
