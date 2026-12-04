# scripts/mysql-osc 共通 — コンテナ接続ヘルパー。
#
# docker exec で接続する(ホストに mysql クライアントが無くてもよい — コンテナ内の
# mysql クライアントを使う)。パスワード警告はノイズなので除外する。
set -uo pipefail

MYROOT_PW="${MYROOT_PW:-root}"

P()  { docker exec osc-primary  mysql -uroot -p"$MYROOT_PW" -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }
R1() { docker exec osc-replica1 mysql -uroot -p"$MYROOT_PW" -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }
R2() { docker exec osc-replica2 mysql -uroot -p"$MYROOT_PW" -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }

# ⚠️ ここには `.Networks.osc-net.IPAddress` と書いていた。Go テンプレートは `-` を減算として
# パースする — `osc` 引く `net` になって "bad character" エラーを出し、IP が空文字列で
# 出てくる。すると CHANGE REPLICATION SOURCE TO SOURCE_HOST='' が静かに失敗し、
# レプリケーションが永遠につながらない。**ネットワーク/コンテナ名にハイフンがあるなら index 関数を
# 使わなければならない** — 実測: このバグで最初に動かした setup-topology.sh が「レプリケーションが 60 秒以内に
# 追いつかなかった」警告を出して静かに通り過ぎた(エラーではなく警告だったのでより危険だった)。
osc_ip() { docker inspect -f '{{(index .NetworkSettings.Networks "'"$OSC_NET"'").IPAddress}}' "$1"; }

# "ready for connections" が 2 回出て初めて MySQL 8 エントリポイントの初期化(一時サーバー
# → 設定適用 → 再起動)が完全に終わったことになる。1 回だけ見て接続するとパスワードが
# まだ設定されていない状態なので、"Access denied" が**タイミングの問題なのに認証失敗に見える**
# (この実習の準備中に実際に 2 回経験した)。
# "ready for connections" がログに 2 回出ることと「実際に接続できる」ことは別の
# 問題である — エントリポイントがソケットファイルを移動する(mv)一瞬と重なると、ログには既に
# 出ているのに接続は ERROR 2002(ソケットなし)で失敗する(実測: この箇所で実際に
# 経験した — replica2 だけ、断続的に)。ログの文言ではなく**本物の SELECT 1 が
# 成功すること**を待つ。
wait_container_ready() {
  local c="$1" i
  for i in $(seq 1 60); do
    [ "$(docker logs "$c" 2>&1 | grep -c 'ready for connections')" -ge 2 ] && break
    sleep 1
  done
  # ⚠️ 上の「2 回」条件は**初回の初期化**(一時サーバー → 再起動)にだけ当てはまる —
  # 既に初期化されたデータディレクトリを `docker start` で再起動するときはその手順を
  # 踏まず mysqld を 1 回だけ起動するので、"ready for connections" は 1 回しか
  # 出ない。すると上のループは条件を満たせないまま 60 秒をまるごと使って抜けてくる
  # — つまり再起動シナリオでは既に 60 秒空回りした後でやっと下のリトライが
  # 始まる。10M 行の InnoDB 復旧(redo log replay)がそれ以上かかるケースが
  # 実測で出た(再利用経路で 80 秒を使い切った後に失敗) — リトライ回数を
  # 多めに増やす(最大 4 分追加)。
  for i in $(seq 1 240); do
    docker exec "$c" mysql -uroot -p"$MYROOT_PW" -e "SELECT 1" >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "  [中断] $c はログ上 ready なのに、4 分以内に実際の接続ができない — docker logs $c で確認せよ。" >&2
  return 1
}

# レプリケーションが**実際に**追いついたか — IO/SQL スレッドの状態だけを見て「レプリケーションされている」と言ってはいけない。
# 両スレッドが Yes で、Seconds_Behind_Source が数値(NULL ではない)でなければならない。
wait_replica_caught_up() {
  local who="$1" fn="$2" i st io sql lag
  for i in $(seq 1 60); do
    st=$("$fn" "SHOW REPLICA STATUS\G" 2>/dev/null)
    io=$(echo "$st" | awk -F': ' '/Replica_IO_Running:/{print $2}')
    sql=$(echo "$st" | awk -F': ' '/Replica_SQL_Running:/{print $2}')
    lag=$(echo "$st" | awk -F': ' '/Seconds_Behind_Source:/{print $2}')
    if [ "$io" = "Yes" ] && [ "$sql" = "Yes" ] && [ "${lag:-NULL}" = "0" ]; then
      return 0
    fi
    sleep 1
  done
  echo "  [警告] $who のレプリケーションが 60 秒以内に追いつかなかった(IO=$io SQL=$sql lag=$lag)。" >&2
  return 1
}
