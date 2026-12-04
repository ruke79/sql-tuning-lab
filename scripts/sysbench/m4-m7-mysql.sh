#!/usr/bin/env bash
# §M-4 / M-6 / M-7 の **MySQL/InnoDB 版** — 同じ三つの問いを別のエンジンで。
#
# pgbench ですでに測ったもの(§4 "M-4 / M-6 / M-7" の項目):
#   M-4 4コアの機械で膝がコア数(4)と同じ位置だった。4→8 で TPS が減り遅延だけ 2倍。
#       **ただし「膝 = コア数」は一般則ではない** — このスクリプトで 32コアで測ると
#       512(コアの 16倍)だった。膝は「一つのトランザクションが CPU を握っている割合」が決める。
#   M-6 コミットごとに WAL をフラッシュする代償が 2.2倍(synchronous_commit on/off)。
#   M-7 redo 領域を減らすと TPS は 12% 減るが **max が 54倍**(69ms → 3,746ms) に跳ねた。
#
# このスクリプトは同じ問いを InnoDB に投げる。エンジンが違えば答えも違うのか。
# 特に M-6 は構造から違う — **PostgreSQL はコミット時にフラッシュするものが一つ(WAL)だが
# MySQL は二つ(redo + binlog)だ。** だから 2×2 で測る。
#
#   ① M-4  スレッド sweep — 膝はどこか
#   ② M-6  耐久性ノブ 2×2 — innodb_flush_log_at_trx_commit × sync_binlog
#   ③ M-7  redo 容量の圧力 — innodb_redo_log_capacity を減らすと max が跳ねるか
#
# **比較時の注意:** sysbench の oltp_read_write は一トランザクションが 14文(読み 10 + 書き 4)で
# pgbench の tpcb-like は 5文だ。**絶対 TPS を並べてはいけない。**
# 比較できるのは膝の**位置**とノブの**倍率**だ。
#
# 使い方:
#   ./m4-m7-mysql.sh              # 全部 (約 6分)
#   ONLY=1 ./m4-m7-mysql.sh       # 膝 sweep のみ
#   SECS=20 ./m4-m7-mysql.sh      # 条件あたりの時間(デフォルト 10秒)
#   TABLES=8 TSIZE=200000 ./m4-m7-mysql.sh
#   THREADS="1 2 4 8 16 32 64 128 256" ./m4-m7-mysql.sh   # ①のスレッドリスト
#     — コアが多いとデフォルトのリスト(…64)では**膝に届かない。** スイープの最後の
#       欄で最大 TPS が出ると、スクリプトがそう伝えて次のリストを提案する。
#
# 前提条件: sysbench バイナリ、MySQL 接続。データがなければ作る(sysbench_lab DB)。
# 耐久性設定は**グローバル**に触れるので、最後に元の値に戻す。
set -uo pipefail

SECS="${SECS:-10}"
TABLES="${TABLES:-4}"
TSIZE="${TSIZE:-100000}"
# ①のスレッドリスト。以前はループに `for th in 1 2 4 8 16 32 64` と**決め打ち**されていた。
# THREADS=... を前に付けても黙って無視され、表は 64 までしか出ないまま正常に見えた。
# (同じ類のことを t9-queue-tuning でも経験した — あちらは位置引数なのに環境変数で渡した。)
THREADS="${THREADS:-1 2 4 8 16 32 64}"
case "$THREADS" in
  *[!0-9\ ]*) echo "  [中断] THREADS は空白区切りの正の整数でなければならない: '$THREADS'"; exit 1;;
esac
[ -z "${THREADS// /}" ] && { echo "  [中断] THREADS が空だ。"; exit 1; }
ONLY="${ONLY:-123}"
MYHOST="${MYSQL_HOST:-127.0.0.1}"
MYPORT="${MYSQL_PORT:-3306}"
MYUSER="${MYSQL_USER:-tuner}"
MYPASS="${MYSQL_PASS:-tuner}"
DB="${MYSQL_DB:-sysbench_lab}"

want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
MYCON="${MYSQL_CONTAINER:-tuninglab-mysql}"

# ホストにクライアントがなければコンテナ内のものを使う。(sysbench 自体はホストのバイナリで
# TCP で接続するのでこの分岐とは無関係だ — ここで分かれるのは設定を読み書きする SQL 呼び出しだけだ。)
# docker 経路に -t を付けると出力に CR が混じって数値比較がエラーなしでずれる — -i だけ。
if command -v mysql >/dev/null 2>&1; then
  mycli() { mysql -h "$MYHOST" -P "$MYPORT" -u "$MYUSER" -p"$MYPASS" "$@"; }
elif command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$MYCON"; then
  mycli() { docker exec -i "$MYCON" mysql -u "$MYUSER" -p"$MYPASS" "$@"; }
else
  echo "  mysql クライアントも $MYCON コンテナもありません。どちらか一つ:"
  echo "    sudo apt install mysql-client"
  echo "    docker compose -f docker/docker-compose.yml up -d mysql"
  exit 1
fi
my() { mycli -N -B "$@" 2>&1 | grep -v '^mysql: \[Warning\]'; }
q()  { my -e "$1"; }
qx() { local o; o=$(q "$1"); case "$o" in *ERROR*) echo "  [中断] 準備失敗: $1"; echo "  $o"; exit 1;; esac; }

dispw() { local b k; b=$(printf %s "$1" | wc -c); k=$(printf %s "$1" | LC_ALL=C tr -dc '\200-\277' | wc -c)
          echo $(( b - k / 2 )); }
padr()  { local n; n=$(dispw "$1"); printf "%s" "$1"; while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; }
padl()  { local n; n=$(dispw "$1"); while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; printf "%s" "$1"; }

command -v sysbench >/dev/null 2>&1 || {
  echo "sysbench がありません。  apt-get install -y sysbench"; exit 1; }
LUA=""
for c in /usr/share/sysbench/oltp_read_write.lua /usr/local/share/sysbench/oltp_read_write.lua oltp_read_write; do
  [ -f "$c" ] && LUA="$c" && break
done
[ -z "$LUA" ] && LUA=oltp_read_write
LUAW="${LUA/oltp_read_write/oltp_write_only}"
[ -f "$LUAW" ] || LUAW=oltp_write_only
V=$(q "SELECT version()")
case "$V" in *ERROR*|'') echo "MySQL に接続できませんでした: $V"; exit 1;; esac

qx "CREATE DATABASE IF NOT EXISTS $DB"
SB=(sysbench "$LUA" --db-driver=mysql --mysql-host="$MYHOST" --mysql-port="$MYPORT"
    --mysql-user="$MYUSER" --mysql-password="$MYPASS" --mysql-db="$DB"
    --tables="$TABLES" --table-size="$TSIZE" --percentile=99)
