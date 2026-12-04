#!/usr/bin/env bash
# start_load() が setsid で起動するローダー 1 個の本体。環境変数で受け取る:
#   LOADER_ROWS, LOADER_HOST, LOADER_PORT, LOADER_PW, LOADER_IDX, LOADER_LOG
#
# UPDATE ごとにその結果を実際に読んで確認してから次の UPDATE を
# 送る(bash coproc) — 一度に 1 つだけが「飛行中」になるよう強制しないと、psql/mysql
# クライアントが複数の statement をまとめてバッチで送るのを防げない。
# ⚠️ ★致命的バグ、実測で発見★ — 元の「生成器 | psql | while read」
# 構造は**クライアントが statement ごとに結果を flush しないことがある
# 点**を見落としていた(mysql クライアントはそもそも flush しない、psql は条件に
# よって異なる — どちらも入力が出力処理より速いと複数の statement を
# 一度に送り、その結果も一度に吐き出す)。その間に実際には数百 ms
# 詰まっていても、ログには「ほぼ同時に複数行」と出るので空白が見えない。
# max_gap_ms() で取り出す「cutover ブロック(ms)」/「書き込みログ最大空白」がすべて
# このバグにさらされていた。
set -uo pipefail
marker="ok_${LOADER_IDX}_$$"
coproc LC { stdbuf -oL -eL env PGPASSWORD="$LOADER_PW" psql -h "$LOADER_HOST" -p "$LOADER_PORT" -U postgres -d pgosctest -v ON_ERROR_STOP=0 -Atq; }
IN=${LC[1]}; OUT=${LC[0]}
while true; do
  id=$(( (RANDOM * RANDOM) % LOADER_ROWS + 1 ))
  printf "UPDATE orders SET amount=amount+1 WHERE id=%d; SELECT '%s';\n" "$id" "$marker" >&"$IN"
  while IFS= read -r line <&"$OUT"; do
    [ "$line" = "$marker" ] && break
  done
  date +%s%3N >> "$LOADER_LOG"
done
