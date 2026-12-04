#!/usr/bin/env bash
# §X-3(本の範囲外) 無停止スキーマ変更 — PostgreSQL 版 — トポロジー準備。
#
# MySQL 版(scripts/mysql-osc)と構造は同じ: 1 primary + replica 2 個(正常 1 /
# 遅延 1)を Docker で起動し、物理ストリーミングレプリケーションを張る。なぜ PG は別の構造で
# 行く必要があるのか — MySQL は replica が**空の状態で始まり** CHANGE REPLICATION
# SOURCE で特定の binlog 位置からストリーミングを受ければよいが、PostgreSQL の物理
# レプリケーションには**本物のベースバックアップ**(pg_basebackup)が必要である — だから primary を
# 先に起動し、pg_basebackup でデータディレクトリをコピーして、それで replica を
# 起動する。
#
# replica2 の人為的な遅延は、MySQL の SOURCE_DELAY に正確に対応する PG 設定
# `recovery_min_apply_delay` で作る — WAL はすべて受け取っておきながら、再生(replay)だけを
# その分遅らせる。
#
# 使い方:
#   ./setup-topology.sh                   # デフォルト: 1,000 万行
#   ROWS=1000000 ./setup-topology.sh      # 高速な反復用 — 100 万行
#   REPLICA_DELAY=30 ./setup-topology.sh  # replica2 の遅延秒数 (デフォルト 30)
#   FORCE=1 ./setup-topology.sh           # 既に起動していても消して作り直す
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

ROWS="${ROWS:-10000000}"
REPLICA_DELAY="${REPLICA_DELAY:-30}"
PG_NET="${PG_NET:-pg-osc-net}"
PG_CONTAINERS="pg-primary pg-replica1 pg-replica2"
PG_VOLUMES="pg-osc-primary-data pg-osc-replica1-data pg-osc-replica2-data"

. ./_docker-trap.inc

pg_osc_container_count() {
  docker ps -a --filter "name=pg-" --format '{{.Names}}' 2>/dev/null | grep -c '^pg-' || true
}

# ⚠️ _docker-trap.inc は scripts/mysql-osc で OSC_CONTAINERS="osc-*" として作った
# 汎用トラップをそのままコピーしてきたものである — ここでは名前が違う(pg-*)ので、その変数を
# 上書きしなければならない。osc_cleanup/osc_container_count は OSC_CONTAINERS/OSC_NET を
# 参照するので、ここに合わせて再定義する。
OSC_NET="$PG_NET"
OSC_CONTAINERS="$PG_CONTAINERS"
osc_cleanup() {
  for c in $PG_CONTAINERS; do docker rm -fv "$c" >/dev/null 2>&1; done
  for v in $PG_VOLUMES; do docker volume rm "$v" >/dev/null 2>&1; done
  docker network rm "$PG_NET" >/dev/null 2>&1
}
osc_container_count() { pg_osc_container_count; }

existing=$(pg_osc_container_count)
if [ "${existing:-0}" -ge 3 ] && [ "${FORCE:-0}" != "1" ]; then
  # ⚠️「ある」(docker ps -a)と「起動して動いている」は別の状態である(mysql-osc で実測で
  # 経験した — 停止しているのにすぐクエリして "is not running" エラー) — 起動してから使う。
  echo "  既に ${existing} 個ある — 停止していれば起動してそのまま使う(FORCE=1 で作り直せる)。"
  docker start $PG_CONTAINERS >/dev/null 2>&1
  # ⚠️★事故の実測(mysql-osc にて)★ — ここで wait が失敗すると trap(on_abort)が
  # 「中断」とみなして**既にあったデータを丸ごと消した**。再利用経路では
  # 遅くてもデータを消してはいけない — 先に trap を外し、案内だけして抜ける。
  if ! wait_container_ready pg-primary; then
    trap - EXIT INT TERM
    echo "  [中断] 大量データの復旧が遅いのかもしれない — データはそのまま残した(消していない)。"
    echo "         docker logs pg-primary で進行状況を確認し、もう少し待ってからこのスクリプトを再実行せよ。"
    exit 1
  fi
  cnt=$(P "SELECT count(*) FROM orders" 2>/dev/null)
  echo "  orders 行数: ${cnt:-?}"
  LAB_DONE=1
  exit 0
