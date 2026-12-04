#!/usr/bin/env bash
# マルチテナンシー分離トレーニング (MySQL / InnoDB 版) — 同じ問いをエンジンを変えて問う。
#
# PostgreSQL 版の 2 本が「テナントキーがファクトにあるか」を問うたのに対し(§X-1)、この版は
# **「エンジンが変わっても同じ戦略が同じ価値を持つか」** を問う。答えはノーである。
# MySQL で変わる点が 4 つあり、4 つとも PostgreSQL の実習では出てこないものだ。
#
#   1. RLS が**ない。** ビュー + ストアド関数 + 権限で模倣するしかなく、すると分離の出どころが
#      「テーブルに付いたポリシー」ではなく「**権限**」になる — 性質の異なる防御である。
#   2. InnoDB の PK は**クラスタ化インデックスである。** テナントを PK の先頭に置くとテナントの行が
#      物理的にまとまる — PostgreSQL が CLUSTER で一回限りでやっていたことが構造になる。
#   3. パーティションキーは**すべてのユニークキーに含まれなければならない**(ERROR 1503)。つまりテナントでパーティションするには
#      テナントを PK に入れるしかなく、InnoDB ではそれはすなわち物理配置を変えることだ。
#   4. MySQL ではスキーマ = データベースである。だから「テナント別スキーマ」と「テナント別 DB」の
#      境界が PostgreSQL ほどはっきりしない。
#
# テナント = 国(nation, 25 個)。PostgreSQL tpch 版と同じ軸・同じデータ(lineitem 300 万)。
#
#   N.  正規化のまま (lineitem → orders → customer, 2 結合)
#   A.  非正規化、PK は元のまま (l_orderkey, l_linenumber) + テナントのセカンダリインデックス
#   A′. 非正規化、**テナントを PK の先頭に** (l_nationkey, l_orderkey, l_linenumber)
#   B.  A′ + LIST パーティション 25 個   (パーティションするにはどのみち A′ でなければならない — 制約 3)
#   C.  テナント別データベース 25 個
#
# 測るもの:
#   ① テナント範囲の検索    — 5 つの配置が同じ問いに対して出す計画と時間
#   ② クラスタ化 PK の価値 — A vs A′ がすべて。そしてその代償(セカンダリインデックスの幅)
#   ③ RLS の代替            — ビュー+関数+権限がどこまで防ぎ、どこで破られるか
#   ④ WHERE 漏れによる流出
#   ⑤ パーティション制約    — ERROR 1503 を実際に受けてみる
#   ⑥ テナント移動          — PK を変える UPDATE は InnoDB では行の移動である
#
# 使い方:
#   ./mt-tenant-isolation-mysql.sh          # すべて、各測定 4 回の最小値
#   ./mt-tenant-isolation-mysql.sh 6
#   ONLY=125 ./mt-tenant-isolation-mysql.sh
#   KEEP=1 ./mt-tenant-isolation-mysql.sh   # 実験オブジェクトを残しておく
#
# **ONLY は準備も減らす。** 選んだ節が使わないコピーは作らない —
#   ① すべて · ② A·A′ · ③ A · ④ すべて · ⑤ (なし) · ⑥ A·A′·B
# SF=0.5 ですべてだと 215 秒だが ONLY=2 は 91 秒、ONLY=5 は 0 秒。規模が大きくなると
# この差が時間のすべてになる — 特に C(テナント別 DB 25 個)は li_a をセカンダリインデックスで走査し
# PK で引き直す(=② で測るあの遅いパターン)作業を 25 回繰り返すので最も高くつく。
#
#   SAMPLE=3000000 ./mt-tenant-isolation-mysql.sh   # 大きなロードから標本だけ (ドキュメントと同じサイズ)
#   FORCE=1        ./mt-tenant-isolation-mysql.sh   # 規模ガードを無視してすべて
#
# **規模に注意。** lineitem のコピーを 3 つ作り、テナント別 DB 25 個にもう 1 セットをばらまく。
# SF=0.5(300 万行)で準備 215 秒 / 約 1.9GB。SF=10(6,000 万)なら 1 時間台 / 40GB 規模。
# 1,000 万行を超えるとスクリプトは推定値を表示して止まる — SAMPLE か FORCE で選ぶ。
#
# 前提条件: MySQL に tpch がロードされていること。なければ ./scripts/restore-lab.sh --mysql
set -uo pipefail

REPEAT="${1:-4}"
ONLY="${ONLY:-123456}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
MYHOST="${MYSQL_HOST:-127.0.0.1}"
MYPORT="${MYSQL_PORT:-3306}"
MYUSER="${MYSQL_USER:-tuner}"
MYPASS="${MYSQL_PASS:-tuner}"

MYCON="${MYSQL_CONTAINER:-tuninglab-mysql}"

# クライアントはホストにあることも、コンテナ内にしかないこともある — PostgreSQL 側の
# スクリプト群が psql がなければ docker exec に切り替えるのと同じ構造である。Docker で回す
# 環境ではホストにクライアントがないのが普通なので、ないからと止まるとサーバーは正常なのに回せない。
# docker 経路に -t を付けてはならない — TTY を付けると出力に CR が混じり、数値比較が
# **エラーなしに**狂う。-i だけ付ける。
if command -v mysql >/dev/null 2>&1; then
  MYVIA=host
  mycli_as() { local u="$1" p="$2"; shift 2; mysql -h "$MYHOST" -P "$MYPORT" -u "$u" -p"$p" "$@"; }
elif command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$MYCON"; then
  MYVIA=docker
  mycli_as() { local u="$1" p="$2"; shift 2; docker exec -i "$MYCON" mysql -u "$u" -p"$p" "$@"; }
else
  echo "  mysql クライアントも $MYCON コンテナもない。どちらか一方を:"
  echo "    sudo apt install mysql-client"
  echo "    docker compose -f docker/docker-compose.yml up -d mysql"
  exit 1
fi
# ③ はアプリ用アカウント(mt_app)でも接続する必要があるので、アカウントを引数で受け取る形が基本である。
mycli() { mycli_as "$MYUSER" "$MYPASS" "$@"; }
my()  { mycli -N -B "$@" 2>/dev/null; }
myv() { mycli "$@" 2>&1 | grep -v '^mysql: \[Warning\]'; }
q()   { my tpch -e "$1"; }
qe()  { mycli tpch -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }

if ! q "SELECT 1 FROM lineitem LIMIT 1" >/dev/null 2>&1; then
  echo "  MySQL の tpch.lineitem がない。いずれかを:"
  echo "    ./scripts/restore-lab.sh --mysql        # 欠けているものだけ自動で埋める(推奨)"
  echo "    ./gradlew :tpch:bootRun --args=\"schema --db=mysql\""
  echo "    ./gradlew :tpch:bootRun --args=\"load   --db=mysql --dir=./data/tpch\""
  echo "    ./gradlew :tpch:bootRun --args=\"index  --db=mysql\"   # 忘れやすい — InnoDB は PK が物理配置である"
  exit 1
fi

# 壁時計で測る。MySQL クライアントは接続オーバーヘッドが psql より小さいが、それでも
# 数 ms 程度の比較には使えない — そうした比較は EXPLAIN ANALYZE の actual time を見る。
best() {
  local Q="$1" b="" v s e
  q "$Q" >/dev/null 2>&1
  for _ in $(seq "$REPEAT"); do
    s=$(date +%s%N); q "$Q" >/dev/null 2>&1; e=$(date +%s%N)
    v=$(( (e-s)/1000000 ))
    [ -z "$b" ] && b="$v" || b=$(awk -v a="$b" -v c="$v" 'BEGIN{print (c+0<a+0)?c:a}')
  done; echo "$b"
}
# EXPLAIN ANALYZE の最上位の actual time (サーバーが実際に使った時間)
srv_ms() { q "EXPLAIN ANALYZE $1" | grep -oE 'actual time=[0-9.]+\.\.[0-9.]+' | head -1 | sed 's/.*\.\.//'; }
plan_of() { q "EXPLAIN FORMAT=TREE $1" | sed 's/\\n/\n/g' | grep -oE '(Index lookup|Index range scan|Table scan|Covering index lookup|Filter|Nested loop|Hash join)[^(]*' | head -1 | sed 's/ *$//'; }

TEN=$(q "SELECT count(*) FROM nation")
T_ME=3; T_OTHER=7
NLI=$(q "SELECT count(*) FROM lineitem")

# ── 規模ガード ─────────────────────────────────────────────────────────
# 本スクリプトは lineitem の**コピーを 3 つ**作り、テナント別 DB 25 個にもう 1 セットをばらまく。
# SF=0.5(300 万行)で準備が 215 秒 / 約 1.9GB だった。規模はほぼ線形に増え、
# コピーがバッファプールを超えるとそれより悪くなる。SF=10(6,000 万)なら準備だけで 1 時間台、
# ディスク 40GB 規模 — **それを知らずに始めると、しばらく後にディスクが満杯になって落ちる。**
# そこで材料のサイズから推定値を表示し、大きい場合は明示的に選ばせる。
# 標本は**LIMIT で取ってはならない。** 実際にそう書いて引っかかった — MySQL が選んだ結合
# 順序によって LIMIT 300000 が customer を先頭から切ってしまい、標本に
# **nation 0,1,2 の 3 つだけ**が入った。測定対象のテナント 3 は 0 行だったのに、
# ② は「3.6 倍」という数字を平然と表示した。何も測らずに出た倍率である。
# そこでテナント分布を保つ方法で取る — 注文キーの剰余で均等に間引く。
SAMPLE="${SAMPLE:-0}"
if [ "$SAMPLE" -gt 0 ] && [ "$SAMPLE" -lt "$NLI" ]; then
  SDIV=$(( (NLI + SAMPLE - 1) / SAMPLE ))
  NROW=$(( NLI / SDIV ))
  SWHERE=" WHERE l.l_orderkey % $SDIV = 0"
else
  SDIV=1; NROW="$NLI"; SWHERE=""
fi
# 準備時間は**2 つの成分**からなる。コピーを作る INSERT..SELECT は標本を取っても元データ全体を
# 走査する必要があるのでスキャン成分は NLI に比例し、書き込み成分だけが NROW に比例する。最初は NROW だけで
# 推定していて、SF=10 + SAMPLE=300 万で 3.6 分と表示したが実際は 17 分かかった。
# 実測 2 点で合わせた係数である(3M/3M = 215 秒, 60M/3M = 1,014 秒)。
#
# **そしてこの線形式はバッファプール内でしか成り立たない。** li_a は CREATE TABLE にセカンダリインデックスが 2 つ
# 付いていて INSERT 中に一緒に作られる。そのインデックスがバッファプールに収まっている間はランダム挿入が
# すべてメモリで済むが、超えた瞬間に行ごとにディスクへ出る — **傾きではなく階段である。**
# SF=0.5 はインデックス 262MB で 1GB のプール内だったが、そこで合わせた係数で SF=10(インデックス 5GB 超)を
# 推定して「70 分」と表示した。実際には 3 時間経っても準備が終わらなかった。
# §T-2・§T-3 が文書化したまさにその交差点を、それを書いたスクリプト自身が踏んだ。
est_prep_s() { echo $(( NLI / 1000000 * 14 + NROW / 1000000 * 58 )); }
# コピー 1 つ分のセカンダリインデックスサイズの推定(SF=0.5 実測 262MB / 300 万行)とバッファプールを比べる。
IDX_MB=$(( NROW / 3000491 * 262 ))
BP_MB=$(q "SELECT ROUND(@@innodb_buffer_pool_size/1048576)")
if [ "$NROW" -gt 10000000 ] && [ "${FORCE:-0}" != "1" ]; then
  echo "  lineitem が ${NROW} 行ある (SF=0.5 基準の $((NROW/3000491)) 倍)。"
  echo "  ディスクを約 $((NROW*19/3000491/10))GB 使う。"
  if [ "$IDX_MB" -gt "${BP_MB:-1024}" ]; then
    echo "  準備時間は**推定しない。** コピーのセカンダリインデックスが約 ${IDX_MB}MB で"
    echo "  バッファプール ${BP_MB}MB を超える — INSERT 中にインデックス挿入がディスクへ出始め、"
    echo "  その地点から時間が線形に増えなくなる。**数時間単位を覚悟すること。**"
    echo "  (SF=0.5 で合わせた線形式は $(( $(est_prep_s) / 60 )) 分と言うが、その式はここでは無効である。)"
  else
    echo "  準備(コピー 3 つ + DB 25 個)だけでおよそ $(( $(est_prep_s) / 60 )) 分。"
  fi
  echo
  echo "  3 つのうち 1 つを選ぶ:"
  echo "    SAMPLE=3000000 $0    # ドキュメントの実測条件(SF=0.5)と同じサイズの標本を取って見る"
  echo "    FORCE=1        $0    # そのまますべて — 時間とディスクを確認してから始めること"
  echo "    df -h で空きを先に見てから決める"
  echo
  echo "  ※ FORCE=1 で回している最中に進捗を見るには(ファイルが埋まる速度で見る):"
  echo "       SELECT NAME, round(FILE_SIZE/1073741824,2) GB FROM information_schema.INNODB_TABLESPACES"
  echo "        WHERE NAME LIKE 'tpch/li\\_%' OR NAME LIKE 'mt\\_n%' ORDER BY NAME;"
  echo "     目標: li_a $((NROW*610/3000491/1024))GB → li_ac → li_part → mt_n* (合計は上のディスク推定値)"
  echo
  echo "  ※ 標本は注文キーの剰余で均等に間引く(テナント分布が保たれる)。"
  echo "     SAMPLE=3000000 でも準備は約 $(( (NLI/1000000*14 + 58) / 60 )) 分かかる —"
  echo "     コピーを作るには標本を取っても**元データ ${NLI} 行を 1 回ずつ走査する必要がある**からだ。"
  echo "     そして **N は標本の対象外である**(元テーブルをそのまま結合する戦略なので)。"
  echo "     だから標本実行の ① では N を他と並べて比較してはならない。"
  echo "     小さく取りすぎると ① が判定不可になる — その場合は ② のサーバー時間だけを信頼すること。"
  exit 1
