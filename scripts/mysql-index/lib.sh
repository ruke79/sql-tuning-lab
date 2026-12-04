# scripts/mysql-index 共通 — コンテナ接続ヘルパー。mysql-osc/lib.sh と同じパターンで、
# 単一コンテナ(レプリケーションなし)なので P() 1 つだけ — この実験はインデックス作成そのものの
# ブロッキングを見るものなので、replica lag スロットルの比較は要らない。
set -uo pipefail

MYROOT_PW="${MYROOT_PW:-root}"

P() { docker exec idx-mysql mysql -uroot -p"$MYROOT_PW" -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }

# mysql-osc/lib.sh の「ready for connections 2 回 + 本物の SELECT 1」の教訓をそのまま
# 持ち込む(§9 mysql-osc 参照) — ログの文言だけ見て接続可能だと信じてはいけない。
wait_container_ready() {
  local c="$1" i
  for i in $(seq 1 60); do
    [ "$(docker logs "$c" 2>&1 | grep -c 'ready for connections')" -ge 2 ] && break
    sleep 1
  done
  for i in $(seq 1 240); do
    docker exec "$c" mysql -uroot -p"$MYROOT_PW" -e "SELECT 1" >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "  [中断] $c はログ上 ready なのに、4 分以内に実際の接続ができない — docker logs $c で確認せよ。" >&2
  return 1
}
