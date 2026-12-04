# scripts/pg-index 共通 — コンテナ接続ヘルパー。pg-osc/lib.sh と同じパターンで、
# 単一コンテナ(レプリケーションなし)である。
set -uo pipefail

PGPASS="${PGPASS:-postgres}"
P() { docker exec -u postgres idx-pg psql -U postgres -d idxtest -v ON_ERROR_STOP=1 -Atq -c "$1" 2>&1; }
PD() { docker exec -u postgres idx-pg psql -U postgres -d postgres -v ON_ERROR_STOP=1 -Atq -c "$1" 2>&1; }

wait_container_ready() {
  local c="$1" i
  for i in $(seq 1 60); do
    docker logs "$c" 2>&1 | grep -q 'database system is ready to accept connections' && break
    sleep 1
  done
  for i in $(seq 1 240); do
    docker exec -u postgres "$c" psql -U postgres -d postgres -c "SELECT 1" >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "  [中断] $c はログ上 ready なのに、4 分以内に実際の接続ができない。" >&2
  return 1
}
