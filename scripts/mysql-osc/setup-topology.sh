#!/usr/bin/env bash
# §X-2(本の範囲外) 無停止スキーマ変更 — トポロジー準備。
#
# 1 primary + 2 replica(正常 1 / 遅延 1)を Docker コンテナで起動し、レプリケーションを張る。
# なぜコンテナか — ネイティブの複数 mysqld(mysqld_multi)よりリセットが簡単である。
# 「replica2 を完全に消して作り直す」がコンテナ再作成の 1 行で済む。
#
# なぜ replica が 2 つか — gh-ost の「replica lag を超えたらスロットル」を測るには**対照群**が
# 必要である。replica1(正常)だけだと、gh-ost が止まったときにそれがスロットルのせいなのか
# 単に遅いだけなのか区別できない。replica2 を SOURCE_DELAY でわざと遅らせて、
# 「replica1 では止まらないが、replica2 の lag が大きいと初めてスロットル」を対照する。
#
# レプリケーションは GTID ではなく file+pos で張る — GTID_MODE=ON は 2 台のサーバーを一緒に再起動
# しなければならずトポロジーが複雑になるうえ、gh-ost はどちらでも動作する(公式ドキュメントに
# GTID 要件なし)。単純な方を使う。
#
# 使い方:
#   ./setup-topology.sh                 # デフォルト: 1,000 万行
#   ROWS=1000000 ./setup-topology.sh    # 高速な反復用 — 100 万行
#   REPLICA_DELAY=30 ./setup-topology.sh  # replica2 の遅延秒数 (デフォルト 30)
#   FORCE=1 ./setup-topology.sh         # 既に起動していても消して作り直す
#   INNODB_BUFFER_POOL=4G ./setup-topology.sh  # バッファプールサイズ (デフォルト 512M — サンドボックス基準)
#   FSYNC_MODE=fast ./setup-topology.sh        # コミットごとの fsync を切る (実験専用、デフォルト durable)
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

ROWS="${ROWS:-10000000}"
REPLICA_DELAY="${REPLICA_DELAY:-30}"
SC="${SC:-/tmp/mysql-osc-scratch}"
# ⚠️ この値はもともとメモリ制限のあるサンドボックス VM 基準で決められた — ホスト RAM と
# 無関係にハードコードされていた。良いハードウェア(実測: 5900X/128GB/NVMe)でも 10M 行の
# バックフィルがサンドボックスより 9 倍遅く出た事例があったが、バッファプールが小さいとディスクが
# いくら速くても「不必要に頻繁に叩く」非効率は隠せない。ホスト RAM に
# 合わせて増やして測り直せ — 例: `INNODB_BUFFER_POOL=4G ./setup-topology.sh`。
INNODB_BUFFER_POOL="${INNODB_BUFFER_POOL:-512M}"

# ⚠️ バッファプールを 16G まで上げてもスループットが伸びない事例が実測された — モニタリング
# (monitor.sh)で見ると、バッファプールのヒット率 100%・使用量 10%(余っている)なのにスループットが
# fsync/秒とほぼ 1:1 で連動していた。MySQL のデフォルト値(`sync_binlog=1`,
# `innodb_flush_log_at_trx_commit=1`)は**コミットごとの fsync** を強制する — ディスク
# 帯域ではなく fsync 1 回のレイテンシが上限を作る。**実験用に限り**(クラッシュ
# 時に直近のコミットを失う可能性あり — 本番で使わないこと)この 2 つを切って測り、fsync が本当に
# ボトルネックかを確認する: `FSYNC_MODE=fast ./setup-topology.sh`。
FSYNC_MODE="${FSYNC_MODE:-durable}"
if [ "$FSYNC_MODE" = "fast" ]; then
  FSYNC_CNF="sync_binlog=0
innodb_flush_log_at_trx_commit=2"
  echo "  [注意] FSYNC_MODE=fast — コミットごとの fsync をしない。実験専用、本番設定ではない。"
else
  FSYNC_CNF="sync_binlog=1