fi

# **壁時計の測定にはクライアントの往復が丸ごと入る。** ホストのクライアントなら通常
# 数十 ms だが、docker exec はプロセスをもう 1 つ立ち上げるのでそれより大きい。大きさは環境ごとに
# 異なるので推測せず**ここで測って表示する** — 表の小さな差はこの値と比べて読む必要があり、
# この値に埋もれる差は srv_ms(EXPLAIN ANALYZE) で見るべきである。
RT=$( b=""; for _ in 1 2 3; do
        s=$(date +%s%N); q "SELECT 1" >/dev/null 2>&1; e=$(date +%s%N)
        v=$(( (e-s)/1000000 )); [ -z "$b" ] && b=$v || { [ "$v" -lt "$b" ] && b=$v; }
      done; echo "$b" )

echo "マルチテナンシー分離トレーニング (MySQL $(q "SELECT VERSION()") / InnoDB)"
echo "テナント ${TEN} 個(国), lineitem 約 ${NROW} 行${SWHERE:+ (元データ ${NLI} 行から 1/${SDIV} の標本)}, 各測定 ${REPEAT} 回の最小値"
echo "buffer pool $(q "SELECT ROUND(@@innodb_buffer_pool_size/1024/1024)")MB  (PostgreSQL 版の shared_buffers 1GB に合わせた値)"
echo "クライアント ${MYVIA} — 空クエリの往復 ${RT}ms。**以下の壁時計の値すべてにこの分が含まれている**"
echo

teardown() {
  q "DROP TABLE IF EXISTS li_a" >/dev/null 2>&1
  q "DROP TABLE IF EXISTS li_ac" >/dev/null 2>&1
  q "DROP TABLE IF EXISTS li_part" >/dev/null 2>&1
  q "DROP VIEW IF EXISTS v_li" >/dev/null 2>&1
  q "DROP FUNCTION IF EXISTS app_tenant" >/dev/null 2>&1
  for n in $(seq 0 $((TEN-1))); do my -e "DROP DATABASE IF EXISTS mt_n$n" >/dev/null 2>&1; done
  my -e "DROP USER IF EXISTS 'mt_app'@'%'" >/dev/null 2>&1
}

# ONLY で一部の節だけ回すときは**使いもしないコピーを作らない。** 規模が大きくなるとこの差が
# 時間のすべてになる — 例えば ② だけ見るなら A と A′ で足りるのに、以前はパーティション 25 個と DB 25 個まで
# 全部作っていた。SF=10 ではその 2 つが準備時間の半分以上を占める。
#   ① すべて   ② A·A′   ③ A   ④ すべて   ⑤ (なし)   ⑥ A·A′·B
need_a()    { want 1 || want 2 || want 3 || want 4 || want 6; }
need_ac()   { want 1 || want 2 || want 4 || want 6; }
need_part() { want 1 || want 4 || want 6; }
need_c()    { want 1 || want 4; }

# ══════════════════════════════════════════════════════════════════════
echo "── 準備 ──"
teardown
SRC="SELECT c.c_nationkey AS l_nationkey, l.l_orderkey, l.l_linenumber, o.o_custkey,
            l.l_extendedprice, l.l_shipdate
     FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                     JOIN customer c ON o.o_custkey=c.c_custkey$SWHERE"
COLS="l_nationkey INT NOT NULL, l_orderkey BIGINT NOT NULL, l_linenumber INT NOT NULL,
      o_custkey INT NOT NULL, l_extendedprice DECIMAL(15,2), l_shipdate DATE"

T0=$(date +%s)
# A — PK は元のまま。テナントはセカンダリインデックスで探す。
# ⑤(ERROR 1503 の確認)はコピーが 1 つも要らない — CREATE TABLE が拒否されるのを見る節なので。
if need_a; then
q "CREATE TABLE li_a ($COLS, PRIMARY KEY (l_orderkey, l_linenumber),
     KEY k_ten (l_nationkey, l_shipdate), KEY k_cust (o_custkey)) ENGINE=InnoDB;
   INSERT INTO li_a $SRC; ANALYZE TABLE li_a;" >/dev/null 2>&1
fi
TA=$(date +%s)
# A′ — テナントを PK の先頭に。InnoDB ではこれは物理配置を変えることだ。
if need_ac; then
q "CREATE TABLE li_ac ($COLS, PRIMARY KEY (l_nationkey, l_orderkey, l_linenumber),
     KEY k_cust (o_custkey)) ENGINE=InnoDB;
   INSERT INTO li_ac $SRC; ANALYZE TABLE li_ac;" >/dev/null 2>&1
fi
TB=$(date +%s)
# B — LIST パーティション。PK にテナントが入っていなければ不可能(⑤ で確認)。
PARTS=""
for n in $(seq 0 $((TEN-1))); do
  [ -n "$PARTS" ] && PARTS="$PARTS,"
  PARTS="$PARTS PARTITION p$n VALUES IN ($n)"
done
if need_part; then
q "CREATE TABLE li_part ($COLS, PRIMARY KEY (l_nationkey, l_orderkey, l_linenumber),
     KEY k_cust (o_custkey)) ENGINE=InnoDB
   PARTITION BY LIST (l_nationkey) ($PARTS);
   INSERT INTO li_part $SRC; ANALYZE TABLE li_part;" >/dev/null 2>&1
