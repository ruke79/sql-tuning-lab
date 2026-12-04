#!/usr/bin/env bash
# §X-5(本の範囲外) オンラインインデックス作成 — PostgreSQL 側。通常の `CREATE INDEX`(SHARE
# ロック、書き込みブロック) vs `CREATE INDEX CONCURRENTLY`(非ブロック、2-pass) vs
# CONCURRENTLY が途中で死ぬと残る INVALID インデックスの罠。
#
# ⚠️ ①(通常の CREATE INDEX)のブロッキングを最初に測ったとき、旧版ローダー(「生成器 | psql
# | while read」)では **2~115ms**(ほとんど詰まらない)と出た — 完全に誤りだった。
# 同期式(coproc)ローダーで測り直すと、実際には **1,104ms/1,141ms = 97%** が
# 詰まっていた(§X-2「cutover 再検証」の警告を参照)。このスクリプトは最初から
# その同期式ローダー(_loader-body.sh)を使う。
#
# 使い方:
#   ./setup.sh を先に実行してトポロジーを準備しておく。
#   ./t-pg-index.sh            # すべて
#   ONLY=1 ./t-pg-index.sh     # 通常の CREATE INDEX のみ
#   ONLY=2 ./t-pg-index.sh     # CONCURRENTLY のみ
#   ONLY=3 ./t-pg-index.sh     # INVALID の罠のデモのみ
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

ONLY="${ONLY:-123}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
LOADERS="${LOADERS:-4}"
PROBEDIR="${PROBEDIR:-/tmp/pg-index-scratch/probe}"; mkdir -p "$PROBEDIR"

PRIMARY_HOST=127.0.0.1; PRIMARY_PORT=5436

if ! command -v psql >/dev/null 2>&1; then
  echo "  [中断] ホストに psql クライアントが無い — 背景負荷の接続に必要である。"
  exit 1
fi
if ! PREFLIGHT=$(PGPASSWORD="$PGPASS" psql -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -d idxtest -tAc "SELECT 1" 2>&1); then
  echo "  [中断] primary(${PRIMARY_HOST}:${PRIMARY_PORT}) への接続失敗 — 実際のエラー:"
  echo "$PREFLIGHT" | sed 's/^/    /'
  exit 1
fi

ROWS=$(P "SELECT count(*) FROM orders;")
case "$ROWS" in ''|*[!0-9]*) echo "  [中断] orders を読めなかった。"; exit 1;; esac
echo "§X-5 オンラインインデックス作成(PostgreSQL) — 通常の CREATE INDEX vs CONCURRENTLY"
echo "  orders ${ROWS} 行 (amount カラムにはまだインデックスなし)"
echo

. ./_exp-trap.inc

start_load() {
  local logfile="$1"
  : > "$logfile"
  for i in $(seq 1 "$LOADERS"); do
    LOADER_ROWS="$ROWS" LOADER_HOST="$PRIMARY_HOST" LOADER_PORT="$PRIMARY_PORT" \
    LOADER_PW="$PGPASS" LOADER_IDX="$i" LOADER_LOG="$logfile" \
    setsid ./_loader-body.sh &
    EXP_PIDS="$EXP_PIDS $!"
  done
}
stop_load() { exp_kill_bg; }

verify_load_running() {
  local logfile="$1" before after tps i
  for i in 1 2 3; do
    before=$(wc -l < "$logfile" 2>/dev/null || echo 0)
    sleep 2
    after=$(wc -l < "$logfile" 2>/dev/null || echo 0)
    tps=$(( (after - before) / 2 ))
    if [ "$tps" -gt 0 ]; then
      echo "  背景負荷の確認: ${tps} writes/s (接続 ${LOADERS} 本)"
      return 0
    fi
    echo "  背景負荷の確認: 0 writes/s — 再確認 ${i}/3"
  done
  echo "  [中断] 背景負荷が回っていない — この状態で測ると「書き込みブロック」は無意味である。"
  return 1
}

max_gap_ms() {
  sort -n "$1" | awk '
    NR>1 { d=$1-prev; if (d>max) max=d }
    { prev=$1 }
    END { print max+0 }'
}

