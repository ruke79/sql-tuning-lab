#!/usr/bin/env bash
# start_load() が setsid で起動するローダー 1 個の本体。mysql-osc/_loader-body.sh
# とまったく同じパターン(そのファイルで実測により見つけた「バッチ隠蔽バグ」の修正を含む) —
# coproc で接続を 1 本開いておき、statement ごとに結果を実際に読んで
# 確認してから次を送る。入力が処理速度より速いと mysql クライアントが
# 複数の statement をバッチにまとめて送り、結果も一度に吐き出すのでブロッキングが
# 隠れることが実測で確認された(§X-2 参照) — 一度に 1 つだけが「飛行中」になるよう
# 強制すればバッチにまとめられようがない。
#
# 環境変数: LOADER_ROWS, LOADER_HOST, LOADER_PORT, LOADER_PW, LOADER_IDX, LOADER_LOG
set -uo pipefail
marker="ok_${LOADER_IDX}_$$"
coproc LC { stdbuf -oL -eL mysql -h "$LOADER_HOST" -P "$LOADER_PORT" -uroot -p"$LOADER_PW" -N; }
IN=${LC[1]}; OUT=${LC[0]}
while true; do
  id=$(( (RANDOM * RANDOM) % LOADER_ROWS + 1 ))
  printf "UPDATE idxtest.orders SET cust_id=cust_id+1 WHERE id=%d; SELECT '%s';\n" "$id" "$marker" >&"$IN"
  while IFS= read -r line <&"$OUT"; do
    [ "$line" = "$marker" ] && break
  done
  date +%s%3N >> "$LOADER_LOG"
done