fi
TC=$(date +%s)
# C — テナント別データベース。**4 段階のうち最も危険なのがこれだ。** li_a をセカンダリインデックスで
# 走査して PK で引き直す(=② で 7.8 倍と測定したあのパターン)作業をテナント数だけ繰り返す。
# バッファプールを超える規模では、前の 3 つを合わせたより長くかかり得る。
if need_c; then
for n in $(seq 0 $((TEN-1))); do
  my -e "CREATE DATABASE mt_n$n;
         CREATE TABLE mt_n$n.lineitem ($COLS, PRIMARY KEY (l_orderkey, l_linenumber),
           KEY k_ship (l_shipdate)) ENGINE=InnoDB;
         INSERT INTO mt_n$n.lineitem SELECT * FROM tpch.li_a WHERE l_nationkey=$n;
         ANALYZE TABLE mt_n$n.lineitem;" >/dev/null 2>&1
done
fi
TD=$(date +%s)

# 標本を取ると行数が正確に NROW にならないので「同じか」では判定できない。代わりに**実際に使える
# 状態か**を見る — 空でなく、測定対象のテナントに行があるか。LIMIT 標本の事故が
# ここで引っかからなかったのは、この検査がなかったからだ。
if need_a; then
  NROW=$(q "SELECT count(*) FROM li_a")
  [ "${NROW:-0}" -gt 0 ] || { echo "  [中断] li_a のロードに失敗 (0 行)"; exit 1; }
  NTEN=$(q "SELECT count(DISTINCT l_nationkey) FROM li_a")
  MINE0=$(q "SELECT count(*) FROM li_a WHERE l_nationkey=$T_ME")
  if [ "${MINE0:-0}" -eq 0 ] || [ "${NTEN:-0}" -lt "$TEN" ]; then
    echo "  [中断] 標本がテナントを均等に含められなかった — テナント ${NTEN}/${TEN} 個、対象テナント ${MINE0} 行。"
    echo "         SAMPLE を大きくするか(現在 ${SAMPLE})、外して再実行する。"
    exit 1
  fi