innodb_flush_log_at_trx_commit=1"
fi

. ./_docker-trap.inc

existing=$(osc_container_count)
if [ "${existing:-0}" -ge 3 ] && [ "${FORCE:-0}" != "1" ]; then
  # ⚠️ ここで数えているのは `docker ps -a`(停止中のものも含む)である — コンテナが
  # 「ある」と「起動して動いている」は別の状態である(実測: コンテナはあるが停止していて、
  # 直後の P() が "container ... is not running" エラーを出した)。再利用する
  # 前に停止していれば先に起動する — `docker start` は既に動いていれば単なる no-op である。
  echo "  既に ${existing} 個ある — 停止していれば起動してそのまま使う(FORCE=1 で作り直せる)。"
  docker start osc-primary osc-replica1 osc-replica2 >/dev/null 2>&1
  # ⚠️★事故の実測★ — ここで wait が失敗すると「中断」とみなされて trap(on_abort)が
  # 走り、osc_cleanup() が**既にあった 10M 行のデータを丸ごと消した**(docker
  # rm -fv、ボリュームまで)。10M 行の InnoDB が停止後に再起動すると、復旧(redo log
  # replay)に wait_container_ready() のデフォルト待機(最大 80 秒)より長くかかることが
  # あり、それは「失敗」ではなく「遅い成功」なのに cleanup が発動した。
  # 再利用経路では**遅くてもデータを消してはいけない** — 先に trap を外し、
  # 案内だけして抜ける(コンテナをそのまま残し、人が `docker logs osc-primary`
  # で確認したり、数秒後にこのスクリプトを再実行したりできるようにする)。
  if ! wait_container_ready osc-primary; then
    trap - EXIT INT TERM
    echo "  [中断] 10M 行の InnoDB 復旧が遅いのかもしれない — データはそのまま残した(消していない)。"
    echo "         docker logs osc-primary で進行状況を確認し、もう少し待ってからこのスクリプトを再実行せよ。"
    exit 1
  fi
  cnt=$(P "SELECT count(*) FROM osctest.orders" 2>/dev/null | tail -1)
  echo "  osctest.orders 行数: ${cnt:-?}"
  LAB_DONE=1
  exit 0
fi
osc_cleanup

# ⚠️ docker run は `-v ホストパス:コンテナパス` で**ホスト側のパスがまだ
# 無ければディレクトリとして自動作成**する。以前の実行が途中で切れるなどして、この
# .cnf ファイル群がまだ書かれないまま `docker run` が先に実行されたことがあると、
# 次の実行で `cat > "$SC/my-primary.cnf"` が "Is a directory" で止まる
# (実測: これで 3 ファイルとも失敗し、その結果カスタム設定[mysql-native-
# password=ON を含む]がコンテナにまったく入らず、"Plugin 'mysql_native_
# password' is not loaded" でレプリケーションの配線まで次々と失敗した — 症状は
# 2 つだったが原因は 1 つだった)。毎回書き直す前に消す。
rm -rf "$SC/my-primary.cnf" "$SC/my-replica1.cnf" "$SC/my-replica2.cnf"
mkdir -p "$SC"
cat > "$SC/my-primary.cnf" <<EOF
[mysqld]
server-id=1
log-bin=mysql-bin
binlog_format=ROW
binlog_row_image=FULL
mysql-native-password=ON
innodb_buffer_pool_size=$INNODB_BUFFER_POOL
$FSYNC_CNF
EOF
cat > "$SC/my-replica1.cnf" <<EOF
[mysqld]
server-id=2
log-bin=mysql-bin
binlog_format=ROW
read_only=ON
log-replica-updates=ON
mysql-native-password=ON
innodb_buffer_pool_size=$INNODB_BUFFER_POOL
$FSYNC_CNF
EOF
cat > "$SC/my-replica2.cnf" <<EOF
[mysqld]
server-id=3
log-bin=mysql-bin
binlog_format=ROW
read_only=ON
log-replica-updates=ON
mysql-native-password=ON
innodb_buffer_pool_size=$INNODB_BUFFER_POOL
$FSYNC_CNF
EOF

