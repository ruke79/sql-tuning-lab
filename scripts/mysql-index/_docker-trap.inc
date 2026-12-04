# scripts/mysql-index 共通 — 中断(Ctrl-C)時に Docker リソースを片付ける安全網。
# mysql-osc/_docker-trap.inc と同じ考え方(§9 参照) — エラーなく残る汚染が
# 最も悪い。コンテナが 1 個だけなのでずっと単純である。
LAB_DONE=0
IDX_CONTAINERS="idx-mysql"

idx_container_count() {
  docker ps -a --filter "name=idx-mysql" --format '{{.Names}}' 2>/dev/null | grep -c '^idx-mysql' || true
}

idx_cleanup() {
  # `-v` で匿名ボリュームまで一緒に消す — mysql-osc で再構成を繰り返す中、29GB を
  # 孤児ボリュームとして失った前例がある(§9 参照)。
  for c in $IDX_CONTAINERS; do docker rm -fv "$c" >/dev/null 2>&1; done
}

on_abort() {
  [ "${LAB_DONE:-0}" = "1" ] && return 0
  local n; n=$(idx_container_count)
  [ "${n:-0}" = "0" ] && return 0
  echo
  if [ "${KEEP:-0}" = "1" ]; then
    echo "  [中断] KEEP=1 なのでコンテナを残す — 次回の実行が再利用する。"
    return 0
  fi
  echo "  [中断] まず Docker リソースを片付ける。"
  idx_cleanup
}

trap on_abort EXIT INT TERM