N=$(q "SELECT count(*) FROM information_schema.tables WHERE table_schema='$DB' AND table_name LIKE 'sbtest%'")
case "$N" in ''|*[!0-9]*) N=0;; esac
if [ "$N" -lt "$TABLES" ]; then
  echo "sysbench データを作る (${TABLES}テーブル × ${TSIZE}行)"
  "${SB[@]}" prepare >/dev/null 2>&1 || { echo "  prepare 失敗"; exit 1; }
fi

# 耐久性設定の復元用 — 実験が死んでもサーバーを元に戻す。
# これらは**グローバル設定**なので、残ると他の測定を黙って変える(§T-0、restore-lab の教訓)。
F0=$(q "SELECT @@innodb_flush_log_at_trx_commit")
S0=$(q "SELECT @@sync_binlog")
R0=$(q "SELECT @@innodb_redo_log_capacity")
# max_connections もグローバルなので一緒に戻す。①でスレッドがこの値を超えると sysbench が
# そもそも接続できない(error 1040) — デフォルトが 151 なので 256 スレッドから引っかかる。
MC0=$(q "SELECT @@max_connections")
MC_RAISED=0
# max_prepared_stmt_count も同じ種類の壁だ。sysbench は**接続ごとにプリペアドステートメントを複数**
# 確保する(--tables に比例する)が、デフォルトの上限は 16382 だ。max_connections を上げて接続は
# できたのにそこで詰まると `FATAL: mysql_stmt_prepare() failed` が出る — 実測: 512 スレッド。
MPS0=$(q "SELECT @@max_prepared_stmt_count")
MPS_RAISED=0
restore() {
  q "SET GLOBAL innodb_flush_log_at_trx_commit=$F0" >/dev/null 2>&1
  q "SET GLOBAL sync_binlog=$S0" >/dev/null 2>&1
  q "SET GLOBAL innodb_redo_log_capacity=$R0" >/dev/null 2>&1
  [ "$MC_RAISED" = "1" ]  && q "SET GLOBAL max_connections=$MC0" >/dev/null 2>&1
  [ "$MPS_RAISED" = "1" ] && q "SET GLOBAL max_prepared_stmt_count=$MPS0" >/dev/null 2>&1
  return 0
}
trap restore EXIT

# 一回実行 → "tps|avg|p99|max"
#
# ラベルを grep でさらって数字だけ取り出すと**ラベル内の数字に引っかかる** — '99th percentile' の 99 が
# 先に捕まり、p99 の位置に 99 が、max の位置には何も入らなかった(実際にそうなった)。
# フィールド位置で拾う。
# $2 を与えるとその lua で回す(デフォルトは oltp_read_write)。
# **失敗を空値として流さない。** sysbench が接続できないと(例: max_connections 超過)
# tps の位置が空になり、表には '?' が出る。その '?' を 0 と読むと下の判定が
# 「スループットが減った」と言う — **測定の失敗を測定結果として narrate すること**だ。
# 失敗したら理由を RUN1_ERR に入れ、tps の位置を空にしたまま返す。
# 理由は**ファイルに**残す。run1 は $(...) の中で呼ばれるのでサブシェルであり、
# そこで変数に入れても呼び出し側には残らない — このラボですでに経験した落とし穴だ
# (最初の版で実際に「理由:」の行が丸ごと空だった)。
RUN1_ERRF="${TMPDIR:-/tmp}/m4run1err.$$"
run1() {
  local th="$1" lua="${2:-$LUA}" out res
  : > "$RUN1_ERRF"
  out=$(sysbench "$lua" --db-driver=mysql --mysql-host="$MYHOST" --mysql-port="$MYPORT" \
        --mysql-user="$MYUSER" --mysql-password="$MYPASS" --mysql-db="$DB" \
        --tables="$TABLES" --table-size="$TSIZE" --percentile=99 \
        --threads="$th" --time="$SECS" --report-interval=0 run 2>&1)
  res=$(echo "$out" | awk '
    /transactions:/ && /per sec/ { gsub(/[()]/,""); tps=$3 }
    /^[ \t]*avg:/ && !a { a=$2 }
    /^[ \t]*max:/ && !m { m=$2 }
    /99th percentile:/  { p=$NF }
    END { printf "%s|%s|%s|%s", tps, a, p, m }')
  case "$res" in
    # 'unable to connect ... aborting' より 'error 1040: Too many connections' が先だ —
    # 前者は症状で後者が理由だ。直せるほうを見せる。
    #
    # そして**最も嘘くさいメッセージを先に捕まえる。** ディスクリプタが尽きると sysbench は
    #   FATAL: Cannot find benchmark '...oltp_read_write.lua': no such ... file or module
    # を出す。ワーカースレッドごとに lua を開き直すが、その open が EMFILE で失敗したものなので、
    # **ファイルは無事なのに「ない」と言う。** 実測: 1024スレッドで ulimit -n 1088・1400 だと
    # このメッセージが出て、2304 なら消える。そのまま見せるとファイルを探しに行くことになる。
    #
    # 'Worker threads failed to initialize within 30 seconds' は**伸ばせない壁**だ。
    # sysbench 1.0 には --thread-init-timeout のようなオプションがなく 30 がコードに埋め込まれている
    # (`sysbench --help` に timeout 系が一つもなく、バイナリに書式文字列があるだけだ)。
    # だから「上げろ」ではなく**初期化の仕事量を減らせ**が唯一の助言だ。
    "|"*) { if echo "$out" | grep -q "failed to initialize within"; then
              echo "FATAL: ワーカー初期化が 30秒を超えた — sysbench 1.0 にはこの 30秒を伸ばすオプションがない(コード固定)。プリペアドステートメント約 $(( ${PER:-0} * th ))個(スレッドあたり ${PER:-?}個 × ${th})をその間に全部確保しなければならない。TABLES を減らすこと(スレッドあたり 9×tables+1)"
            fi
            if echo "$out" | grep -q "Cannot find benchmark" && [ -f "$lua" ]; then
              echo "FATAL: '$lua' がないと言うがファイルはある — ファイルディスクリプタの枯渇(EMFILE)だ。ulimit -n を上げること"
            fi
            echo "$out" | grep -iE '^(FATAL|ERROR).*error [0-9]+' | head -1
            echo "$out" | grep -iE '^(FATAL|ERROR)' | head -1
            echo "sysbench が結果を出さなかった"; } | grep -m1 . > "$RUN1_ERRF";;
  esac
  echo "$res"
}

