# scripts/pg-osc 共通 — コンテナ接続ヘルパー。
#
# docker exec で接続する(ホストに psql クライアントが無くてもよい — コンテナ内の
# psql クライアントを使う)。
set -uo pipefail

PGPASS="${PGPASS:-postgres}"

P()  { docker exec -u postgres pg-primary  psql -U postgres -d pgosctest -v ON_ERROR_STOP=1 -Atq -c "$1" 2>&1; }
R1() { docker exec -u postgres pg-replica1 psql -U postgres -d pgosctest -v ON_ERROR_STOP=1 -Atq -c "$1" 2>&1; }
R2() { docker exec -u postgres pg-replica2 psql -U postgres -d pgosctest -v ON_ERROR_STOP=1 -Atq -c "$1" 2>&1; }
# postgres デフォルト db に接続する版(DB がまだ無いとき CREATE DATABASE などに使う)。
PD() { docker exec -u postgres pg-primary  psql -U postgres -d postgres   -v ON_ERROR_STOP=1 -Atq -c "$1" 2>&1; }

pg_ip() { docker inspect -f '{{(index .NetworkSettings.Networks "'"$PG_NET"'").IPAddress}}' "$1"; }

# MySQL 版(wait_container_ready)と同じ理由 — "ready to accept connections" が
# ログに出ることと実際に接続できることの間には一瞬のずれがありうる。ログの
# 文言ではなく、本物の SELECT 1 が成功するのを待つ。
wait_container_ready() {
  local c="$1" i
  for i in $(seq 1 60); do
    [ "$(docker logs "$c" 2>&1 | grep -c 'database system is ready to accept connections')" -ge 1 ] && break
    sleep 1
  done
  # ⚠️ mysql-osc で実測で経験した — 止めたコンテナを再起動するとき、大量の
  # データ(10M 行)だと復旧(WAL replay)に 30 秒以上かかりうる。リトライを
  # 多めに増やす(最大 4 分)。
  for i in $(seq 1 240); do
    docker exec -u postgres "$c" psql -U postgres -d postgres -tAc "SELECT 1" >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "  [中断] $c はログ上 ready なのに、4 分以内に実際の接続ができない — docker logs $c で確認せよ。" >&2
  return 1
}

# レプリケーションが**実際に**追いついたか — WAL の receive/replay LSN が primary の現在の
# LSN と等しくなるまで待つ(MySQL 版の Seconds_Behind_Source=0 と同じ役割)。
wait_replica_caught_up() {
  local who="$1" fn="$2" i primary_lsn replica_lsn
  for i in $(seq 1 60); do
    primary_lsn=$(P "SELECT pg_current_wal_lsn();" 2>/dev/null)
    replica_lsn=$("$fn" "SELECT pg_last_wal_replay_lsn();" 2>/dev/null)
    if [ -n "$primary_lsn" ] && [ "$primary_lsn" = "$replica_lsn" ]; then
      return 0
    fi
    sleep 1
  done
  echo "  [警告] $who のレプリケーションが 60 秒以内に追いつかなかった(primary=$primary_lsn replica=$replica_lsn)。" >&2
  return 1
}