echo "── コンテナ 3 個を起動 ──"
docker network create "$OSC_NET" >/dev/null
# ⚠️ ポートを公開する(-p)。t-online-ddl.sh の背景負荷(ホストの mysql クライアント)と
# gh-ost(ホストで動くバイナリ) はコンテナの**ブリッジ IP に直接**接続する必要があるが、
# これは Linux の Docker ホストでしか通らず、Docker Desktop(macOS/Windows) ではホストが
# ブリッジネットワーク IP へルーティングできない(実測: 別のマシンですべて "0 writes/s" で
# 静かに止まった — MYSQL_P の `2>/dev/null` が本当の原因[接続失敗]を飲み込み、症状だけが
# 見えた)。ポートを公開して 127.0.0.1 で接続すればプラットフォームに関係なく動作する。
docker run -d --name osc-primary  --network "$OSC_NET" -p 127.0.0.1:3307:3306 -v "$SC/my-primary.cnf:/etc/mysql/conf.d/custom.cnf"  -e MYSQL_ROOT_PASSWORD="$MYROOT_PW" mysql:8.4 >/dev/null
docker run -d --name osc-replica1 --network "$OSC_NET" -p 127.0.0.1:3308:3306 -v "$SC/my-replica1.cnf:/etc/mysql/conf.d/custom.cnf" -e MYSQL_ROOT_PASSWORD="$MYROOT_PW" mysql:8.4 >/dev/null
docker run -d --name osc-replica2 --network "$OSC_NET" -p 127.0.0.1:3309:3306 -v "$SC/my-replica2.cnf:/etc/mysql/conf.d/custom.cnf" -e MYSQL_ROOT_PASSWORD="$MYROOT_PW" mysql:8.4 >/dev/null

for c in osc-primary osc-replica1 osc-replica2; do
  wait_container_ready "$c" || exit 1
  echo "  $c ready"
done

echo
echo "── レプリケーション配線 ──"
P "ALTER USER 'root'@'%' IDENTIFIED WITH mysql_native_password BY '$MYROOT_PW';
   CREATE USER IF NOT EXISTS 'repl'@'%' IDENTIFIED WITH mysql_native_password BY 'replpass';
   GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%';
   CREATE USER IF NOT EXISTS 'ghost'@'%' IDENTIFIED WITH mysql_native_password BY 'ghostpass';
   GRANT ALL ON osctest.* TO 'ghost'@'%';
   GRANT SUPER, REPLICATION SLAVE, REPLICATION CLIENT, PROCESS ON *.* TO 'ghost'@'%';
   GRANT SELECT ON performance_schema.* TO 'ghost'@'%';
   FLUSH PRIVILEGES;" >/dev/null

# ⚠️ gh-ost は --throttle-control-replicas で各 replica に*直接*接続して lag を
# 確認する — これはレプリケーションで伝播するデータではなく、replica 自身のローカルアカウントが
# 必要だという意味である。上の CREATE USER/GRANT は primary の binlog に記録されるが、
# その直後に読むまさに今の位置から replica がレプリケーションを始めるので(ファイル+ポジションを
# 「現在」の値で取る)**この GRANT より後の binlog しか受け取らない — つまり ghost ユーザーは
# replica に永遠に作られない**(実測: throttle-control-replicas の接続が
# "Access denied for user 'ghost'" で止まった)。レプリケーションに頼らず、各 replica に
# 直接作る。
# ⚠️ 最初は performance_schema だけを追加で付与した。gh-ost は replica でも自分が作った
# ゴースト/チェンジログテーブル(osctest._orders_ghc)を直接 SELECT して lag を
# 測るので osctest.* も必要である(実測: "SELECT command denied ... for table
# '_orders_ghc'" でずっと throttled 状態に閉じ込められ、対照群すら終わらなかった)。
for GR in R1 R2; do
  $GR "CREATE USER IF NOT EXISTS 'ghost'@'%' IDENTIFIED WITH mysql_native_password BY 'ghostpass';
       GRANT ALL ON osctest.* TO 'ghost'@'%';
       GRANT SUPER, REPLICATION SLAVE, REPLICATION CLIENT, PROCESS ON *.* TO 'ghost'@'%';
       GRANT SELECT ON performance_schema.* TO 'ghost'@'%';
       FLUSH PRIVILEGES;" >/dev/null
