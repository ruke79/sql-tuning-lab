#!/usr/bin/env bash
# start_load() が setsid で起動するローダー 1 個の本体。pg-osc/_loader-body.sh と
# まったく同じパターン(そのファイルで実測により見つけた「バッチ隠蔽バグ」の修正を含む) —
# coproc で接続を 1 本開いておき、statement ごとに結果を実際に読んで
# 確認してから次を送る。
#
# 環境変数: LOADER_ROWS, LOADER_HOST, LOADER_PORT, LOADER_PW, LOADER_IDX, LOADER_LOG
set -uo pipefail
marker="ok_${LOADER_IDX}_$$"
coproc LC { stdbuf -oL -eL env PGPASSWORD="$LOADER_PW" psql -h "$LOADER_HOST" -p "$LOADER_PORT" -U postgres -d idxtest -v ON_ERROR_STOP=0 -Atq; }
IN=${LC[1]}; OUT=${LC[0]}
while true; do
  id=$(( (RANDOM * RANDOM) % LOADER_ROWS + 1 ))
  printf "UPDATE orders SET cust_id=cust_id+1 WHERE id=%d; SELECT '%s';\n" "$id" "$marker" >&"$IN"
  while IFS= read -r line <&"$OUT"; do
    [ "$line" = "$marker" ] && break
  done
  date +%s%3N >> "$LOADER_LOG"
done
