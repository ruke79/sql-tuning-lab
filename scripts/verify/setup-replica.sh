#!/usr/bin/env bash
# DB-24(レプリケーション遅延 / read-your-writes)検証用のストリーミングレプリカをローカルに作る。
# Docker なしで Debian/Ubuntu の PostgreSQL クラスタツールだけを使う —
# このセッションでこの方式により DB-24 を INCONCLUSIVE → CONFIRMED に変えた。
#
#   ./scripts/verify/setup-replica.sh          # 作成 + 起動
#   ./scripts/verify/setup-replica.sh drop     # 削除
#
# 前提条件: プライマリ(5432)が起動しており、verifylab ロールに REPLICATION 属性があること
#            (setup-verifylab.sh が付与する)。pg_hba に host replication エントリも必要
#            — Debian の既定設定に 127.0.0.1/::1 用として既に入っている。
set -euo pipefail

VER="${PG_VERSION:-16}"
CLUSTER="${REPLICA_CLUSTER:-replica}"
PRIMARY_PORT="${PGPORT:-5432}"
DATA="/var/lib/postgresql/$VER/$CLUSTER"
CONF="/etc/postgresql/$VER/$CLUSTER/postgresql.conf"

drop(){
  pg_ctlcluster "$VER" "$CLUSTER" stop 2>/dev/null || true
  pg_dropcluster "$VER" "$CLUSTER" 2>/dev/null || true
  echo "レプリカクラスタを削除した"
  exit 0
}
[ "${1:-}" = "drop" ] && drop

# 1) クラスタの骨格 (ポートは pg_createcluster が空いているものを割り当てる — 通常 5433)
if [ ! -f "$CONF" ]; then
  pg_createcluster "$VER" "$CLUSTER" >/dev/null
fi
REPLICA_PORT=$(awk -F'[ \t=]+' '/^port/{print $2}' "$CONF")
pg_ctlcluster "$VER" "$CLUSTER" stop 2>/dev/null || true

# 2) ベースバックアップでレプリカを作る (-R が standby.signal と primary_conninfo を書いてくれる)
sudo -u postgres bash -c "cat > ~/.pgpass <<'PGP'
localhost:$PRIMARY_PORT:replication:verifylab:verifylab
localhost:$PRIMARY_PORT:*:verifylab:verifylab
PGP
chmod 600 ~/.pgpass"
rm -rf "${DATA:?}"/*
sudo -u postgres env PGPASSWORD=verifylab pg_basebackup \
    -h localhost -p "$PRIMARY_PORT" -U verifylab -D "$DATA" -Fp -Xs -R

# 3) 観測ウィンドウを開く設定
if ! grep -q recovery_min_apply_delay "$CONF"; then
  cat >> "$CONF" <<'EOF'

# ── DB-24(レプリケーション遅延 / read-your-writes)検証用 ──────────────────────────
hot_standby = on
# プライマリとレプリカが同一ホストだとレプリケーションが数 ms 以内に追いつき、「書き込み直後に古い値が
# 見える」現象を観測するウィンドウ自体が開かない(実際に INCONCLUSIVE になった)。
# WAL 再生を実際に遅らせる PostgreSQL の正式機能なので、結果を作るのではなく、
# 実務で不規則に起きる遅延を観測可能な大きさに固定するものである。
recovery_min_apply_delay = '2s'
EOF
fi

pg_ctlcluster "$VER" "$CLUSTER" start
sleep 3
echo "レプリカ起動 (ポート $REPLICA_PORT)"
PGPASSWORD=verifylab psql -h localhost -p "$REPLICA_PORT" -U verifylab -d verifylab -X -tAc \
  "SELECT '  recovery=' || pg_is_in_recovery() || ' delay=' || current_setting('recovery_min_apply_delay')"
echo
echo "検証:"
echo "  ./gradlew :verify-lab:test -Dverify.only=DB-24"
[ "$REPLICA_PORT" != "5433" ] && echo "  ※ ポートが 5433 ではないので REPLICA_PORT=$REPLICA_PORT を渡す必要がある"
exit 0
