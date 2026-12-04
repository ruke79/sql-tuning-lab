#!/usr/bin/env bash
# scripts/mysql-osc 専用 — 既に動いている gh-ost(例: 手動で先に動かしておいた
# CHUNKS=100)が終わるのを待ってから、続けて指定した CHUNKS を実行しつつ
# monitor.sh のプロファイリング値(バッファプールヒット率・fsync/秒・スループット)を同じ
# タイムラインでログに残す。
#
# なぜ必要か。t-online-ddl.sh は CHUNKS 内の値を順に回すが、既に別に
# 手で動かしておいた実行(例: chunk=100 だけ先に動かした場合)を引き継いで「残りの
# チャンク」を自動でつなぐ機能は無い。そして gh-ost 自身の Copy/ETA ログは
# 「どこまで進んだか」は見せても「なぜ遅いか」は見せない — monitor.sh を一緒に
# 動かして、その答えを同じ時刻基準で残す。
#
# 使い方:
#   ./scripts/mysql-osc/profiled-run.sh                        # デフォルト: CHUNKS="1000 10000", ONLY=3
#   CHUNKS="1000 10000" ./scripts/mysql-osc/profiled-run.sh
#   ONLY=34 CHUNKS=10000 ./scripts/mysql-osc/profiled-run.sh    # ③④ 両方
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

CHUNKS="${CHUNKS:-1000 10000}"
ONLY="${ONLY:-3}"
LOGDIR="${LOGDIR:-/tmp/mysql-osc-scratch/profile-runs}"
mkdir -p "$LOGDIR"
TS="$(date +%Y%m%d-%H%M%S)"
RUN_LOG="$LOGDIR/run-$TS.log"
MON_LOG="$LOGDIR/monitor-$TS.log"

echo "実行ログ: $RUN_LOG"
echo "モニターログ: $MON_LOG"

# ── 既に動いている t-online-ddl.sh があれば**完全に終わるまで**待つ。
#    ⚠️ 最初は gh-ost の**バイナリ**が起動しているかだけを見ていた — ところが t-online-ddl.sh
#    にはチャンクの合間(100→1000→10000)に restore_to_int()(COPY、数秒〜数十秒)と
#    背景負荷の再確認を行う、**gh-ost が起動していない空白区間**がある。実測で
#    まさにこの区間で事故が起きた: よりによってその空白区間にこのスクリプトが「gh-ost
#    がいない、終わった」と誤判定して自分の分を始めてしまい、元の実行がすぐ続けて自分の
#    chunk=1000 を始めたため、**2 つの gh-ost が同じテーブルを同時にマイグレーション**
#    しようとして "FATAL another gh-ost process is already migrating ... lock held
#    by connection id ..." で衝突した。gh-ost ではなく**オーケストレーター
#    スクリプト自身**(t-online-ddl.sh)が完全に終わったかを見なければならない — チャンク
#    の合間の空白区間でもそのプロセスは生き続けている。 ──
if pgrep -f '[t]-online-ddl.sh' >/dev/null 2>&1; then
  echo "── 既に動いている t-online-ddl.sh がある — 完全に終わるまで待つ ──"
  while pgrep -f '[t]-online-ddl.sh' >/dev/null 2>&1; do
    sleep 5
  done
  echo "  終わった。続けて開始する。"
fi
# gh-ost 自体ももう一度 — t-online-ddl.sh がちょうど終わっても、その子の gh-ost が
# 整理中かもしれない(§9 の Ctrl-C 競合の記録を参照)。
while pgrep -f '[g]h-ost' >/dev/null 2>&1; do
  sleep 2
done

# ── monitor.sh をバックグラウンドで起動し、同じタイムラインに残す。 ──
./monitor.sh > "$MON_LOG" 2>&1 &
MON_PID=$!
trap 'kill "$MON_PID" 2>/dev/null' EXIT

echo "── CHUNKS=\"$CHUNKS\" ONLY=$ONLY 開始 ──"
CHUNKS="$CHUNKS" ONLY="$ONLY" ./t-online-ddl.sh 2>&1 | tee "$RUN_LOG"

kill "$MON_PID" 2>/dev/null
trap - EXIT
echo
echo "完了。"
echo "  実行ログ: $RUN_LOG"
echo "  モニターログ: $MON_LOG"