done

PRIMARY_IP=$(osc_ip osc-primary)
# ⚠️ すぐ上の ALTER USER/FLUSH PRIVILEGES の直後に新しい接続を張ると、ときどき一時的に
# 失敗する(実測: この箇所で LOGFILE/LOGPOS が空のまま進み、レプリケーションが永遠に
# つながらなかった — エラーメッセージもなく、単に空文字列で)。結果を検証し、空なら
# リトライする — 空の値をそのまま CHANGE REPLICATION SOURCE に渡さない。
read_binlog_pos() {
  local i out
  for i in 1 2 3 4 5; do
    out=$(P "SHOW BINARY LOG STATUS\G")
    LOGFILE=$(echo "$out" | awk -F': ' '/^ *File:/{print $2}')
    LOGPOS=$(echo "$out" | awk -F': ' '/^ *Position:/{print $2}')
    [ -n "$LOGFILE" ] && [ -n "$LOGPOS" ] && return 0
    sleep 1
  done
  echo "  [中断] SHOW BINARY LOG STATUS を 5 回リトライしても読めなかった。元の出力:"
  echo "$out" | sed 's/^/    /'
  return 1
}
read_binlog_pos || exit 1
echo "  primary IP=$PRIMARY_IP  binlog=$LOGFILE:$LOGPOS"