fi
osc_cleanup

echo "── primary 起動 ──"
docker network create "$PG_NET" >/dev/null
docker volume create pg-osc-primary-data >/dev/null
docker run -d --name pg-primary --network "$PG_NET" -p 127.0.0.1:5433:5432 \
  -v pg-osc-primary-data:/var/lib/postgresql/data \
  -e POSTGRES_PASSWORD="$PGPASS" -e POSTGRES_HOST_AUTH_METHOD=trust \
  postgres:16 \
  -c wal_level=replica -c max_wal_senders=10 -c max_replication_slots=10 \
  -c hot_standby=on >/dev/null
wait_container_ready pg-primary || exit 1
echo "  pg-primary ready"

echo
echo "── レプリケーション用アカウント + ベースバックアップで replica 2 個を準備 ──"
# ⚠️ ここでエラーを隠すと(>/dev/null 2>&1) CREATE ROLE が一時的に失敗しても
# 誰も気づかない — 実測: まさにこの箇所で CREATE ROLE が静かに失敗し、
# 症状は数段階後(pg_basebackup の "role replicator does not exist")になって初めて
# 現れた。"ready for connections" がログに出ても DDL がすぐにすべて通るとは
# 限らない、というのがこのディレクトリで繰り返される教訓である(wait_container_ready の
# コメント参照) — ここも同じパターンなのでリトライ + 実際の確認を入れる。
for i in 1 2 3 4 5; do
  PD "CREATE ROLE replicator WITH REPLICATION LOGIN;" >/dev/null 2>&1
  [ "$(PD "SELECT 1 FROM pg_roles WHERE rolname='replicator';")" = "1" ] && break
  sleep 1
done
if [ "$(PD "SELECT 1 FROM pg_roles WHERE rolname='replicator';")" != "1" ]; then
  echo "  [中断] replicator ロールを 5 回リトライしても作れなかった。"
  exit 1
fi
# ⚠️ POSTGRES_HOST_AUTH_METHOD=trust は `host all all all trust` の 1 行だけを
# pg_hba.conf に追加する — pg_hba.conf で "replication" は database フィールドの
# "all" に**含まれない**別項目である(公式ドキュメントに明記されている)。そのため
# 他のコンテナ(replica1/2)から来るレプリケーション接続はループバック専用の行にしか当たらず
# 拒否される(実測: "no pg_hba.conf entry for replication connection from host
# ..." — pg_basebackup がこのエラーで失敗してボリュームが空のまま残り、その
# 空のボリュームで replica コンテナを上げるとエントリポイントが "uninitialized" と
# 判断して再び initdb を要求した — 本当の原因は数段階前なのに、症状はまったく
# 別の場所[replica コンテナの起動]で現れた)。レプリケーション専用の行を明示的に
# 追加して反映する。
docker exec -u postgres pg-primary bash -c \
  "echo 'host replication all all trust' >> /var/lib/postgresql/data/pg_hba.conf"
# ⚠️ P() は pgosctest DB に接続するが、この時点ではまだその DB が無い(後で作る)
# — P で呼ぶと接続自体が静かに失敗し、pg_reload_conf() が効かない
# (実測: この行のせいで pg_hba.conf に行を追加しても反映されなかった)。常に存在する
# postgres DB に接続する PD を使う。
PD "SELECT pg_reload_conf();" >/dev/null 2>&1

docker volume create pg-osc-replica1-data >/dev/null
docker volume create pg-osc-replica2-data >/dev/null

# ⚠️ pg_basebackup はホストではなく**primary と同じ Docker ネットワーク内**で
# 動かさなければならない(サービス名 pg-primary で辿り着く) — だから使い捨てコンテナで動かす。
# -R は standby.signal + primary_conninfo を自動で書いてくれる(PG12+)。
for n in 1 2; do
  docker run --rm --network "$PG_NET" -u postgres \
    -v "pg-osc-replica${n}-data:/var/lib/postgresql/data" \
    postgres:16 bash -c \
    "pg_basebackup -h pg-primary -U replicator -D /var/lib/postgresql/data -P -R --wal-method=stream" \
    >/dev/null 2>&1
done

