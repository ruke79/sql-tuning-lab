#!/usr/bin/env bash
# verify-lab が使う verifylab DB/アカウントを作る。ケースがテーブルを作成・削除するので、
# tpch の実習データとは必ず分離する。何度再実行しても安全(冪等)。
#
# **このスクリプトはホストで実行する。** コンテナに入る必要はない —
# ホストに psql があればそれで接続し、なければ docker exec でコンテナ内の psql を使う
# (このリポジトリの他のスクリプトと同じ方式)。
#
# スーパーユーザーの既定値は **tuner**。docker/docker-compose.yml の POSTGRES_USER が tuner なので、
# そのインスタンスには postgres ロールがそもそも存在しない。ホストに直接インストールした PostgreSQL を使うなら
# PGSUPER=postgres を渡す。
#
# 使い方:
#   ./scripts/verify/setup-verifylab.sh                  # 自動判別
#   PGSUPER=postgres ./scripts/verify/setup-verifylab.sh # ホストインストール版(スーパーユーザーが postgres)
#   CONTAINER=名前 ./scripts/verify/setup-verifylab.sh   # コンテナ名が異なるとき
#
# DB-10(CDC)は wal_level=logical を要求する — replica では論理デコードができない。
# 設定されていなければ案内だけして処理を続ける(そのケースだけ判定不能として残る)。
set -euo pipefail
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
SUPER="${PGSUPER:-tuner}"
SUPERPW="${PGSUPERPASSWORD:-tuner}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

# どの経路で接続するかを決める。ホストの psql で実際に接続できるかまで確認し、
# できなければ docker に切り替える — psql がインストールされていても、サーバーはコンテナ内にしかないことがある。
MODE=""
if command -v psql >/dev/null 2>&1 &&
   PGPASSWORD="$SUPERPW" psql -h "$PGHOST_" -p "$PGPORT_" -U "$SUPER" -d postgres -X -tAc "SELECT 1" >/dev/null 2>&1; then
  MODE=host
  run(){ PGPASSWORD="$SUPERPW" psql -h "$PGHOST_" -p "$PGPORT_" -U "$SUPER" -d postgres -X -tAc "$1"; }
elif command -v docker >/dev/null 2>&1 &&
     docker exec -e PGPASSWORD="$SUPERPW" "$CONTAINER" psql -U "$SUPER" -d postgres -X -tAc "SELECT 1" >/dev/null 2>&1; then
  MODE=docker
  run(){ docker exec -e PGPASSWORD="$SUPERPW" "$CONTAINER" psql -U "$SUPER" -d postgres -X -tAc "$1"; }
else
  echo "PostgreSQL に接続できませんでした。次のいずれかを確認してください:" >&2
  echo "  · サーバーが起動しているか        docker compose -f docker/docker-compose.yml up -d postgres" >&2
  echo "                            (ホストインストール版なら) ./scripts/restore-lab.sh" >&2
  echo "  · スーパーユーザー名が正しいか  現在 '$SUPER' で試した。" >&2
  echo "                            compose 版は tuner、ホストインストール版は通常 postgres:" >&2
  echo "                              PGSUPER=postgres $0" >&2
  echo "  · コンテナ名が正しいか  現在 '$CONTAINER' (CONTAINER=... で変更する)" >&2
  exit 1
fi
echo "接続経路: $MODE (スーパーユーザー $SUPER)"

[ "$(run "SELECT count(*) FROM pg_roles WHERE rolname='verifylab'")" = "0" ] && \
  run "CREATE ROLE verifylab LOGIN PASSWORD 'verifylab' REPLICATION CREATEROLE" >/dev/null
# DB-13(RLS)がテナントロールを作り、SET ROLE で切り替える。PG16 以降 CREATEROLE は
# 作成したロールの ADMIN しか受け取らず SET 権限を受け取れないので、自身に付与するよう設定する。
run "ALTER ROLE verifylab SET createrole_self_grant = 'set, inherit'" >/dev/null
[ "$(run "SELECT count(*) FROM pg_database WHERE datname='verifylab'")" = "0" ] && \
  run "CREATE DATABASE verifylab OWNER verifylab" >/dev/null

WAL=$(run "SHOW wal_level")
echo "verifylab DB/アカウント準備完了 (wal_level=$WAL)"
if [ "$WAL" != "logical" ]; then
  echo "  [案内] DB-10(CDC) ケースを実行するには:"
  echo "    ALTER SYSTEM SET wal_level = 'logical';  の後 PostgreSQL を再起動"
fi