BP=$(q "SELECT round(@@innodb_buffer_pool_size/1024/1024)")
echo "§M-4 / M-6 / M-7 の MySQL/InnoDB 版"
echo "  MySQL $V / CPU $(nproc 2>/dev/null || echo '?') / buffer pool ${BP}MB"
echo "  sysbench oltp_read_write, ${TABLES}テーブル × ${TSIZE}行, 条件あたり ${SECS}秒"
# 実際に使うリストを出力する — 以前 THREADS が無視されていたとき、無視されたという事実が
# 出力のどこにもなく、スイープが切れた表が正常に見えた。
want 1 && echo "  ① スレッドスイープ: $THREADS"
echo "  現在の耐久性: flush_log_at_trx_commit=$F0 / sync_binlog=$S0 / redo=$((R0/1024/1024))MB"
echo

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① M-4 待ち行列理論 — 膝はどこか ──"
echo
# **回す前に接続できるかを見る。** sysbench はスレッドごとに接続を一つ開く。
# max_connections(デフォルト 151)を超えると error 1040 でそもそも接続できず、その欄は空行になる。
# 実測: CPU 32 の機械で THREADS=... 256 512 を与えたら 128 まで測り、256・512 は '?' だった。
# 2分を使い切ってからやっと分かることなので、先に測って先に伝える。
# 「直前比の倍率」の二列は**スレッドを倍にした**という前提の上にある。リストが
# 倍々でなければその列は比較可能な値ではないのに、表は同じ見た目なのでそのまま読まれてしまう。
if ! echo "$THREADS" | awk '{ for(i=2;i<=NF;i++) if ($i != $(i-1)*2) exit 1 }'; then
  echo "  [注意] スレッドリストが倍々ではない — 「直前TPS×/遅延×」の二列は**倍々に上げるとき**を"
  echo "  前提にした値なので、このリストでは欄ごとに意味が違う。膝の判定もその分ゆるく読むこと。"
  echo
fi
# 測れない欄は**リストから消す。** 空行を残すと下の判定がそれを 0 と読む。
trim_threads() {   # $1 = 許容最大スレッド数
  local cap="$1" keep="" drop="" th
  for th in $THREADS; do
    if [ "$th" -le "$cap" ]; then keep="$keep $th"; else drop="$drop $th"; fi
  done
  echo "     **測れない欄をリストから外す:${drop:- (なし)}**"
  THREADS="${keep# }"
  [ -z "$THREADS" ] && { echo "  [中断] 残る欄がない。"; exit 1; }
  echo "     今回のスイープ: $THREADS"
}
MAXTH=$(echo "$THREADS" | tr ' ' '\n' | sort -n | tail -1)

# **この壁はサーバーではなくクライアントにある。** sysbench はスレッドごとにソケットを一つ開くが
# そのプロセスのファイルディスクリプタ上限(ulimit -n、Linux デフォルト soft 1024)を超えると
#   FATAL: error 2004: Can't create TCP/IP socket (24)
# が出る — 24 は EMFILE(Too many open files)だ。SQL では直せない。
# bash は soft を hard まで上げられるのでここで上げる。
# (開発コンテナは soft が 20000 なのでこの壁が見えなかった — **自分の環境が寛大だったせいで
#  捕まえられなかった欠陥**だ。だから値を測って伝える。)
FD_S=$(ulimit -Sn 2>/dev/null); FD_H=$(ulimit -Hn 2>/dev/null)
# **スレッドあたり一つでは足りない。** ワーカーはソケット一つの他に lua スクリプトも別に開く。
# 実測(1024スレッド): soft 1088・1400 は失敗し、2304 でその失敗が消えた。
# だから 2倍 + 余裕で取る。最初は MAXTH+64 で取って 1024 でまた引っかかった。
NEEDFD=$(( MAXTH * 2 + 256 ))
if [ "${FD_S:-unlimited}" != "unlimited" ] && [ "${FD_S:-0}" -lt "$NEEDFD" ]; then
  echo "  ulimit -n(soft)=$FD_S なのにこのスイープの最大スレッドは ${MAXTH} だ — ソケットを開けない(error 2004 / errno 24)。"
  if [ "${FD_H:-0}" = "unlimited" ] || [ "${FD_H:-0}" -ge "$NEEDFD" ]; then
    ulimit -n "$NEEDFD" 2>/dev/null
    FD_S=$(ulimit -Sn 2>/dev/null)
  fi
  if [ "${FD_S:-unlimited}" = "unlimited" ] || [ "${FD_S:-0}" -ge "$NEEDFD" ]; then
    echo "  → このプロセスでだけ ${FD_S} に上げた(hard=${FD_H})。シェルを出れば元通りだ。"
  else
    echo "  → hard 上限(${FD_H})が足りず上げられない。これは**サーバーではなくこのシェル**の上限だ:"
    echo "     ulimit -n $NEEDFD   # hard が許せば即座に"
    echo "     または /etc/security/limits.conf で nofile を上げて再ログイン"
    trim_threads "$(( (${FD_S:-256} - 256) / 2 ))"
    MAXTH=$(echo "$THREADS" | tr ' ' '\n' | sort -n | tail -1)
  fi
  echo
fi

# ワーカー一つに接続一つが原則だが、**前の欄の接続が全部閉じる前に次の欄が始まる。**
# 実測: 1024スレッドの欄で Max_used_connections が 1201 まで行った(上限 1200 で詰まった)。
# だから 25% + 50 を上乗せする。このスクリプト自身の mysql 呼び出し分もここに含まれる。
NEED=$(( MAXTH + MAXTH / 4 + 50 ))
if [ "${MC0:-0}" -lt "$NEED" ]; then
  echo "  max_connections=$MC0 なのにこのスイープの最大スレッドは ${MAXTH} だ — このままでは接続できない(error 1040)。"
  q "SET GLOBAL max_connections=$NEED" >/dev/null 2>&1
  MCN=$(q "SELECT @@max_connections")
  if [ "${MCN:-0}" -ge "$NEED" ]; then
    MC_RAISED=1
    echo "  → この実行の間だけ ${MCN} に上げた(終わったら ${MC0} に戻す)。"
  elif [ "${MCN:-0}" -gt "${MC0:-0}" ]; then
    # **上がることは上がったが望んだほどではない。** MySQL は open_files_limit が足りないと
    # max_connections を黙って削って受け入れる。これを「権限不足」と言うと
    # 直しようのない助言になる — 読み直した値がその区別を与える。
    echo "  → サーバーが ${MCN} までしか受け入れなかった(要求 ${NEED})。権限の問題ではなく**サーバーが削った**のだ。"
    echo "     open_files_limit=$(q "SELECT @@open_files_limit") がよくある原因だ —"
    echo "     接続ごとにファイルディスクリプタが必要だ。増やすには mysqld の open_files_limit を上げること(再起動)。"
    MC_RAISED=1
    trim_threads "$(( (MCN - 50) * 4 / 5 ))"
    MAXTH=$(echo "$THREADS" | tr ' ' '\n' | sort -n | tail -1)
  else
    echo "  → 上げられなかった(権限不足かもしれない: SYSTEM_VARIABLES_ADMIN)。"
    echo "     全部測るにはサーバーで先に:  SET GLOBAL max_connections=$NEED;"
    trim_threads "$(( (${MC0:-0} - 50) * 4 / 5 ))"
    MAXTH=$(echo "$THREADS" | tr ' ' '\n' | sort -n | tail -1)
  fi
  echo
