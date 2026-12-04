# scripts/mysql-osc 共通 — 中断(Ctrl-C)時に Docker リソースを片付ける安全網。
#
# なぜ必要か。
#   このディレクトリの実験はコンテナ 3 個(primary・replica1・replica2)とバックグラウンドの
#   書き込み負荷(sysbench またはカスタム writer)、そして gh-ost が作るソケット/スロットル
#   ファイルを残す。10M 行のバックフィルは数分〜数十分かかるので**実際に途中でキャンセルされる。**
#   中断するとコンテナが起動したまま残り、次の実行が「既に起動している」と勘違いして
#   古いデータの上で測定したり、ポートが衝突してエラーなしに別のものを測ったりする。
#   _abort-trap.inc(§T-9)と同じ考え方 — **エラーにならない汚染が最も悪い。**
#
# このファイルの使い方。
#   1. docker_exists() などのヘルパー定義の後、本体ロジックの前に source する。
#   2. 本体が正常終了する箇所で LAB_DONE=1 を置く。
#   3. KEEP=1 なら中断時にもコンテナを残す(次の実行で再利用)。

LAB_DONE=0
OSC_NET="${OSC_NET:-osc-net}"
OSC_CONTAINERS="osc-primary osc-replica1 osc-replica2"

osc_container_count() {
  docker ps -a --filter "name=osc-" --format '{{.Names}}' 2>/dev/null | grep -c '^osc-' || true
}

osc_cleanup() {
  # ⚠️ `docker rm -f`(ボリュームオプションなし)はコンテナだけを消し、データディレクトリの
  # 匿名ボリュームはそのまま残す — 10M 行の InnoDB データ(コンテナあたり数 GB)が
  # FORCE=1 の再実行のたびに溜まってディスクを食い尽くす(実測: このディレクトリを繰り返し
  # 再構成していて "No space left on device" でコンテナ起動そのものが失敗した —
  # 匿名ボリューム 46 個、29GB が孤児として残っていた)。`-v` でコンテナと一緒に消す。
  for c in $OSC_CONTAINERS; do docker rm -fv "$c" >/dev/null 2>&1; done
  docker network rm "$OSC_NET" >/dev/null 2>&1
  # gh-ost は作業中断時にソケット・スロットルのフラグファイルを片付けない。
  rm -f /tmp/gh-ost.*.sock /tmp/gh-ost.throttle 2>/dev/null
}

on_abort() {
  [ "${LAB_DONE:-0}" = "1" ] && return 0
  local n; n=$(osc_container_count)
  [ "${n:-0}" = "0" ] && return 0
  echo
  if [ "${KEEP:-0}" = "1" ]; then
    echo "  [中断] KEEP=1 なのでコンテナ ${n} 個を残す — 次回の実行が再利用する。"
         完全に片付けるには: ./scripts/mysql-osc/teardown.sh
    return 0
  fi
  echo "  [中断] まず Docker リソースを片付ける — 残すと次の実行が古いデータの上で測ったり"
  echo "         ポート/コンテナ名の衝突でエラーなしに別のものを測ったりする。"
  osc_cleanup
  echo "         残っている osc-* コンテナ: $(osc_container_count)   (0 であるべき)"
}

trap on_abort EXIT INT TERM
