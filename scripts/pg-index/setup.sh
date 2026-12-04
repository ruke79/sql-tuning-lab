#!/usr/bin/env bash
# §X-5(本の範囲外) オンラインインデックス作成 — PostgreSQL 側のトポロジー準備。単一コンテナ
# (レプリケーション不要 — インデックス作成のブロッキングそのものを見る実験なので、対照群 replica は
# 要らない)。
#
# 使い方:
#   ./setup.sh                      # デフォルト: 1,000 万行
#   ROWS=1000000 ./setup.sh         # 高速な反復用
#   FORCE=1 ./setup.sh              # 既に起動していても消して作り直す
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

ROWS="${ROWS:-10000000}"

. ./_docker-trap.inc

existing=$(idx_container_count)
if [ "${existing:-0}" -ge 1 ] && [ "${FORCE:-0}" != "1" ]; then
  # ⚠️「ある」(docker ps -a)と「起動して動いている」は別の状態である — 起動してから使う。
  echo "  既にある — 停止していれば起動してそのまま使う(FORCE=1 で作り直せる)。"
  docker start idx-pg >/dev/null 2>&1
  # ⚠️★事故の実測(mysql-osc にて)★ — wait の失敗を trap が「中断」として処理すると
  # **既にあったデータを消してしまう**。再利用経路では消してはいけない。
  if ! wait_container_ready idx-pg; then
    trap - EXIT INT TERM
    echo "  [中断] 復旧が遅いのかもしれない — データはそのまま残した(消していない)。"
    echo "         docker logs idx-pg で確認し、もう少し待ってから再実行せよ。"
    exit 1
  fi
  cnt=$(P "SELECT count(*) FROM orders;" 2>/dev/null)
  echo "  orders 行数: ${cnt:-?}"
  LAB_DONE=1
  exit 0
fi
idx_cleanup

echo "── コンテナ起動 ──"
docker run -d --name idx-pg -p 127.0.0.1:5436:5432 -e POSTGRES_HOST_AUTH_METHOD=trust postgres:16 >/dev/null
wait_container_ready idx-pg
echo "  idx-pg ready"

PD "CREATE DATABASE idxtest;" >/dev/null 2>&1
P "ALTER USER postgres PASSWORD '$PGPASS';" >/dev/null

echo
echo "── テストテーブル準備 (${ROWS} 行、amount にはインデックスなし) ──"
P "CREATE TABLE orders (
     id BIGINT PRIMARY KEY,
     cust_id INT NOT NULL,
     amount NUMERIC(12,2) NOT NULL DEFAULT 0
   );"

# pg-osc/setup-topology.sh と同じ倍増+行数基準トリムのパターン(§X-3 参照)。
P "INSERT INTO orders VALUES (1, 1, 1.00);" >/dev/null
n=1
while [ "$n" -lt "$ROWS" ]; do
  before="$n"
  out=$(P "INSERT INTO orders SELECT id + (SELECT max(id) FROM orders), (cust_id+1)%1000000, amount FROM orders;")
  if echo "$out" | grep -qi "ERROR"; then
    echo "  [中断] 倍増中の SQL エラー (n=$n): $out"; exit 1
  fi
  n=$(P "SELECT count(*) FROM orders;")
  case "$n" in ''|*[!0-9]*) echo "  [中断] 行数を読めなかった: '$n'"; exit 1;; esac
  if [ "$n" -le "$before" ]; then
    echo "  [中断] 倍増が実際には効いていない — ${before} 行のままである。"; exit 1
  fi
done
excess=$((n - ROWS))
if [ "$excess" -gt 0 ]; then
  P "DELETE FROM orders WHERE id IN (SELECT id FROM orders ORDER BY id DESC LIMIT $excess);" >/dev/null
fi
actual=$(P "SELECT count(*) FROM orders;")
echo "  ロード完了: ${actual} 行"
P "ALTER TABLE orders SET (autovacuum_enabled=false); VACUUM ANALYZE orders; ALTER TABLE orders RESET (autovacuum_enabled);" >/dev/null 2>&1

LAB_DONE=1
echo
echo "完了。実験は ./t-pg-index.sh で実行する。"