fi
# 最初の行を捨てるためのウォームアップを一回。スイープの最初の欄はバッファプールが冷えていて一人だけ遅く出て、
# そうなると「直前比の倍率」列の二行目がとんでもなく大きくなる(実測: SECS=5 で
# 1スレッド 18.77 tps · max 2,007ms → 2スレッドの倍率 12.15x)。倍率で膝を指す表なので
# その一欄が列全体の意味を揺るがす。
#
# そしてこのウォームアップで**スレッド一つがプリペアドステートメントを何個確保するかを測る。** 推定しない —
# --tables によって変わり、間違えると下の上限計算が丸ごと間違う。
WARM_TH=4
run1 "$WARM_TH" >/dev/null 2>&1 &
WARMPID=$!
PSMAX=0
while kill -0 "$WARMPID" 2>/dev/null; do
  PSN=$(q "SHOW GLOBAL STATUS LIKE 'Prepared_stmt_count'" | awk '{print $2}')
  case "${PSN:-}" in ''|*[!0-9]*) ;; *) [ "$PSN" -gt "$PSMAX" ] && PSMAX="$PSN";; esac
  sleep 1
done
wait "$WARMPID" 2>/dev/null
# 実測(--tables=4): 32スレッドで Prepared_stmt_count 1184 → スレッドあたり **37** で、
# それが 9×tables+1 と正確に一致する。標本がスレッドが全部接続する前に取られることがあるので
# **小さく出たらその式を下限として使う** — 少なく見積もると上限を少なく上げてまた死ぬ。
PER=$(( (PSMAX + WARM_TH - 1) / WARM_TH ))
FLOORPS=$(( 9 * TABLES + 1 ))
[ "$PER" -lt "$FLOORPS" ] && PER="$FLOORPS"

NEEDPS=$(( MAXTH * PER * 12 / 10 + 500 ))   # 20% の余裕 — 上げるのは上限にすぎず割り当てではない
if [ "${MPS0:-0}" -lt "$NEEDPS" ]; then
  echo "  max_prepared_stmt_count=$MPS0 なのにこのスイープは最大 ${MAXTH}スレッド × ${PER}個 = 約 $(( MAXTH * PER ))個が必要だ"
  echo "  (スレッドあたり ${PER}個はウォームアップで**測って**得た値だ — tables=${TABLES})。"
  echo "  このままでは接続はできても準備段階で死ぬ(FATAL: mysql_stmt_prepare() failed)。"
  q "SET GLOBAL max_prepared_stmt_count=$NEEDPS" >/dev/null 2>&1
  MPSN=$(q "SELECT @@max_prepared_stmt_count")
  if [ "${MPSN:-0}" -ge "$NEEDPS" ]; then
    MPS_RAISED=1
    echo "  → この実行の間だけ ${MPSN} に上げた(終わったら ${MPS0} に戻す)。"
  else
    echo "  → 上げられなかった。全部測るにはサーバーで先に:  SET GLOBAL max_prepared_stmt_count=$NEEDPS;"
    trim_threads "$(( (${MPS0:-0} - 200) / PER ))"
  fi
  echo
fi

# 表のヘッダーは**事前チェックが全部終わった後に**出力する。前に置くと「…に上げた」のような行が
# 表の中に割り込んで表に見えなくなる。
# 膝は絶対値ではなく**直前比の倍率**で見える — スレッドを倍にしたとき
# スループットがどれだけ付いてきて遅延がどれだけ増えたか。だからその二列を一緒に出す。
# (どの行が膝かはスクリプトが断定しない。ワークロードごとに基準が違う。)
printf "  %s%10s %9s %9s %9s %11s %11s\n" "$(padr スレッド 8)" "$(padl TPS 10)" "$(padl avg 9)" "$(padl p99 9)" "$(padl max 9)" "$(padl "直前TPS×" 11)" "$(padl "直前遅延×" 11)"
printf "  %s\n" "--------------------------------------------------------------------------------"
BEST=0; BESTT=""; PT=""; PA=""; LASTT=""; KNEE=""; FAILED=""; FAILWHY=""; SUCC=""
for th in $THREADS; do
  IFS='|' read -r T A P M <<<"$(run1 "$th")"
  # 失敗した欄は**表にだけ残して計算から外す。** 以前は空値が 0 と読まれ
  # 「スループットが減った」という判定を作った — 測れなかったものを測って減ったと言ったわけだ。
  if [ -z "${T:-}" ]; then
    FAILED="$FAILED $th"
    [ -z "$FAILWHY" ] && FAILWHY=$(cat "$RUN1_ERRF" 2>/dev/null)
    printf "  %s%10s %9s %9s %9s %11s %11s\n" "$(padr "$th" 8)" "測定失敗" "-" "-" "-" "-" "-"
    continue
  fi
  awk -v a="${T:-0}" -v b="$BEST" 'BEGIN{exit !(a>b)}' && { BEST="$T"; BESTT="$th"; }
  # 倍率を**数値で**先に出し、表示はその後だ。以前は "1.44x" という文字列だけを作って
  # 出力して捨てていたので、膝に届いたかをスクリプトが判定できなかった。
  RTn=$(awk -v a="${T:-0}" -v b="${PT:-0}" 'BEGIN{ if(b>0) printf "%.4f", a/b; else printf "0" }')
  RAn=$(awk -v a="${A:-0}" -v b="${PA:-0}" 'BEGIN{ if(b>0) printf "%.4f", a/b; else printf "0" }')
  RT=$(awk -v r="$RTn" 'BEGIN{ if(r>0) printf "%.2fx", r; else printf "-" }')
  RA=$(awk -v r="$RAn" 'BEGIN{ if(r>0) printf "%.2fx", r; else printf "-" }')
  # 膝の向こうの定義 — スループットはほとんど付いてこないのに(1.3倍未満)遅延は大きく増える(1.5倍超)。
  if [ -z "$KNEE" ] && awk -v t="$RTn" -v a="$RAn" 'BEGIN{exit !(t>0 && a>0 && t<1.3 && a>1.5)}'; then
    KNEE="$th"
  fi
  printf "  %s%10s %9s %9s %9s %11s %11s\n" "$(padr "$th" 8)" "${T:-?}" "${A:-?}" "${P:-?}" "${M:-?}" "$RT" "$RA"
  PT="$T"; PA="$A"; LASTT="$th"; SUCC="$SUCC $th"
