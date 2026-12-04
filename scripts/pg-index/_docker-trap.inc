# scripts/pg-index 共通 — 中断(Ctrl-C)時に Docker リソースを片付ける安全網。
LAB_DONE=0
IDX_CONTAINERS="idx-pg"

idx_container_count() {
  docker ps -a --filter "name=idx-pg" --format '{{.Names}}' 2>/dev/null | grep -c '^idx-pg' || true
}

idx_cleanup() {
  for c in $IDX_CONTAINERS; do docker rm -fv "$c" >/dev/null 2>&1; done
}

on_abort() {
  [ "${LAB_DONE:-0}" = "1" ] && return 0
  local n; n=$(idx_container_count)
  [ "${n:-0}" = "0" ] && return 0
  echo
  if [ "${KEEP:-0}" = "1" ]; then
    echo "  [中断] KEEP=1 なのでコンテナを残す。"
    return 0
  fi
  echo "  [中断] まず Docker リソースを片付ける。"
  idx_cleanup
}

trap on_abort EXIT INT TERM