R1OUT=$(R1 "ALTER USER 'root'@'%' IDENTIFIED WITH mysql_native_password BY '$MYROOT_PW';
    CHANGE REPLICATION SOURCE TO SOURCE_HOST='$PRIMARY_IP', SOURCE_PORT=3306,
      SOURCE_USER='repl', SOURCE_PASSWORD='replpass',
      SOURCE_LOG_FILE='$LOGFILE', SOURCE_LOG_POS=$LOGPOS, SOURCE_AUTO_POSITION=0;
    START REPLICA;")
[ -n "$R1OUT" ] && echo "  replica1 配線の応答: $R1OUT"
R2OUT=$(R2 "ALTER USER 'root'@'%' IDENTIFIED WITH mysql_native_password BY '$MYROOT_PW';
    CHANGE REPLICATION SOURCE TO SOURCE_HOST='$PRIMARY_IP', SOURCE_PORT=3306,
      SOURCE_USER='repl', SOURCE_PASSWORD='replpass',
      SOURCE_LOG_FILE='$LOGFILE', SOURCE_LOG_POS=$LOGPOS, SOURCE_AUTO_POSITION=0;
    CHANGE REPLICATION SOURCE TO SOURCE_DELAY=$REPLICA_DELAY;
    START REPLICA;")
[ -n "$R2OUT" ] && echo "  replica2 配線の応答: $R2OUT"

wait_replica_caught_up "replica1(正常)" R1 || { echo "  [中断] レプリケーションがつながらなければ残りはすべて無意味である。"; exit 1; }
# replica2 はわざと遅延させたので「追いつき」を待たない — IO/SQL スレッドが
# 回っているかだけを見る。Seconds_Behind_Source がしばらく non-zero なのは**意図した状態**である。
r2st=$(R2 "SHOW REPLICA STATUS\G")
echo "  replica2(遅延 ${REPLICA_DELAY}s): IO=$(echo "$r2st" | awk -F': ' '/Replica_IO_Running:/{print $2}') SQL=$(echo "$r2st" | awk -F': ' '/Replica_SQL_Running:/{print $2}')"

echo
echo "── テストテーブル準備 (${ROWS} 行) ──"
# 金額カラムを 1 つ INT にしておき、これがこの実習全体で BIGINT に広げる対象である。
# cust_id は背景書き込み負荷が叩く対象(ホットスポットではない — 広く分布)。
P "DROP DATABASE IF EXISTS osctest; CREATE DATABASE osctest;
   CREATE TABLE osctest.orders (
     id BIGINT PRIMARY KEY AUTO_INCREMENT,
     cust_id INT NOT NULL,
     amount INT NOT NULL,
     created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
   ) ENGINE=InnoDB;"

# 1 行から倍々に増やして ROWS に近づける — 外部のデータ生成器なしで最も速い。
# ⚠️ 最初は各倍増を確認せずに信じて n を倍にしていた。1 回の倍増が黙って
# 失敗しても(この環境で実際に一度そうなった — 理由は突き止められなかったが、docker exec で
# 毎回新しい接続を開く中での一時的な問題と見られる) n はそのまま進んでしまい、
# ループは「全部終わった」と信じて終了した。その結果 200,000 行を要求したのに 131,072 行で
# **エラー 1 つなく**止まった。今は毎回の倍増の後に実際の行数を測って確認する。
P "INSERT INTO osctest.orders (cust_id, amount) VALUES (1, 100);" >/dev/null
n=1
while [ "$n" -lt "$ROWS" ]; do
  before="$n"
  out=$(P "INSERT INTO osctest.orders (cust_id, amount)
       SELECT FLOOR(RAND()*1000000)+1, FLOOR(RAND()*100000)+1 FROM osctest.orders;")
  if echo "$out" | grep -qi "ERROR"; then
    echo "  [中断] 倍増中の SQL エラー (n=$n): $out"
    exit 1
  fi
  n=$(P "SELECT count(*) FROM osctest.orders" | tail -1)
  case "$n" in ''|*[!0-9]*) echo "  [中断] 行数を読めなかった: '$n'"; exit 1;; esac
  if [ "$n" -le "$before" ]; then
    echo "  [中断] 倍増が実際には効いていない — ${before} 行のままである(エラーなしに止まった)。"
    echo "         docker logs osc-primary で確認せよ。"
    exit 1
  fi
done
# ちょうど ROWS に合わせる(倍々に増やすとはみ出す)。
# ⚠️ 最初は "WHERE id > $ROWS" で削っていた。INSERT...SELECT の自己参照倍増は
# innodb_autoinc_lock_mode(デフォルト 2、interleaved)では id を行数分だけ連続して
# 振らず、大きく飛ばす(実測: 262,144 行なのに id<=200000 の行は 131,072 個しかなかった
# — ほぼ半分が id 値基準では「200000 超え」扱いになった)。id 値ではなく
# **行数**基準で削らなければならない — ORDER BY ... LIMIT による削除を使う。
excess=$((n - ROWS))
if [ "$excess" -gt 0 ]; then
  P "DELETE FROM osctest.orders ORDER BY id DESC LIMIT $excess;" >/dev/null
fi
actual=$(P "SELECT count(*) FROM osctest.orders" | tail -1)
echo "  ロード完了: ${actual} 行"

wait_replica_caught_up "replica1" R1
# ⚠️ `Seconds_Behind_Source=0` は秒単位のタイムスタンプ比較なので、「追いついた」と言っても
# 直前のトランザクション(この DELETE)がまだ適用されていない瞬間がありうる(実測: IO/SQL=Yes,
# lag=0 なのに直後に読んだ行数がトリミング前の値のままだった — 数秒後には合っていた)。
# 行数を直接比較してリトライする — 間接的なシグナル(lag)ではなく実際の状態で確認する。
for i in 1 2 3 4 5 6 7 8 9 10; do
  rep1=$(R1 "SELECT count(*) FROM osctest.orders" | tail -1)
  [ "$rep1" = "$actual" ] && break
  sleep 1
done
echo "  replica1 のレプリケーション確認: ${rep1} 行"
[ "$rep1" != "$actual" ] && echo "  [警告] primary(${actual})と replica1(${rep1}) の行数が 10 秒後も異なる。"

LAB_DONE=1
echo
echo "完了。実験は ./t-online-ddl.sh で実行する。"