done
SUCC="${SUCC# }"
rm -f "$RUN1_ERRF"
echo
# 失敗した欄があれば**その事実から**伝える。下の判定は成功した欄までの話だ。
if [ -n "$FAILED" ]; then
  echo "  ⚠️ **測れなかった欄がある:${FAILED}**"
  [ -n "$FAILWHY" ] && echo "     理由: $FAILWHY"
  # 一欄も測れなかったら「どこまでの話」という言い方自体が成り立たない。
  # そのままにしたら「下の判定は ? までの話だ」と出た。
  if [ -n "$LASTT" ]; then
    echo "     下の判定は ${LASTT} までの話だ — 空欄を「スループットが減った」と読んではいけない。"
  else
    echo "     **判定する欄が残らなかった。**"
  fi
  echo
fi
if [ -z "$BESTT" ]; then
  echo "  [中断] 一欄も測れなかった。"
else
echo "  最大 TPS はスレッド ${BESTT} で出た (CPU $(nproc 2>/dev/null || echo '?')個)。"
# スイープの**最後の欄**で最大が出たなら、それは「膝がそこ」ではなく**まだ来ていない**という意味だ。
# その区別をしないと「膝は 64」という結論がスイープの長さから出たものになってしまう。
# 次のリストは**成功した欄に続けて**作る。最初は THREADS の後ろに LASTT の 2・4・8倍を
# そのまま付けたら、失敗した欄が混じったリストで `1 2 4 256 8 16 32` のような順序の乱れた提案が出た。
NEXT=$(awk -v cur="$SUCC" 'BEGIN{
  n=split(cur, a, " "); mx=0
  for(i=1;i<=n;i++){ if(a[i]+0>mx) mx=a[i]+0; s=s (s?" ":"") a[i] }
  for(i=1;i<=3;i++){ mx*=2; s=s" "mx }
  print s }')
if [ -n "$KNEE" ]; then
  echo "  **膝はスレッド ${KNEE} で越えた** — そこでスループット倍率が 1.3 を下回り"
  echo "  遅延倍率が 1.5 を超えた。"
  # 膝が**測った最後の欄**ならその後がない。条件を満たしたのは確かだが、一欄で判定した
  # ものなので次の欄で戻るかもしれない。その違いを伝えておく。
  if [ "$KNEE" = "$LASTT" ]; then
    echo "  ただしその行は**測った最後の欄**だ — 条件は満たしたが一欄だけの根拠だ。"
    echo "  もう一欄測って確認すること:  THREADS=\"$NEXT\" $0"
  fi
elif [ -n "$FAILED" ]; then
  echo "  ⚠️ **測った欄のうち最後(${LASTT})で最大が出た — 膝に届かなかった。**"
  echo "  ところが伸ばせなかった理由はスイープが短いからではなく**上の測定失敗**のせいだ。"
  echo "  まずその理由を直さなければならない — それまではこの表で膝を語れない。"
elif [ "$BESTT" = "$LASTT" ]; then
  echo "  ⚠️ **スイープの最後の欄で最大が出た — 膝に届かなかった。**"
  echo "  この表では「膝は ${LASTT}」とは言えない。それは測定ではなく**スイープの長さ**だ。"
  echo "  さらに伸ばして測り直すこと:  THREADS=\"$NEXT\" $0"
else
  echo "  スループットは ${BESTT} 以降減りはしたが、「スループット停滞 + 遅延急増」の条件を満たした行はない。"
  echo "  **膝をこの表では指せない** — 条件あたり ${SECS}秒が短くて揺れたのかもしれない(SECS を上げてみること)。"
fi
fi
echo
echo "  読み方 — **右の二列が膝を指す。** スレッドを倍にしたとき"
echo "   「TPS× は 1 に近づくのに遅延× は 2 に近づく」行から先が膝の向こうだ。"
echo "   上の判定は **TPS× < 1.3 かつ 遅延× > 1.5** の最初の行を膝とみなしたものだ。"
echo "   そこから先は追加した同時実行がスループットではなく**待ち行列の長さ**にだけ回る。"
echo
# ここには「TPS は折れる代わりに**飽和**する」が決め打ちされていた。短いスイープ(…64)では
# いつも正しかったが、1→2048 まで押してみると**実際に折れた**(実測 CPU 32:
# 最大 4,959 → 最後 2,431, -51%)。表は折れたと言うのに解説は飽和だと言っていた。
# 折れたかどうかは表が知っている — 最大と最後を比べる。
FALLPCT=$(awk -v b="${BEST:-0}" -v l="${PT:-0}" 'BEGIN{ if(b>0) printf "%.0f", (b-l)*100/b; else printf "0" }')
echo "   pgbench(tpcb-like)では 4→8 で **TPS が実際に減った。**"
if [ -z "${BESTT:-}" ]; then
  echo "   ここでは測ったものがなく比較できない。"
elif [ "${FALLPCT:-0}" -ge 10 ]; then
  echo "   ここでも折れた — 最大 ${BEST}(スレッド ${BESTT}) から最後の ${PT}(スレッド ${LASTT}) へ **${FALLPCT}%** 下がった。"
  echo "   短いスイープではこれが見えない。飽和のように見える区間が先に来るからだ —"
  echo "   oltp_read_write は 14文のうち 10 が読みなのでバッファプールで終わり、その間 CPU が"
  echo "   空く瞬間を追加スレッドが埋める。その余裕が全部埋まってはじめて折れる。"
else
  # 最大がすなわち最後の欄なら「比べて 0% 低い」は言っても仕方のない話だ — まだその区間に
  # 行ってもいないのだ。二つの場合を分けて伝える。
  if [ "${BESTT:-}" = "${LASTT:-}" ]; then
    echo "   ここでは折れなかった — いや、**最大がすなわち最後の欄なので折れる区間に行ってもいない。**"
  else
    echo "   ここでは折れなかった — 最大 ${BEST}(スレッド ${BESTT}) に比べて最後が ${FALLPCT}% 低いだけだ。"
  fi
  echo "   oltp_read_write は 14文のうち 10 が読みなのでバッファプールで終わり、その間 CPU が"
  echo "   空く瞬間があり、スレッドを増やすとその隙間を埋める。だから**飽和**する。"
  echo "   ただし**スイープが短くて折れなかっただけかもしれない** — さらに押せば折れる区間が出る。"
