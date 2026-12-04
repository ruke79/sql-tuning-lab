#!/usr/bin/env bash
# §X-5(本の範囲外) オンラインインデックス作成 — MySQL 側のトポロジー準備。
#
# レプリケーションは要らない(§X-2/§9 の gh-ost スロットルと違い、インデックス作成のブロッキングそのものを
# 見るものなので対照群 replica は要らない) — 単一コンテナで十分である。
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
  # ⚠️「ある」(docker ps -a)と「起動して動いている」は別の状態である(mysql-osc/pg-osc で
  # 実測で経験した — 停止しているのにすぐクエリして "is not running" エラー) — 起動してから使う。
  echo "  既にある — 停止していれば起動してそのまま使う(FORCE=1 で作り直せる)。"
  docker start idx-mysql >/dev/null 2>&1
  # ⚠️★事故の実測(mysql-osc にて)★ — wait の失敗を trap が「中断」として処理すると
  # **既にあったデータを消してしまう**。再利用経路では消してはいけない。
  if ! wait_container_ready idx-mysql; then
    trap - EXIT INT TERM
    echo "  [中断] 復旧が遅いのかもしれない — データはそのまま残した(消していない)。"
    echo "         docker logs idx-mysql で確認し、もう少し待ってから再実行せよ。"
    exit 1
  fi
  cnt=$(P "SELECT count(*) FROM idxtest.orders" 2>/dev/null | tail -1)
  echo "  idxtest.orders 行数: ${cnt:-?}"
  LAB_DONE=1
  exit 0
fi
idx_cleanup

echo "── コンテナ起動 ──"
docker run -d --name idx-mysql -p 127.0.0.1:3310:3306 -e MYSQL_ROOT_PASSWORD="$MYROOT_PW" mysql:8.4 >/dev/null
wait_container_ready idx-mysql
echo "  idx-mysql ready"

P "ALTER USER 'root'@'%' IDENTIFIED WITH mysql_native_password BY '$MYROOT_PW'; FLUSH PRIVILEGES;" >/dev/null

echo
echo "── テストテーブル準備 (${ROWS} 行、amount にはインデックスなし) ──"
P "DROP DATABASE IF EXISTS idxtest; CREATE DATABASE idxtest;
   CREATE TABLE idxtest.orders (
     id BIGINT PRIMARY KEY AUTO_INCREMENT,
     cust_id INT NOT NULL,
     amount INT NOT NULL,
     created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
   ) ENGINE=InnoDB;"

# mysql-osc/setup-topology.sh と同じ倍増+行数基準トリムのパターン(§9 参照) — id 値
# 基準で削ると AUTO_INCREMENT の interleaved モードのせいでずれる。
P "INSERT INTO idxtest.orders (cust_id, amount) VALUES (1, 100);" >/dev/null
n=1
while [ "$n" -lt "$ROWS" ]; do
  before="$n"
  out=$(P "INSERT INTO idxtest.orders (cust_id, amount)
       SELECT FLOOR(RAND()*1000000)+1, FLOOR(RAND()*100000)+1 FROM idxtest.orders;")
  if echo "$out" | grep -qi "ERROR"; then
    echo "  [中断] 倍増中の SQL エラー (n=$n): $out"; exit 1
  fi
  n=$(P "SELECT count(*) FROM idxtest.orders" | tail -1)
  case "$n" in ''|*[!0-9]*) echo "  [中断] 行数を読めなかった: '$n'"; exit 1;; esac
  if [ "$n" -le "$before" ]; then
    echo "  [中断] 倍増が実際には効いていない — ${before} 行のままである。"; exit 1
  fi
done
excess=$((n - ROWS))
[ "$excess" -gt 0 ] && P "DELETE FROM idxtest.orders ORDER BY id DESC LIMIT $excess;" >/dev/null
actual=$(P "SELECT count(*) FROM idxtest.orders" | tail -1)
echo "  ロード完了: ${actual} 行"

LAB_DONE=1
echo
echo "完了。実験は ./t-online-index.sh で実行する。"