fi
sz() { q "SELECT CONCAT(ROUND(SUM(data_length)/1048576),'MB データ / ',ROUND(SUM(index_length)/1048576),'MB インデックス')
          FROM information_schema.tables WHERE table_schema='tpch' AND table_name='$1'"; }
need_a    && printf "  A  非正規化, PK=(orderkey,linenumber)      %3ds   %s\n" $((TA-T0)) "$(sz li_a)"
need_ac   && printf "  A′ 非正規化, PK=(nationkey,...)            %3ds   %s\n" $((TB-TA)) "$(sz li_ac)"
need_part && printf "  B  A′ + LIST パーティション %2d 個          %3ds   %s\n" "$TEN" $((TC-TB)) "$(sz li_part)"
need_c    && printf "  C  テナント別 DB %2d 個                     %3ds   %s\n" "$TEN" $((TD-TC)) \
  "$(q "SELECT CONCAT(ROUND(SUM(data_length)/1048576),'MB データ / ',ROUND(SUM(index_length)/1048576),'MB インデックス') FROM information_schema.tables WHERE table_schema LIKE 'mt\\_n%'")"
need_c || echo "  (ONLY=$ONLY なので使わないコピーは作らなかった — 規模が大きいとこれが時間のすべてになる)"
echo

QN="SELECT count(*), sum(l.l_extendedprice) FROM lineitem l
      JOIN orders o ON l.l_orderkey=o.o_orderkey
      JOIN customer c ON o.o_custkey=c.c_custkey WHERE c.c_nationkey=$T_ME"
QA="SELECT count(*), sum(l_extendedprice) FROM li_a    WHERE l_nationkey=$T_ME"
QAC="SELECT count(*), sum(l_extendedprice) FROM li_ac  WHERE l_nationkey=$T_ME"
QB="SELECT count(*), sum(l_extendedprice) FROM li_part WHERE l_nationkey=$T_ME"
QC="SELECT count(*), sum(l_extendedprice) FROM mt_n$T_ME.lineitem"

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① テナント範囲の検索 ──"
printf "  %-34s %-42s %s\n" "戦略" "計画" "min(ms)"
printf "  %s\n" "-------------------------------------------------------------------------------------------"
M_N=$(best "$QN"); M_A=$(best "$QA"); M_AC=$(best "$QAC"); M_B=$(best "$QB"); M_C=$(best "$QC")
printf "  %-34s %-42s %s\n" "N  正規化 (2結合)${SWHERE:+ ※}" "$(plan_of "$QN")"  "$M_N"
printf "  %-34s %-42s %s\n" "A  非正規化 (セカンダリIDX)"  "$(plan_of "$QA")"  "$M_A"
printf "  %-34s %-42s %s\n" "A′ テナントが PK 先頭"      "$(plan_of "$QAC")" "$M_AC"
printf "  %-34s %-42s %s\n" "B  パーティション"          "$(plan_of "$QB")"  "$M_B"
printf "  %-34s %-42s %s\n" "C  テナント別 DB"           "$(plan_of "$QC")"  "$M_C"
echo
echo "  B がパーティションを 1 つだけ開いたか:"
q "EXPLAIN FORMAT=TRADITIONAL $QB" | awk '{print "    partitions = "$4}' | head -1
echo

# **解釈を固定文にしない。** 以前はここに「N が A に勝つ」が結論として書かれて
# いたが、SAMPLE で小さく回すと値がすべて往復コストの底(RT)に張り付き、A と A′ が逆転しているのに
# 同じ文が出た。**測定と食い違う解説はないほうがましだ。** 測って書く。
GAP=$(( M_A > M_AC ? M_A - M_AC : M_AC - M_A ))
echo "  解釈 —"
if [ -n "$SWHERE" ]; then
  # **N は標本の対象外である。** N は元の lineitem/orders/customer をそのまま結合する戦略で、
  # それらのテーブルにはここで手を付けない。だから SAMPLE で回すと N だけが ${NLI} 行を読み
  # A·A′·B·C は ${NROW} 行を読む — **同じ表の中の別の母集団**である。実際に SF=10 の
  # 1/20 標本で N が 122 秒と出たが、それは戦略が悪いからではなく 20 倍読んだからだ。
  # 知らずに並べて読むと「非正規化が 500 倍良い」というでたらめな結論が出る。
  echo "  ※ **N は別の母集団である。** 標本(1/${SDIV})はコピー A·A′·B·C にしか適用されない —"
  echo "  N は元テーブルをそのまま結合するので ${NLI} 行を読む。N(${M_N}ms)を他と"
  echo "  **並べて比較してはならない。** N も一緒に見るには SAMPLE なしで回す必要がある。"
  echo
  echo "  標本内で比較できるのは A·A′·B·C だけである:"
  if [ "$M_A" -gt "$M_AC" ] && [ "$GAP" -gt $((RT / 4)) ]; then
    echo "  A(${M_A}ms) > A′(${M_AC}ms) — **PK 配置の効果が出た。** セカンダリインデックスで探した後"
    echo "  PK でクラスタ化インデックスを引き直すコストである。② でサーバー時間で改めて見る。"
    echo "  A′(${M_AC})·B(${M_B})·C(${M_C}) は互いに往復コスト ${RT}ms 以内なので区別しない。"
  else
    echo "  A(${M_A}ms) と A′(${M_AC}ms) の差が往復コスト ${RT}ms に埋もれる — ② のサーバー時間を見ること。"
  fi
elif [ "$M_A" -le $((RT * 2)) ] || [ "$GAP" -le $((RT / 4)) ]; then
  echo "  **この規模では壁時計で判定できない。** A ${M_A}ms · A′ ${M_AC}ms (差 ${GAP}ms) だが"
  echo "  クライアントの往復だけで ${RT}ms ある — 値の大部分がサーバーではなく**往復コスト**で、残りの分から"
  echo "  戦略の差を読み取るのは信頼できない。戦略の優劣ではなく**測定の限界**である。"
  echo "  → ② の値を見る(EXPLAIN ANALYZE のサーバー時間なので往復コストが入らない)、"
  echo "     または SAMPLE を大きくして(ドキュメントの実測は 300 万行)測り直す。"
elif [ "$M_A" -gt "$M_AC" ] && [ "$M_A" -gt "$M_N" ]; then
  echo "  **PostgreSQL 版と順序が異なる。** あちらでは N(2 結合)が最も遅かったが"
  echo "  ここでは N(${M_N}ms) が A(${M_A}ms) に勝つ。非正規化したのにかえって遅くなったのだ。"
  echo "  理由は ② にある — A のセカンダリインデックス検索はテナントの行を見つけた後 **PK で"
  echo "  クラスタ化インデックスをその分だけ引き直す。** そのランダムアクセスが 2 回の結合より高くつく。"
  echo "  A′(${M_AC}ms) のようにテナントを PK の先頭に置いて初めて非正規化が効く。"
  echo "  → 「非正規化すれば速くなる」は InnoDB では **PK をどう取るかにかかっている。**"
  echo "     PostgreSQL のヒープテーブルでは起こり得ない逆転である。"
elif [ "$M_A" -gt "$M_AC" ]; then
  echo "  A(${M_A}ms) > A′(${M_AC}ms) — **PK 配置の効果は出た。** セカンダリインデックスで探した後"
  echo "  PK でクラスタ化インデックスを引き直すコストである(② で別途見る)。"
  echo "  ただし N(${M_N}ms) までが A に勝つことはなかった。ドキュメントの実測(SF=0.5)ではそれも逆転した —"
  echo "  2 回の結合のコストは規模とキャッシュ状態によって変わるので、ここでは断定しない。"
else
  echo "  A(${M_A}ms) ≤ A′(${M_AC}ms) — **ドキュメントの実測と方向が異なる。** そのまま記録しておく。"
  echo "  A の引き直しコストが表に出るには、テナントの行がクラスタ化インデックスに十分散らばっていて"
  echo "  その量がバッファプールを圧迫する必要がある。規模やキャッシュ状態が違えば出ないこともある。"
  echo "  → ② のサーバー時間と併せて読み、SAMPLE なしで(またはより大きく)測り直してみること。"
fi
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② InnoDB の PK はクラスタ化インデックスである — A vs A′ がすべて ──"
echo "  同じデータ・同じ問いで、PK の配置だけが違う。"
echo "  **ここは壁時計ではなくサーバー時間(EXPLAIN ANALYZE)で測る** — この節が本スクリプトの"
echo "  中心的な主張であり、壁時計で測るとクライアント往復の ${RT}ms がそのまま混入するからだ。"
S_A=$(srv_ms "$QA"); S_AC=$(srv_ms "$QAC")
printf "    A  PK=(l_orderkey,l_linenumber) + KEY(l_nationkey,...)   %8s ms (サーバー)\n" "$S_A"
printf "    A′ PK=(l_nationkey,l_orderkey,l_linenumber)              %8s ms (サーバー)\n" "$S_AC"
S_RATIO=$(awk -v a="$S_A" -v b="$S_AC" 'BEGIN{ if (b+0>0) printf "%.1f", a/b; else print "" }')
printf "    倍率: %s\n" "${S_RATIO:-(計算不可)}${S_RATIO:+x}"
# **この倍率はバッファプールの状態に大きく依存する。** A のコストは散らばった行を引き直すランダムアクセスで、
# そのページがキャッシュにあれば安く、なければディスクへ出る。実測: ① を先に回して温めておいた
# 実行では 7.8 倍が 2 回出て、ONLY=26 で ① を飛ばした(冷えた)実行では 26~28 倍だった。
# **方向は規模・バージョン・経路を変えても同じだが、倍率そのものを固定値として覚えてはならない。**
if ! want 1; then
  echo "    ※ ① を飛ばした実行なのでバッファプールが冷えている — この倍率は膨らんでいる。"
  echo "      ① も一緒に回した実行では、同じマシンでもずっと小さく出る。"
fi
echo
echo "  A はセカンダリインデックスでテナントの行を見つけた後、**PK でクラスタ化インデックスを引き直す**"
echo "  (InnoDB のセカンダリインデックスは行の位置ではなく PK 値を持つ)。テナントの行がクラスタ化"
echo "  インデックス全体に散らばっているので、その引き直しがランダムアクセスになる。"
echo "  A′ はテナントが PK 先頭なので**範囲スキャン 1 回**で終わる — 散らばりがそもそもない。"
echo
echo "  → tpcds 版 ⑥ で「プールモデルの本当の問題は CPU ではなく散らばり」と述べ、"
echo "     PostgreSQL ではその解法が CLUSTER(一回限り、その後また崩れる)だった。"
echo "     InnoDB では PK 設計がそのまま物理配置なので**その状態が維持される。** これがエンジンの違いだ。"
echo
# 代償を語るには**同じインデックス 2 つ**を比較する必要がある。以前はテーブル総量(index_length)を
# 表示して「PK が広がればセカンダリインデックスも広がる」と言っていたが、A には k_ten がもう 1 つあり
# 総量はむしろ A の方が大きく出る — **主張と逆方向の表を根拠として出していた。**
# li_a と li_ac に同じくある k_cust(o_custkey) 1 つだけを比べる。定義も行数も同じで
# 違うのは持っている PK だけなので、差が出ればそれが PK の幅である。
echo "  代償 — InnoDB のセカンダリインデックスは行の位置ではなく**PK 値**を持つ。"
echo "  li_a と li_ac に同じくある k_cust(o_custkey) 1 つだけを比べる(違うのは PK だけ):"
myv tpch -e "SELECT table_name AS 'テーブル', index_name AS 'インデックス',
       ROUND(stat_value*@@innodb_page_size/1048576,1) AS 'MB'
     FROM mysql.innodb_index_stats
     WHERE database_name='tpch' AND table_name IN ('li_a','li_ac') AND stat_name='size'
     ORDER BY table_name, (index_name='PRIMARY') DESC, index_name;" 2>/dev/null
KC_A=$(q "SELECT ROUND(stat_value*@@innodb_page_size/1048576,1) FROM mysql.innodb_index_stats
          WHERE database_name='tpch' AND table_name='li_a' AND index_name='k_cust' AND stat_name='size'" 2>/dev/null)
KC_AC=$(q "SELECT ROUND(stat_value*@@innodb_page_size/1048576,1) FROM mysql.innodb_index_stats
           WHERE database_name='tpch' AND table_name='li_ac' AND index_name='k_cust' AND stat_name='size'" 2>/dev/null)
if [ -n "${KC_A:-}" ] && [ -n "${KC_AC:-}" ] && awk -v a="$KC_A" 'BEGIN{exit !(a>0)}'; then
  KC_R=$(awk -v a="$KC_A" -v b="$KC_AC" 'BEGIN{printf "%.2f", b/a}')
  if awk -v r="$KC_R" 'BEGIN{exit !(r>1.05)}'; then
    echo "  → 同じ k_cust が A ${KC_A}MB → A′ ${KC_AC}MB と **${KC_R} 倍に広がった。** PK が"
    echo "     (l_orderkey,l_linenumber) から (l_nationkey,l_orderkey,l_linenumber) に増えた分である。"
    echo "     A′ の利得はタダではない — **セカンダリインデックスを多用するワークロードではこれが請求書になる。**"
  else
    echo "  → 同じ k_cust が A ${KC_A}MB / A′ ${KC_AC}MB で ${KC_R} 倍 — この規模では"
    echo "     PK の幅がセカンダリインデックスのサイズにあまり表れない。ページ単位なので列 1 つ分は埋もれ得る。"
  fi
else
  echo "  (mysql.innodb_index_stats を読めなかった — インデックス別のサイズ比較を飛ばす。)"
fi
echo "  ※ テーブル総量(index_length)で比較してはならない — A にはテナントのセカンダリインデックス k_ten が"
echo "     もう 1 つあるので総量はむしろ A の方が大きい。すると主張と逆方向の表になる。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ RLS がない — ビュー + ストアド関数 + 権限で模倣する ──"
echo "  まずビューでセッション変数を直接使えるか:"
E1=$(qe "CREATE OR REPLACE VIEW v_bad AS SELECT * FROM li_a WHERE l_nationkey = @app_tenant;" | head -1)
echo "    CREATE VIEW ... WHERE l_nationkey = @app_tenant"
echo "    → ${E1:-(成功した — 要確認)}"
echo
echo "  そこでストアド関数を 1 枚挟む:"
q "CREATE FUNCTION app_tenant() RETURNS INT DETERMINISTIC NO SQL RETURN CAST(@app_tenant AS SIGNED);
   CREATE OR REPLACE VIEW v_li AS SELECT * FROM li_a WHERE l_nationkey = app_tenant();" >/dev/null 2>&1
my -e "CREATE USER IF NOT EXISTS 'mt_app'@'%' IDENTIFIED BY 'x';
       GRANT SELECT ON tpch.v_li TO 'mt_app'@'%';
       GRANT EXECUTE ON FUNCTION tpch.app_tenant TO 'mt_app'@'%';" >/dev/null 2>&1
APPQ() { mycli_as mt_app x -N -B tpch -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }
printf "    アプリアカウントがビューで見た行数 (tenant=%s): %s\n" "$T_ME" "$(APPQ "SET @app_tenant=$T_ME; SELECT count(*) FROM v_li")"
printf "    アプリアカウントがビューで見た行数 (tenant=%s): %s\n" "$T_OTHER" "$(APPQ "SET @app_tenant=$T_OTHER; SELECT count(*) FROM v_li")"
printf "    アプリアカウントが**元テーブル**を直接: %s\n" "$(APPQ "SELECT count(*) FROM li_a" | head -1)"
echo
echo "  → 分離が**ビューではなく権限から**来るというのが核心である。PostgreSQL の RLS は"
echo "     テーブルに付いていて誰がどう来ても適用されるが、ここではアプリアカウントが元テーブルに"
echo "     SELECT 権限を持った瞬間に防御が丸ごと消える。そしてその権限はよく"
echo "     「マイグレーションのため」や「バッチのため」に与えられる。"
echo "  → もう 1 つ — テナントをセッション変数で運ぶので、**コネクションプールで以前の値が残る。**"
echo "     PostgreSQL 版で current_setting を使うときと同じ規律が必要である(借りるときに SET)。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 4; then
echo "── ④ WHERE 漏れによる流出 ──"
MINE=$(q "SELECT count(*) FROM li_a WHERE l_nationkey=$T_ME")
printf "  自テナント %s 行 / 全体 %s 行\n\n" "$MINE" "$NROW"
printf "  %-30s %12s   %s\n" "戦略" "返った行数" "判定"
printf "  %s\n" "---------------------------------------------------------------"
jd() { [ "$1" = "$MINE" ] && echo "分離済み" || echo "**流出**"; }
for pair in "N  正規化|SELECT count(*) FROM lineitem" \
            "A  非正規化|SELECT count(*) FROM li_a" \
            "A′ PK 先頭|SELECT count(*) FROM li_ac" \
            "B  パーティション|SELECT count(*) FROM li_part" \
            "C  テナント別 DB|SELECT count(*) FROM mt_n$T_ME.lineitem"; do
  L="${pair%%|*}"; Q="${pair#*|}"; R=$(q "$Q")
  printf "  %-30s %12s   %s\n" "$L" "$R" "$(jd "$R")"
done
V=$(APPQ2() { mycli_as mt_app x -N -B tpch -e "$1" 2>/dev/null; }; APPQ2 "SET @app_tenant=$T_ME; SELECT count(*) FROM v_li")
printf "  %-30s %12s   %s\n" "ビュー+権限 (アプリアカウント)" "${V:-?}" "$(jd "${V:-0}")"
echo
echo "  PostgreSQL 版と同じ結論である — パーティションは分離ではない。ただし MySQL で分離を与えるのは"
echo "  「ポリシー」ではなく**権限の境界**(ビューだけ与える / DB を分ける)だけである。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 5; then
echo "── ⑤ パーティション制約 — PostgreSQL にはない規則 ──"
echo "  テナントでパーティションしつつ PK を元のままにしようとすると:"
E2=$(qe "CREATE TABLE li_bad ($COLS, PRIMARY KEY (l_orderkey, l_linenumber)) ENGINE=InnoDB
         PARTITION BY LIST (l_nationkey) (PARTITION p0 VALUES IN (0));" | head -1)
echo "    PARTITION BY LIST (l_nationkey), PRIMARY KEY (l_orderkey, l_linenumber)"
echo "    → ${E2:-(成功した — 要確認)}"
q "DROP TABLE IF EXISTS li_bad" >/dev/null 2>&1
echo
echo "  → **パーティションキーはすべてのユニークキーに含まれなければならない。** だから MySQL で「テナントで"
echo "     パーティションする」という決定は自動的に「テナントを PK に入れる」という決定であり、InnoDB では"
echo "     それはすなわち ② の物理配置の変更である。3 つの決定が 1 つに束ねられている。"
echo "     PostgreSQL ではこの 3 つは互いに独立だった — パーティションしつつ PK をそのままにできる。"
echo "  → だから本スクリプトの B は A′ の上にしか作れなかった。選択肢がエンジンによって狭められた。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 6; then
echo "── ⑥ テナント移動 — PK を変える UPDATE は InnoDB では行の移動である ──"
CUST=$(q "SELECT o_custkey FROM li_a GROUP BY o_custkey ORDER BY count(*) DESC LIMIT 1")
CN=$(q "SELECT l_nationkey FROM li_a WHERE o_custkey=$CUST LIMIT 1")
CROWS=$(q "SELECT count(*) FROM li_a WHERE o_custkey=$CUST")
echo "  対象: 顧客 $CUST (国 $CN → $T_OTHER)、移す lineitem ${CROWS} 行"
echo
# 壁時計で 1 回ずつ測ってはならない — mysql クライアントの接続コストが約 25~30ms なので
# 4ms 程度の作業が丸ごと埋もれる(実際にそう測って 4 戦略が 29~37ms で全部同じに見えた)。
# EXPLAIN ANALYZE は 8.0 では UPDATE をサポートしない(<not executable by iterator executor>)。
# そこで**1 つの接続内で N 回繰り返し、サーバー時刻で割る** — 接続コストが償却される。
amort_ms() {  # $1 = UPDATE 文, $2 = 繰り返し回数 → 1 回あたり ms
  local U="$1" N="$2" f
  f=$(mktemp); { echo "SET @s=NOW(6);"
    for _ in $(seq "$N"); do echo "START TRANSACTION; $U; ROLLBACK;"; done
    echo "SELECT ROUND(TIMESTAMPDIFF(MICROSECOND,@s,NOW(6))/$N/1000,2);"; } > "$f"
  my tpch < "$f" 2>/dev/null | tail -1; rm -f "$f"
}
echo "  (a) 点の移動 — 顧客 1 人 (${CROWS} 行)。1 接続で 30 回繰り返して 1 回あたりの時間を出す:"
P_N=$(amort_ms  "UPDATE customer SET c_nationkey=$T_OTHER WHERE c_custkey=$CUST" 30)
P_A=$(amort_ms  "UPDATE li_a    SET l_nationkey=$T_OTHER WHERE o_custkey=$CUST" 30)
P_AC=$(amort_ms "UPDATE li_ac   SET l_nationkey=$T_OTHER WHERE o_custkey=$CUST" 30)
P_B=$(amort_ms  "UPDATE li_part SET l_nationkey=$T_OTHER WHERE o_custkey=$CUST" 30)
printf "    %-44s %8s ms\n" "N  正規化 — customer 1 行のみ"       "$P_N"
printf "    %-44s %8s ms\n" "A  非正規化 — セカンダリIDXのみ更新" "$P_A"
printf "    %-44s %8s ms\n" "A′ PK 先頭 — PK を変える"           "$P_AC"
printf "    %-44s %8s ms\n" "B  パーティション — パーティションを越える" "$P_B"
echo
BULKN=$(q "SELECT count(*) FROM li_a WHERE l_nationkey=$CN")
echo "  (b) 大量移行 — 国 $CN 全体(${BULKN} 行)を $T_OTHER へ。テナント統合・移行のシナリオ:"
NI_A=$(q "SELECT count(DISTINCT index_name)-1 FROM information_schema.statistics WHERE table_schema='tpch' AND table_name='li_a'")
NI_AC=$(q "SELECT count(DISTINCT index_name)-1 FROM information_schema.statistics WHERE table_schema='tpch' AND table_name='li_ac'")
M_BA=$(amort_ms "UPDATE li_a SET l_nationkey=$T_OTHER WHERE l_nationkey=$CN" 3)
printf "    %-44s %8s ms  (セカンダリIDX %s 個)\n" "A  非正規化" "$M_BA" "$NI_A"
M_BAC=$(amort_ms "UPDATE li_ac SET l_nationkey=$T_OTHER WHERE l_nationkey=$CN" 3)
printf "    %-44s %8s ms  (セカンダリIDX %s 個)\n" "A′ PK 先頭" "$M_BAC" "$NI_AC"
M_BB=$(amort_ms "UPDATE li_part SET l_nationkey=$T_OTHER WHERE l_nationkey=$CN" 3)
printf "    %-44s %8s ms  (セカンダリIDX %s 個)\n" "B  パーティション" "$M_BB" \
  "$(q "SELECT count(DISTINCT index_name)-1 FROM information_schema.statistics WHERE table_schema='tpch' AND table_name='li_part'")"
echo
echo "  行が実際にパーティションを越えるか:"
q "START TRANSACTION;
   UPDATE li_part SET l_nationkey=$T_OTHER WHERE o_custkey=$CUST;
   SELECT CONCAT('    p$T_OTHER に到着した行: ', count(*)) FROM li_part PARTITION (p$T_OTHER) WHERE o_custkey=$CUST;
   ROLLBACK;"
echo
BULK_RATIO=$(awk -v a="$M_BA" -v c="$M_BAC" 'BEGIN{ if(a+0>0) printf "%.2f", c/a; else print "?" }')
# ② の結果をここで断定しない。ONLY=6 で回すと ② は回っておらず、回っていたとしても
# A′ が勝ったかはそのとき測った S_RATIO が語る。「② で A′ が勝った」を固定文にすると
# A′ が負けた実行でもそのまま表示される。
if [ -n "${S_RATIO:-}" ] && awk -v r="$S_RATIO" 'BEGIN{exit !(r>1)}'; then
  echo "  解釈 — ② で A′ が勝った(${S_RATIO} 倍)その決定の請求書がここにある。ただし**規模によって異なる。**"
else
  echo "  解釈 — テナントを PK の先頭に置く(A′)決定の請求書がここにある。ただし**規模によって異なる。**"
fi
# (a) の文も測って書く。以前は「4 戦略が事実上同じ」が固定文になっていた。
# 直す際にもう一度間違えた — 「B が最も高い」に変えたら A′ 5.32 / B 5.31 の実行で
# そのまま表示された。**最大値が誰かも測る必要がある。** 仮定すると同じ失敗が繰り返される。
#
# そして N はここでも性質が異なる — customer 1 行しか触らないので構造的に最も安い。
# その N まで含めて「最大/最小の倍率」を語ると、A·A′·B 間の差が N に隠れる。
# 比較は**A·A′·B の 3 つの間で**行う。
read -r P_TOP P_SPREAD <<EOF
$(awk -v a="$P_A" -v c="$P_AC" -v b="$P_B" 'BEGIN{
  n=split("A A′ B", nm, " "); split(a" "c" "b, s, " ")
  mx=1; mn=1
  for (i=2;i<=3;i++){ if(s[i]+0>s[mx]+0) mx=i; if(s[i]+0<s[mn]+0) mn=i }
  printf "%s %.2f", nm[mx], (s[mn]+0>0 ? s[mx]/s[mn] : 0) }')
EOF
echo "   · (a) 点の移動 — N ${P_N} / A ${P_A} / A′ ${P_AC} / B ${P_B} ms。"
echo "     N は customer 1 行しか触らないので構造的に最も安い — 比較は A·A′·B の間で行う。"
if awk -v s="$P_SPREAD" 'BEGIN{exit !(s<1.3)}'; then
  echo "     3 つの最大/最小が ${P_SPREAD} 倍で**事実上同じである。** 100 行程度の作業では"
  echo "     PK を変えてもセカンダリインデックスを変えても差が出ない — ここで誇張してはならない。"
else
  echo "     3 つの最大/最小が ${P_SPREAD} 倍で、最も高いのは **${P_TOP}** である。"
  echo "     ただし絶対値が 1 桁 ms なので、この差で戦略を選ぶことはまれである — (b) を見ること。"
fi
# (b) も測って書く。ここには「A′ が A より遅く、セカンダリインデックスが 1 つ少ないのにそうだ」が
# 固定文になっていた。方向(A′>A)も、インデックス数の関係(A′<A)も**両方とも仮定**だった。両方測る。
echo "   · (b) 大量移行 — A ${M_BA} / A′ ${M_BAC} / B ${M_BB} ms (${BULKN} 行)。"
if awk -v r="${BULK_RATIO:-1}" 'BEGIN{exit !(r>1.1)}'; then
  echo "     **A′ が A より ${BULK_RATIO} 倍遅い。**"
  if [ "${NI_AC:-0}" -le "${NI_A:-0}" ]; then
    echo "     セカンダリインデックスが A ${NI_A} 個 / A′ ${NI_AC} 個と **A′ の方が少ないのに**そうだというのが核心である。"
  else
    echo "     ただしセカンダリインデックスが A ${NI_A} 個 / A′ ${NI_AC} 個なので**インデックス数でも説明がつく** —"
    echo "     この実行だけでは PK 変更のコストとインデックス数を切り分けられない。"
  fi
  echo "     InnoDB で PK を変える UPDATE はその場の修正ではなく、クラスタ化インデックスから"
  echo "     削除して入れ直す作業であり、その行を指していたセカンダリインデックスのエントリも新しい PK 値に直す必要がある。"
elif awk -v r="${BULK_RATIO:-1}" 'BEGIN{exit !(r<0.91)}'; then
  echo "     **A′ がむしろ A より速い(${BULK_RATIO} 倍)。** この実行では PK 変更のコストが"
  echo "     表に出なかった — 移した行が ${BULKN} 行と少ないか、セカンダリインデックス数の差"
  echo "     (A ${NI_A} 個 / A′ ${NI_AC} 個)がそれを覆い隠した可能性がある。方向をそのまま記録しておく。"
else
  echo "     2 つは事実上同じである(A′/A ${BULK_RATIO} 倍)。**この規模では PK 変更のコストは表に出なかった** —"
  echo "     ここで「大量移行で差がつく」と言えば、測定にないことを言うことになる。"
  echo "     SAMPLE を大きくするか、より大きなテナントを選んで測り直すこと。"
fi
echo "   → 検索のためにテナントを PK の先頭に置く決定は、**テナントがあまり変わらないとき**に正しい。"
echo "     tpcds の店舗なら良い選択だが、顧客の国のように動く軸なら"
if [ -n "${S_RATIO:-}" ]; then
  echo "     ② の利得(今回の実行 ${S_RATIO} 倍)と (b) のコスト(A′/A ${BULK_RATIO} 倍)を"
  echo "     ワークロードの比率で天秤にかける必要がある。"
else
  echo "     ② の利得と (b) のコスト(今回の実行 A′/A ${BULK_RATIO} 倍)をワークロードの比率で"
  echo "     天秤にかける必要がある。② も一緒に回せば(ONLY に 2 を入れる)その利得も一緒に表示される。"
fi
echo
fi

# ══════════════════════════════════════════════════════════════════════
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — 残しておく: li_a / li_ac / li_part / DB mt_n* / ビュー v_li / 関数 app_tenant / ロール mt_app"
else
  teardown
  L1=$(q "SELECT count(*) FROM information_schema.tables WHERE table_schema='tpch' AND table_name LIKE 'li\\_%'")
  L2=$(q "SELECT count(*) FROM information_schema.schemata WHERE schema_name LIKE 'mt\\_n%'")
  L3=$(q "SELECT count(*) FROM mysql.user WHERE user='mt_app'")
  echo "  実験オブジェクトを削除した (tpch の元データには触れていない)。"
  echo "  残った li_* ${L1} / mt_n* DB ${L2} / mt_app アカウント ${L3}   (すべて 0 であること)"
fi