fi
echo "   どちらにせよその後も**遅延は増え続ける。**"
echo "   → **膝はコア数ではなく「一つのトランザクションが CPU を握っている割合」が決める。**"
echo "     「コネクションプール = コア数 × N」のような固定ルールが危険な理由だ — ワークロードごとに答えが違う。"
echo "     そして **TPS だけを見ると膝を見つけられない。** 飽和区間では TPS がずっと最高値だからだ。"
echo
echo "   **max 列も見ること。** 平均と p99 が緩やかに増えても max は別の動きをする —"
echo "   Millsap の未計上時間がそこに隠れる(③で正面から扱う)。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② M-6 コミットのコスト — PostgreSQL は一つ、MySQL は**二つ**をフラッシュする ──"
echo
echo "  PostgreSQL の synchronous_commit は WAL 一つをフラッシュするかどうかだ。"
echo "  MySQL はコミットごとに **redo と binlog の二か所**に fsync できる。だから 2×2 だ。"
echo "    innodb_flush_log_at_trx_commit: 1=コミットごとに redo fsync, 2=OS キャッシュまで"
echo "    sync_binlog: 1=コミットごとに binlog fsync, 0=OS に任せる"
echo
printf "  %s%s%12s %10s %10s\n" "$(padr "redo fsync" 14)" "$(padr "binlog fsync" 16)" "$(padl TPS 12)" "$(padl p99 10)" "$(padl 倍率 10)"
printf "  %s\n" "----------------------------------------------------------------------"
BASE=""; FAIL2=""
for combo in "1:1" "1:0" "2:1" "2:0"; do
  F="${combo%%:*}"; S="${combo##*:}"
  q "SET GLOBAL innodb_flush_log_at_trx_commit=$F; SET GLOBAL sync_binlog=$S" >/dev/null
  IFS='|' read -r T A P M <<<"$(run1 8)"
  # ①で直したのと同じ穴が②③にもあった — 失敗すると T が空になり、下の倍率計算が
  # 空値を 0 と読んで「redo だけ切って倍、binlog だけ切って倍」のような数字のない文を出す。
  [ -z "${T:-}" ] && FAIL2="$FAIL2 ${F}/${S}"
  [ -z "$BASE" ] && BASE="$T"
  # 文を表から作るには値を残す必要がある。組み合わせごとの TPS を保管する。
  case "$combo" in 1:1) C11="$T";; 1:0) C10="$T";; 2:1) C21="$T";; 2:0) C20="$T";; esac
  [ "$F" = 1 ] && FL="オン (=1)" || FL="オフ (=2)"
  [ "$S" = 1 ] && SL="オン (=1)" || SL="オフ (=0)"
  printf "  %s%s%12s %10s %10s\n" "$(padr "$FL" 14)" "$(padr "$SL" 16)" "${T:-?}" "${P:-?}" \
    "$(awk -v a="${T:-0}" -v b="${BASE:-0}" 'BEGIN{ if(b>0) printf "%.2fx", a/b }')"
done
restore
echo
# **どちらが高いかは測って伝える。** 「binlog 側が高いのが普通」と決め打ちしていたが、
# 実測で redo 側が高い実行が出た(binlog だけ切ると 1.76倍 / redo だけ切ると 2.10倍)。
RB=$(awk -v a="${C10:-0}" -v b="${C11:-0}" 'BEGIN{ if(b>0) printf "%.2f", a/b }')   # binlog だけオフ
RR=$(awk -v a="${C21:-0}" -v b="${C11:-0}" 'BEGIN{ if(b>0) printf "%.2f", a/b }')   # redo だけオフ
RBOTH=$(awk -v a="${C20:-0}" -v b="${C11:-0}" 'BEGIN{ if(b>0) printf "%.2f", a/b }')
if [ -n "$FAIL2" ]; then
  echo "  ⚠️ **測れなかった組み合わせがある:${FAIL2}** (flush_log_at_trx_commit/sync_binlog)"
  echo "     倍率を計算できない — 下の解釈は飛ばす。空欄を 0 と読むと"
  echo "     「どちらが高い」が根拠なく出力される。"
  echo
elif awk -v a="$RB" -v b="$RR" 'BEGIN{exit !(a+0>b+0)}'; then
  echo "  この実行では **binlog 側が高い** — binlog だけ切って ${RB}倍、redo だけ切って ${RR}倍。"
else
  echo "  この実行では **redo 側が高い** — redo だけ切って ${RR}倍、binlog だけ切って ${RB}倍。"
  echo "  (binlog のほうが高い場合が多いとよく言われるが、この機械・このワークロードでは逆だ。)"
fi
# 「両方切っても倍率は小さい」と決め打ちしていたが、11.93倍が出る実行があった —
# PostgreSQL の 2.2倍より**大きい。** 大きさを測って伝え、それに合った問いを投げる。
if [ -z "$FAIL2" ]; then
echo "  両方切ると **${RBOTH}倍**だ。PostgreSQL の synchronous_commit は同じラボで 2.2倍だった"
echo "  (この数値はこのラボの pgbench 版の実測値だ — 今回の実行で測ったものではない)。"
echo
if awk -v a="$RBOTH" 'BEGIN{exit !(a+0 < 3)}'; then
  echo "  **なぜこんなに小さいのか** — 仮説を二つ立て、両方測ってみた。"
else
  echo "  **なぜこんなに大きいのか** — 倍率はエンジンではなくワークロードが決める。仮説を二つ測ってみた。"