# replica2 だけ recovery_min_apply_delay を追加して人為的に遅延させる — MySQL
# 版の SOURCE_DELAY とまったく同じ役割(WAL はすべて受け取り、再生だけを遅らせる)。
docker run --rm -u postgres -v pg-osc-replica2-data:/var/lib/postgresql/data postgres:16 \
  bash -c "echo \"recovery_min_apply_delay = '${REPLICA_DELAY}s'\" >> /var/lib/postgresql/data/postgresql.auto.conf"

docker run -d --name pg-replica1 --network "$PG_NET" -p 127.0.0.1:5434:5432 \
  -v pg-osc-replica1-data:/var/lib/postgresql/data postgres:16 >/dev/null
docker run -d --name pg-replica2 --network "$PG_NET" -p 127.0.0.1:5435:5432 \
  -v pg-osc-replica2-data:/var/lib/postgresql/data postgres:16 >/dev/null

wait_container_ready pg-replica1 || exit 1
echo "  pg-replica1 ready"
wait_container_ready pg-replica2 || exit 1
echo "  pg-replica2 ready"

wait_replica_caught_up "replica1(正常)" R1 || { echo "  [中断] レプリケーションがつながらなければ残りはすべて無意味である。"; exit 1; }
# replica2 はわざと遅延させたので「追いつき」を待たない。
r2_replaying=$(R2 "SELECT pg_is_wal_replay_paused();" 2>/dev/null)
echo "  replica2(遅延 ${REPLICA_DELAY}s): レプリケーション受信中(再生のみ遅延)"

echo
echo "── テストテーブル準備 (${ROWS} 行) ──"
PD "DROP DATABASE IF EXISTS pgosctest;" >/dev/null
PD "CREATE DATABASE pgosctest;" >/dev/null
P "CREATE TABLE orders (
     id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
     cust_id INT NOT NULL,
     amount INT NOT NULL,
     created_at TIMESTAMPTZ DEFAULT now()
   );" >/dev/null

# ⚠️ MySQL 版は自己参照の倍増(INSERT...SELECT FROM t)で素早く埋めたが、そこで
# AUTO_INCREMENT が行数分だけ連続して振られないバグを実測で捕まえたことがある
# (§9)。PostgreSQL の GENERATED ALWAYS AS IDENTITY も内部的にはシーケンスなので同じ
# 罠がありうる — だからここでも id 値ではなく**行数**で目標を合わせる。
P "INSERT INTO orders (cust_id, amount) VALUES (1, 100);" >/dev/null
n=1
while [ "$n" -lt "$ROWS" ]; do
  before="$n"
  out=$(P "INSERT INTO orders (cust_id, amount)
       SELECT (random()*1000000)::int+1, (random()*100000)::int+1 FROM orders;")
  if echo "$out" | grep -qi "ERROR"; then
    echo "  [中断] 倍増中の SQL エラー (n=$n): $out"
    exit 1
  fi
  n=$(P "SELECT count(*) FROM orders;")
  case "$n" in ''|*[!0-9]*) echo "  [中断] 行数を読めなかった: '$n'"; exit 1;; esac
  if [ "$n" -le "$before" ]; then
    echo "  [中断] 倍増が実際には効いていない — ${before} 行のままである(エラーなしに止まった)。"
    exit 1
  fi
done
excess=$((n - ROWS))
if [ "$excess" -gt 0 ]; then
  P "DELETE FROM orders WHERE id IN (SELECT id FROM orders ORDER BY id DESC LIMIT $excess);" >/dev/null
fi
actual=$(P "SELECT count(*) FROM orders;")
echo "  ロード完了: ${actual} 行"

wait_replica_caught_up "replica1" R1
for i in 1 2 3 4 5 6 7 8 9 10; do
  rep1=$(R1 "SELECT count(*) FROM orders;" 2>/dev/null)
  [ "$rep1" = "$actual" ] && break
  sleep 1
done
echo "  replica1 のレプリケーション確認: ${rep1:-?} 行"
[ "${rep1:-}" != "$actual" ] && echo "  [警告] primary(${actual})と replica1(${rep1:-?}) の行数が 10 秒後も異なる。"

LAB_DONE=1
echo
echo "完了。実験は ./t-pg-ddl.sh で実行する。"
