#!/usr/bin/env bash
# §X-5(本の範囲外) オンラインインデックス作成 — MySQL 側。ALGORITHM=INPLACE,LOCK=NONE
# (InnoDB が 8.0 からタダで提供するオンラインインデックスビルド) vs ALGORITHM=COPY
# (強制的に昔のやり方を再現 — テーブル全体をコピーして作り直す)。
#
# なぜ重要か — §X-2/§X-3 は「カラム型を変える」変更しか扱っていない。実務で
# 「無停止スキーマ変更」のもう一つの軸は**インデックス追加**である。MySQL は InnoDB
# オンライン DDL(5.6+)がインデックス作成をデフォルトでオンライン化した — gh-ost が必要な
# ケース(型変更)と違い、インデックスは普通ネイティブ ALTER だけで十分であることを
# この実験が示す。
#
# ⚠️ このローダー(_loader-body.sh)は §X-2 で実測により見つけた「バッチ隠蔽バグ」を
# 回避する同期式(coproc)版である — 過去の「生成器 | mysql | while read」
# 構造で測っていたら、②(COPY)のブロッキングがほとんど見えないという完全に誤った結論が
# 出るところだった(§X-2 参照)。
#
# 使い方:
#   ./setup.sh を先に実行してトポロジーを準備しておく。
#   ./t-online-index.sh            # すべて
#   ONLY=1 ./t-online-index.sh     # INPLACE,LOCK=NONE のみ
#   ONLY=2 ./t-online-index.sh     # COPY 強制のみ
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

ONLY="${ONLY:-12}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
LOADERS="${LOADERS:-4}"
PROBEDIR="${PROBEDIR:-/tmp/mysql-index-scratch/probe}"; mkdir -p "$PROBEDIR"

PRIMARY_HOST=127.0.0.1; PRIMARY_PORT=3310

if ! command -v mysql >/dev/null 2>&1; then
  echo "  [中断] ホストに mysql クライアントが無い — 背景負荷の接続に必要である。"
  exit 1
fi
if ! PREFLIGHT=$(mysql -h "$PRIMARY_HOST" -P "$PRIMARY_PORT" -uroot -p"$MYROOT_PW" -e "SELECT 1" 2>&1); then
  echo "  [中断] primary(${PRIMARY_HOST}:${PRIMARY_PORT}) への接続失敗 — 実際のエラー:"
  echo "$PREFLIGHT" | sed 's/^/    /'
  exit 1
fi

ROWS=$(P "SELECT count(*) FROM idxtest.orders" | tail -1)
case "$ROWS" in ''|*[!0-9]*) echo "  [中断] idxtest.orders を読めなかった。"; exit 1;; esac
echo "§X-5 オンラインインデックス作成(MySQL) — ALGORITHM=INPLACE,LOCK=NONE vs COPY"
echo "  idxtest.orders ${ROWS} 行 (amount カラムにはまだインデックスなし)"
echo

. ./_exp-trap.inc

start_load() {
  local logfile="$1"
  : > "$logfile"
  for i in $(seq 1 "$LOADERS"); do
    LOADER_ROWS="$ROWS" LOADER_HOST="$PRIMARY_HOST" LOADER_PORT="$PRIMARY_PORT" \
    LOADER_PW="$MYROOT_PW" LOADER_IDX="$i" LOADER_LOG="$logfile" \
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
echo "── ① ADD INDEX, ALGORITHM=INPLACE, LOCK=NONE — InnoDB オンラインインデックスビルド ──"
P "DROP INDEX idx_amount ON idxtest.orders;" >/dev/null 2>&1
LOG="$PROBEDIR/inplace.log"
start_load "$LOG"
verify_load_running "$LOG" || { stop_load; exit 1; }
T0=$(date +%s%3N)
P "ALTER TABLE idxtest.orders ADD INDEX idx_amount (amount), ALGORITHM=INPLACE, LOCK=NONE;" >/dev/null
T1=$(date +%s%3N)
sleep 1
stop_load
DUR1=$(( T1 - T0 ))
GAP1=$(max_gap_ms "$LOG")
printf "  ALTER 所要: %sms   書き込みログ最大空白: %sms\n" "$DUR1" "$GAP1"
echo "  → InnoDB がバックグラウンドで B+木を作り、終わるときに短くメタデータロックだけを取る。"
echo "    gh-ost のようなツールが無くても、ネイティブ ALTER 1 つでほぼ無停止である。"
P "DROP INDEX idx_amount ON idxtest.orders;" >/dev/null 2>&1
echo
fi

if want 2; then
echo "── ② 同じインデックスを ALGORITHM=COPY で強制 — 昔のやり方(8.0 以前のデフォルト)を再現 ──"
LOG="$PROBEDIR/copy.log"
start_load "$LOG"
verify_load_running "$LOG" || { stop_load; exit 1; }
T0=$(date +%s%3N)
P "ALTER TABLE idxtest.orders ADD INDEX idx_amount (amount), ALGORITHM=COPY;" >/dev/null
T1=$(date +%s%3N)
sleep 1
stop_load
DUR2=$(( T1 - T0 ))
GAP2=$(max_gap_ms "$LOG")
printf "  ALTER 所要: %sms (%.1f秒)   書き込みログ最大空白: %sms (%.1f秒)\n" \
  "$DUR2" "$(awk -v d=$DUR2 'BEGIN{print d/1000}')" "$GAP2" "$(awk -v g=$GAP2 'BEGIN{print g/1000}')"
RATIO2=$(awk -v g="$GAP2" -v d="$DUR2" 'BEGIN{ if(d>0) printf "%.0f", g*100/d; else print "?" }')
echo "  → 最大空白が ALTER 全体時間の ${RATIO2}% である — COPY はテーブル全体を"
echo "    書き直し、その間ずっと書き込みを止める。インデックス追加でも COPY を強制すると"
echo "    §X-2 の MODIFY COPY(カラム型変更)と同じ問題がそのまま起きるということである。"
P "DROP INDEX idx_amount ON idxtest.orders;" >/dev/null 2>&1
echo
fi

LAB_DONE=1
echo "後片付け: 実験テーブル(idxtest.orders)はインデックスの無い状態で残しておく。"
echo "  トポロジーを完全に片付けるには: ./teardown.sh"