fi
echo "   (a) 8スレッドなので**グループコミット**が fsync を複数のトランザクションに分担させる。"
echo "   (b) oltp_read_write は 14文のうち 10 が**読み**なので、コミットがトランザクションに占める割合が小さい。"
echo
printf "  %s%s%12s %12s %10s\n" "$(padr ワークロード 18)" "$(padr スレッド 8)" "$(padl "両方オン" 12)" "$(padl "両方オフ" 12)" "$(padl 倍率 10)"
printf "  %s\n" "--------------------------------------------------------------------------"
for pair in "読み+書き (デフォルト):8:$LUA" "書き込みのみ:8:$LUAW" "書き込みのみ:1:$LUAW"; do
  WL="${pair%%:*}"; r="${pair#*:}"; TH="${r%%:*}"; LU="${r##*:}"
  q "SET GLOBAL innodb_flush_log_at_trx_commit=1; SET GLOBAL sync_binlog=1" >/dev/null
  IFS='|' read -r ON _ _ _ <<<"$(run1 "$TH" "$LU")"
  q "SET GLOBAL innodb_flush_log_at_trx_commit=2; SET GLOBAL sync_binlog=0" >/dev/null
  IFS='|' read -r OFF _ _ _ <<<"$(run1 "$TH" "$LU")"
  RM=$(awk -v a="${OFF:-0}" -v b="${ON:-0}" 'BEGIN{ if(b>0) printf "%.2f", a/b }')
  [ -z "${ON:-}" ] || [ -z "${OFF:-}" ] && FAIL2B="${FAIL2B:-} ${WL}/${TH}スレッド"
  case "$WL:$TH" in "書き込みのみ:8") W8="$RM";; "書き込みのみ:1") W1="$RM";; *) RW="$RM";; esac
  printf "  %s%s%12s %12s %10s\n" "$(padr "$WL" 18)" "$(padr "$TH" 8)" "${ON:-?}" "${OFF:-?}" "${RM:-?}x"
done
restore
echo
if [ -n "${FAIL2B:-}" ]; then
  echo "  ⚠️ **測れなかった行がある:${FAIL2B}** — 倍率が空なので二つの仮説を判定できない。"
  echo "     ここで止める。空値で「支持/棄却」を出すと根拠のない判定が残る。"
else
# 「1 と 8 の倍率がほぼ同じ」と決め打ちしていたが 42.12 対 25.14 が出た — ほぼ同じではない。
# 棄却の根拠は「同じ」ではなく**方向**だ: グループコミットが原因なら一人で回る 1スレッドで
# 倍率がずっと大きくなるはずなのに、むしろ 8スレッド側が大きければ仮説と正反対だ。
#
# ⚠️ ここに `b+0*1.3` と書いていた。awk では `*` が `+` より先なので **`b+0` つまりただの b** だ。
# 30% の余裕を持たせるつもりが**一度も適用されたことがなく**、W1 が W8 より少しでも大きければ
# 「支持される」が出力された。括弧を付けなかったことで生じた、出力を見るだけでは絶対に見えない欠陥だ。
if awk -v a="$W1" -v b="$W8" 'BEGIN{exit !(a+0 > b*1.3)}'; then
  echo "  → **(a) グループコミット仮説が支持される。** 書き込みのみで 1スレッドの倍率(${W1}倍)が"
  echo "    8スレッド(${W8}倍)より大きい — 一人なら fsync を分担させる相手がいない。"
else
  echo "  → **(a) グループコミット仮説は棄却された。** 書き込みのみで 1スレッドの倍率が ${W1}倍、8スレッドが ${W8}倍だ。"
  echo "    グループコミットが原因なら一人で回る 1スレッドで倍率が**ずっと大きくなるはず**なのにそうではない"
  echo "    (むしろ 8スレッド側が大きいなら仮説と正反対だ)。"
fi
# **(b)も測る必要がある。** ここには「→ **(b)が正しい。**」が無条件に決め打ちされていた。
# (b)は「コミットの比重が大きければ倍率も大きい」という主張なので、書き込み専用の倍率が読み混じりのほうより
# 実際に大きくてこそ支持される。二つの値が同程度に出た実行でも「正しい」が出力されていただろう。
if awk -v w="$W8" -v r="$RW" 'BEGIN{exit !(r+0>0 && w+0 > r*1.3)}'; then
  echo "  → **(b)が支持される。** 同じノブが読み混じりのトランザクションでは ${RW}倍、"
  echo "    書き込みのみにすると ${W8}倍に開く — コミットがトランザクションに占める割合が決める。"
elif awk -v w="$W8" -v r="$RW" 'BEGIN{exit !(r+0>0 && w+0 > r)}'; then
  echo "  → **(b)は方向だけ合っている。** 書き込み専用が ${W8}倍、読み混じりが ${RW}倍で大きくはあるが"
  echo "    30% の余裕を超えられなかった — この実行だけで「コミットの比重が決める」と言うには弱い。"
else
  echo "  → **(b)もこの実行では支持されない。** 書き込み専用 ${W8}倍、読み混じり ${RW}倍で"
  echo "    開かなかった。コミットの比重以外のものが倍率を決めているということだ。"
fi
fi
fi   # ← 2×2 の表が完全なときだけ回る解釈ブロックの終わり
echo
# 結論の段落も**測ったものがあるときだけ**出力する。偽の sysbench で全欄を失敗させてみたら
# 表が全部 '?' なのに「だからこの節の結論は … コミットが占める割合が決める」がそのまま
# 出た。データが一つもない結論だ。
if [ -z "$FAIL2" ] && [ -z "${FAIL2B:-}" ]; then
echo "  だからこの節の結論はエンジン比較ではない — **コミット耐久性の「代償」はトランザクションでコミットが"
echo "  占める割合が決める。** PostgreSQL の 2.2倍とここの倍率を並べて「エンジンが違う」と"
echo "  読んではいけない。pgbench tpcb は 5文、oltp_read_write は 14文だ。"
echo "  **ノブの効果をベンチマーク間で比較するには、まずトランザクション構成を揃えなければならない**(§T-0)。"
echo
fi
echo "  注意: これは**データを失いうる設定**だ。flush_log_at_trx_commit=2 は OS が死ぬと"
echo "  最後の 1秒を、sync_binlog=0 はレプリケーション/PITR の連続性を失う。測定は「どれだけ稼げるか」"
echo "  であって「切ってよい」ではない — このスクリプトは終わったら元の値に戻す。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ M-7 redo の圧力 — TPS ではなく max を見る ──"
echo
echo "  PostgreSQL で max_wal_size を 1GB→256MB に減らしたら TPS は 12% 減るが"
echo "  **max 遅延が 69ms → 3,746ms(54倍)** だった。InnoDB の対応するノブは"
echo "  innodb_redo_log_capacity だ (8.0.30 から動的に変えられる — 再起動は要らない)。"
echo
echo "  **書き込み専用ワークロードで測る。** 最初はデフォルト(読み+書き)で 1GB vs 64MB を測ってみたが"
echo "  何の差もなかった — Innodb_os_log_written が両方とも同じで、64MB でさえ余っていたのだ。"
echo "  **圧力を作らずに「影響なし」を結論に書くところだった。** ログを実際に周回させる条件が必要だ。"
echo
printf "  %s%12s %10s %10s %14s\n" "$(padr "redo 容量" 14)" "$(padl TPS 12)" "$(padl p99 10)" "$(padl max 10)" "$(padl "redo 書き込み量" 14)"
printf "  %s\n" "--------------------------------------------------------------------------"
BT=""; BM=""; FAIL3=""; CAPWARN=""
for cap in 1024 8; do
  q "SET GLOBAL innodb_redo_log_capacity=$((cap*1024*1024))" >/dev/null
  # **要求した容量と実際の容量が同じか確認する。** サーバーが受け付けないか削ると表の左の列が
  # 嘘をつく — 「8MB でこれだけ悪くなった」の 8MB が事実でないまま。
  CAPN=$(q "SELECT round(@@innodb_redo_log_capacity/1048576)")
  case "${CAPN:-}" in ''|*[!0-9]*) CAPN="?";; esac
  [ "${CAPN}" != "$cap" ] && CAPWARN="${CAPWARN} ${cap}MB→実際${CAPN}MB"
  W0=$(q "SHOW GLOBAL STATUS LIKE 'Innodb_os_log_written'" | awk '{print $2}')
  IFS='|' read -r T A P M <<<"$(run1 8 "$LUAW")"
  W1=$(q "SHOW GLOBAL STATUS LIKE 'Innodb_os_log_written'" | awk '{print $2}')
  [ -z "${T:-}" ] && FAIL3="$FAIL3 ${cap}MB"
  # 文を表から作るには値を残す必要がある。二つの条件の TPS/p99/max/書き込み量を保管する。
  MBW=$(( (W1 - W0) / 1048576 ))
  if [ -z "$BT" ]; then BT="$T"; BM="$M"; BP="$P"; BW="$MBW"; else NT="$T"; NM="$M"; NP="$P"; NW="$MBW"; NCAP="$CAPN"; fi
  printf "  %s%12s %10s %10s %14s\n" "$(padr "${CAPN}MB" 14)" "${T:-?}" "${P:-?}" "${M:-?}" \
    "$(awk -v a="${W1:-0}" -v b="${W0:-0}" 'BEGIN{printf "%.0f MB", (a-b)/1048576}')"
