#!/usr/bin/env bash
# start_load() が setsid で起動するローダー 1 個の本体。環境変数で受け取る:
#   LOADER_ROWS, LOADER_HOST, LOADER_PORT, LOADER_PW, LOADER_IDX, LOADER_LOG
#
# UPDATE ごとにその結果を実際に読んで確認してから次の UPDATE を
# 送る(bash coproc) — 一度に 1 つだけが「飛行中」になるよう強制しないと、mysql
# クライアントが複数の statement をまとめてバッチで送るのを防げない
# (t-online-ddl.sh の start_load() のコメント参照 — このバッチ現象こそが cutover
# ブロッキングの測定を完全に隠していた実際の原因である)。
set -uo pipefail
marker="ok_${LOADER_IDX}_$$"
coproc LC { stdbuf -oL -eL mysql -h "$LOADER_HOST" -P "$LOADER_PORT" -uroot -p"$LOADER_PW" -N; }
IN=${LC[1]}; OUT=${LC[0]}
while true; do
  id=$(( (RANDOM * RANDOM) % LOADER_ROWS + 1 ))
  printf "UPDATE osctest.orders SET amount=amount+1 WHERE id=%d; SELECT '%s';\n" "$id" "$marker" >&"$IN"
  while IFS= read -r line <&"$OUT"; do
    [ "$line" = "$marker" ] && break
  done
  date +%s%3N >> "$LOADER_LOG"
done