if want 1; then
echo "── ① CREATE INDEX (通常、SHARE ロック) ──"
P "DROP INDEX IF EXISTS idx_amount;" >/dev/null 2>&1
LOG="$PROBEDIR/plain.log"
start_load "$LOG"
verify_load_running "$LOG" || { stop_load; exit 1; }
T0=$(date +%s%3N)
P "CREATE INDEX idx_amount ON orders(amount);" >/dev/null
T1=$(date +%s%3N)
sleep 1
stop_load
DUR1=$(( T1 - T0 ))
GAP1=$(max_gap_ms "$LOG")
RATIO1=$(awk -v g="$GAP1" -v d="$DUR1" 'BEGIN{ if(d>0) printf "%.0f", g*100/d; else print "?" }')
printf "  CREATE INDEX 所要: %sms   書き込みログ最大空白: %sms (%s%%)\n" "$DUR1" "$GAP1" "$RATIO1"
echo "  → SHARE ロックは書き込み(UPDATE/INSERT/DELETE)を ALTER が終わるまですべて止める"
echo "    (読み取りはできる — MySQL の COPY と違い、この点は PG の方が良い)。MySQL の ALGORITHM=COPY"
echo "    と性質が同じ — インデックス追加も「そのまま流す」と全体時間がブロック区間になる。"
P "DROP INDEX IF EXISTS idx_amount;" >/dev/null 2>&1
echo
fi

if want 2; then
echo "── ② CREATE INDEX CONCURRENTLY — 2-pass、非ブロック ──"
LOG="$PROBEDIR/concurrent.log"
start_load "$LOG"
verify_load_running "$LOG" || { stop_load; exit 1; }
T0=$(date +%s%3N)
P "CREATE INDEX CONCURRENTLY idx_amount ON orders(amount);" >/dev/null
T1=$(date +%s%3N)
sleep 1
stop_load
DUR2=$(( T1 - T0 ))
GAP2=$(max_gap_ms "$LOG")
RATIO2=$(awk -v g="$GAP2" -v d="$DUR2" 'BEGIN{ if(d>0) printf "%.0f", g*100/d; else print "?" }')
printf "  CREATE INDEX CONCURRENTLY 所要: %sms   書き込みログ最大空白: %sms (%s%%)\n" "$DUR2" "$GAP2" "$RATIO2"
if [ -n "${DUR1:-}" ]; then
  echo "  → ①(${DUR1}ms、${RATIO1:-?}% ブロック)と比べると全体の所要は長くなったが"
  echo "    (2-pass + 待機のため) ブロック比率ははるかに低い — gh-ost と同じトレードオフである:"
  echo "    「より長くかかるが、より止めない」。"
fi
echo "  → MySQL の ALGORITHM=INPLACE,LOCK=NONE と同じ位置を占める — ただし、"
echo "    PostgreSQL ではこれを**オプションとして明示**しなければならない(デフォルトではない)。うっかり"
echo "    CONCURRENTLY を付け忘れると ① に戻ってしまうのが実務上の罠である。"
P "DROP INDEX IF EXISTS idx_amount;" >/dev/null 2>&1
echo
fi

if want 3; then
echo "── ③ CONCURRENTLY ビルド中に強制終了 → INVALID インデックスの罠 ──"
P "DROP INDEX IF EXISTS idx_amount;" >/dev/null 2>&1
( PGPASSWORD="$PGPASS" psql -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -d idxtest -v ON_ERROR_STOP=1 -At \
    -c "CREATE INDEX CONCURRENTLY idx_amount ON orders(amount);" >/dev/null 2>&1 & )
sleep 0.3
BPID=$(P "SELECT pid FROM pg_stat_activity WHERE query ILIKE '%CREATE INDEX CONCURRENTLY%' LIMIT 1;")
if [ -z "$BPID" ]; then
  echo "  [注意] ビルド中の backend が見つからなかった — 10,000,000 行のように遅い環境で"
  echo "         再試行せよ。少ない行数ではビルドが 0.3 秒より先に終わることがある。"
else
  echo "  ビルド中の backend pid=$BPID を強制終了する(想定: デプロイ中にデプロイパイプラインが"
  echo "  タイムアウトで殺す、あるいは DBA がうっかり kill する状況)"
  P "SELECT pg_terminate_backend($BPID);" >/dev/null
  sleep 1
  echo "  インデックスの状態(indexrelid, indisvalid, indisready):"
  P "SELECT indexrelid::regclass, indisvalid, indisready FROM pg_index WHERE indexrelid='idx_amount'::regclass;" \
    | sed 's/^/    /'
  echo "  → indisvalid=f ならこのインデックスは**プランナーが使わない** — 放っておいてもディスク"
  echo "    容量を食うだけで何の役にも立たない。普通の DROP INDEX で消すことはできるが"
  echo "    それはまた ACCESS EXCLUSIVE を取る — 消すときも CONCURRENTLY を使って初めて"
  echo "    最初から最後まで無停止を守れる。"
fi
P "DROP INDEX CONCURRENTLY IF EXISTS idx_amount;" >/dev/null 2>&1
echo
fi

LAB_DONE=1
echo "後片付け: 実験テーブル(orders)はインデックスの無い状態で残しておく。"
echo "  トポロジーを完全に片付けるには: ./teardown.sh"