done
restore
echo
echo "  読み方 — **TPS と p99 だけを見るとこの事故を見逃す。**"
echo "   redo を狭めると InnoDB はダーティページを急いでフラッシュしなければならず(非同期フラッシュ)、"
echo "   その圧力が最も運の悪いトランザクション一つに集中する。それが max 列だ。"
echo "   redo 書き込み量が容量を何周もするほど出て初めて圧力がかかったことになる — だからその列も一緒に出す。"
echo
# **PostgreSQL の形をここにそのまま書き写してはいけない。** あちらは max だけが 54倍跳ねて
# p99 は 10% だったが、ここでは p99 と max が並んで 3倍ずつ上がる実行が出た。
# そうなると「p99 だけを見るダッシュボードは見逃す」がこのデータでは間違いになる。測って伝える。
if [ -n "$CAPWARN" ]; then
  echo "   ⚠️ **要求した容量と実際の容量が違う:${CAPWARN}**"
  echo "     左の列は実際の値で出力した。サーバーが受け付けなかったか削ったのだ。"
  echo
fi
if [ -n "$FAIL3" ]; then
  echo "   ⚠️ **測れなかった条件がある:${FAIL3}** — 二つの条件を比べられないので解釈を飛ばす。"
  echo "     空値で倍率を出すと「p99 倍、max 倍」のような数字のない文が残る。"
  echo
else
RT=$(awk -v a="$NT" -v b="$BT" 'BEGIN{ if(b>0) printf "%.0f", (a-b)*100/b }')
RP=$(awk -v a="$NP" -v b="$BP" 'BEGIN{ if(b>0) printf "%.1f", a/b }')
RMX=$(awk -v a="$NM" -v b="$BM" 'BEGIN{ if(b>0) printf "%.1f", a/b }')
echo "   この実行: TPS ${RT}%, p99 **${RP}倍**, max **${RMX}倍** (${NCAP}MB 基準)。"
echo "   参考までに PostgreSQL の max_wal_size 1GB→256MB は TPS -12%, p99 +10%, max 54倍だった。"
# 圧力が実際にかかったかをまず見る — 書き込み量が容量を超えなければこの表は圧力実験ではない。
if [ "${NW:-0}" -lt "${NCAP:-1}" ]; then
  echo "   ⚠️ **ただしこの実行はログを一周も回せなかった** — 書き込み量 ${NW}MB < 容量 ${NCAP}MB。"
  echo "     InnoDB は容量の一部が埋まるだけでも非同期フラッシュを始めるので劣化は見えるが、"
  echo "     「ログが周回してチェックポイントが強制された」状態ではない。もっと強く見るには SECS を増やすか"
  echo "     容量をさらに減らすこと。**圧力を作らずに結論を書かないためにこの行を出す。**"
fi
if awk -v m="$RMX" -v pp="$RP" 'BEGIN{exit !(m+0 > pp*2)}'; then
  echo "   ★ **max が p99 よりはるかに大きく悪化した**(${RMX}倍 対 ${RP}倍) — 圧力が最も運の悪い"
  echo "     トランザクション一つに集中したということだ。**p99 だけを見るダッシュボードはこのストールを見逃す。**"
  echo "     Millsap の未計上時間(§M-3)は実行計画にも平均にも p99 にも出ない。"
else
  echo "   ※ この実行では **p99 と max が同程度の幅で**悪化した(${RP}倍 対 ${RMX}倍)。"
  echo "     PostgreSQL 側のような「最悪だけが桁違いに跳ねる」形ではない — ここでは p99 でも捕まる。"
  echo "     同じなのは**方向**だ(狭めると遅延が悪化する)。**大きさと分布はエンジン・条件ごとに違うので**"
  echo "     「max だけを見る」をルールとして持ち出さず、二つの指標を並べてどちらが先に動くかを見ること。"
fi
fi   # ← 二つの条件を両方測った場合にだけ回る解釈ブロックの終わり
echo
fi

restore; trap - EXIT
echo "後始末: 耐久性/redo 設定を元の値に戻した。"
printf "  flush_log_at_trx_commit=%s (元 %s) / sync_binlog=%s (元 %s) / redo=%sMB (元 %sMB)\n" \
  "$(q "SELECT @@innodb_flush_log_at_trx_commit")" "$F0" \
  "$(q "SELECT @@sync_binlog")" "$S0" \
  "$(q "SELECT round(@@innodb_redo_log_capacity/1024/1024)")" "$((R0/1024/1024))"
echo "  sysbench データ($DB.sbtest*)は残しておく。消すには:"
echo "    sysbench $LUA --db-driver=mysql --mysql-host=$MYHOST --mysql-user=$MYUSER \\"
echo "      --mysql-password=... --mysql-db=$DB --tables=$TABLES cleanup"
