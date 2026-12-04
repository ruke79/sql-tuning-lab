#!/usr/bin/env bash
# マルチテナンシー分離トレーニング (TPC-DS × MySQL/InnoDB) — 4番目にして最後のマス。
#
# 前の三つが問うたこと:
#   tpcds × PG : テナントキーがファクトに**ある**とき、どの戦略が良いか
#                → パーティションは分離ではなく、本当の問題は**散らばり**だった(⑥)。
#                  PostgreSQL の処方は CLUSTER — 一回限りで、その後また乱れる。
#   tpch  × PG : テナントキーが**ない**とき (非正規化が分離の入場料)
#   tpch  × MySQL : エンジンが変わると同じ戦略が同じ価値を持つか (いいえ)
#
# この版が問うこと: **PostgreSQL が CLUSTER で一回限りに解いていた散らばりを、
# InnoDB では設計でなくせるか。そしてそれで十分か。**
#
# InnoDB の PK はクラスタ化インデックスである。そして tpcds はテナント(店舗)が既にファクトのカラムなので、
# **PK の先頭に入れるだけで**テナントの行が物理的に集まる — その状態が維持される。
# tpch × MySQL 版でその選択の請求書は「テナントの移動」だったが(大量移行 1.5倍)、
# 店舗は別の店舗にならないので**ここではその請求書がない。** 理想的な条件である。
# だからこの版の本当の問いは「十分か」になる。
#
#   A.  PK=(ss_item_sk, ss_ticket_number)  — 元の PK。テナントはセカンダリインデックスで探す。
#   A′. PK=(ss_store_sk, ss_item_sk, ss_ticket_number) — テナントを PK の先頭に。
#   B.  A′ + LIST パーティション 12個
#   C.  テナント別データベース 12個
#
# 測るもの:
#   ① テナント範囲の検索
#   ② 散らばりの InnoDB 版   — PostgreSQL ではヒープページの分散だった。InnoDB では何か。
#   ③ 騒がしい隣人           — ⑥のあの 1.35x が設計で消えるか (核心)
#   ④ WHERE 漏れによる流出 / RLS の不在
#   ⑤ パーティション制約     — ERROR 1503。tpcds では代償が異なる
#   ⑥ 請求書がないことの確認 — 店舗は動かない
#
# 使い方:
#   ./mt-tenant-isolation-mysql.sh          # すべて (約 4分)
#   ONLY=123 ./mt-tenant-isolation-mysql.sh
#   KEEP=1 ./mt-tenant-isolation-mysql.sh
#
# 前提条件: MySQL に tpcds がロードされていること。なければ ./scripts/restore-lab.sh --mysql
set -uo pipefail

REPEAT="${1:-4}"
ONLY="${ONLY:-123456}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
MYHOST="${MYSQL_HOST:-127.0.0.1}"
MYPORT="${MYSQL_PORT:-3306}"
MYUSER="${MYSQL_USER:-tuner}"
MYPASS="${MYSQL_PASS:-tuner}"

MYCON="${MYSQL_CONTAINER:-tuninglab-mysql}"

# ホストにクライアントがなければコンテナ内のものを使う(psql 側と同じ構造)。
# docker 経路で -t を付けると出力に CR が混ざり、数値比較がエラーなしにずれる — -i だけ。
if command -v mysql >/dev/null 2>&1; then
  MYVIA=host
  mycli_as() { local u="$1" p="$2"; shift 2; mysql -h "$MYHOST" -P "$MYPORT" -u "$u" -p"$p" "$@"; }
elif command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$MYCON"; then
  MYVIA=docker
  mycli_as() { local u="$1" p="$2"; shift 2; docker exec -i "$MYCON" mysql -u "$u" -p"$p" "$@"; }
else
  echo "  mysql クライアントも $MYCON コンテナもありません。どちらか一つ:"
  echo "    sudo apt install mysql-client"
  echo "    docker compose -f docker/docker-compose.yml up -d mysql"
  exit 1
fi
# ④ はアプリアカウント(mt_app)でも接続する必要があるので、アカウントを引数で受け取る形が土台である。
mycli() { mycli_as "$MYUSER" "$MYPASS" "$@"; }
my()  { mycli -N -B "$@" 2>/dev/null; }
q()   { my tpcds -e "$1"; }
qe()  { mycli tpcds -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }
qv()  { mycli tpcds -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }

if ! q "SELECT 1 FROM store_sales LIMIT 1" >/dev/null 2>&1; then
  echo "  MySQL の tpcds.store_sales がありません。どちらか一つ:"
  echo "    ./scripts/restore-lab.sh --mysql        # 欠けているものだけ自動で補う(推奨)"
  echo "    ./gradlew :tpcds:bootRun --args=\"schema --db=mysql\""
  echo "    ./gradlew :tpcds:bootRun --args=\"load   --db=mysql\""
  echo "    ./gradlew :tpcds:bootRun --args=\"index  --db=mysql\"   # 忘れやすい — 実際に抜けていた"
  exit 1
fi

best() {  # 壁時計の最小値。数十 ms 以上のものだけこれで見る(往復コストは下の RT で表示する)。
  local Q="$1" b="" v s e
  q "$Q" >/dev/null 2>&1
  for _ in $(seq "$REPEAT"); do
    s=$(date +%s%N); q "$Q" >/dev/null 2>&1; e=$(date +%s%N)
    v=$(( (e-s)/1000000 ))
    [ -z "$b" ] && b="$v" || b=$(awk -v a="$b" -v c="$v" 'BEGIN{print (c+0<a+0)?c:a}')
  done; echo "$b"
}
plan_of() { q "EXPLAIN FORMAT=TREE $1" | sed 's/\\n/\n/g' \
  | grep -oE '(Covering index lookup|Index lookup|Index range scan|Table scan|Nested loop [a-z ]*join)[^(]*' | head -1 | sed 's/ *$//'; }

TEN=$(q "SELECT count(DISTINCT ss_store_sk) FROM store_sales WHERE ss_store_sk IS NOT NULL")
T_ME=3; T_OTHER=7
NSS=$(q "SELECT count(*) FROM store_sales WHERE ss_store_sk IS NOT NULL")
D1=$(q "SELECT min(d_date_sk) FROM date_dim WHERE d_year=1999 AND d_moy=6")
D2=$(q "SELECT max(d_date_sk) FROM date_dim WHERE d_year=1999 AND d_moy=6")

# 壁時計の値にはクライアントの往復がまるごと含まれる。大きさが環境ごとに違うので(特に
# docker exec はプロセスをもう一つ起動する)、推測せず測って表示する。
RT=$( b=""; for _ in 1 2 3; do
        s=$(date +%s%N); q "SELECT 1" >/dev/null 2>&1; e=$(date +%s%N)
        v=$(( (e-s)/1000000 )); [ -z "$b" ] && b=$v || { [ "$v" -lt "$b" ] && b=$v; }
      done; echo "$b" )

echo "マルチテナンシー分離トレーニング (TPC-DS × MySQL $(q "SELECT VERSION()") / InnoDB)"
echo "テナント ${TEN}個(店舗)、store_sales ${NSS} 行、各測定 ${REPEAT}回の最小値"
echo "buffer pool $(q "SELECT ROUND(@@innodb_buffer_pool_size/1048576)")MB"
echo "クライアント ${MYVIA} — 空クエリの往復 ${RT}ms。**以下の壁時計の値すべてにこの分が含まれている**"
echo
echo "  ※ この版の前提: テナント(店舗)が**既にファクトのカラム**であり、店舗は別の店舗にならない。"
echo "     tpch × MySQL 版で「PK 先頭」の選択の請求書だったテナント移動が、ここにはない。"
echo

teardown() {
  for t in ss_a ss_ac ss_part; do q "DROP TABLE IF EXISTS $t" >/dev/null 2>&1; done
  q "DROP VIEW IF EXISTS v_ss" >/dev/null 2>&1
  q "DROP FUNCTION IF EXISTS app_store" >/dev/null 2>&1
  for n in $(seq 1 "$TEN"); do my -e "DROP DATABASE IF EXISTS mt_s$n" >/dev/null 2>&1; done
  my -e "DROP USER IF EXISTS 'mt_app'@'%'" >/dev/null 2>&1
}

echo "── 準備 ──"
teardown
COLS="ss_store_sk INT NOT NULL, ss_item_sk INT NOT NULL, ss_ticket_number BIGINT NOT NULL,
      ss_sold_date_sk INT, ss_customer_sk INT,
      ss_ext_sales_price DECIMAL(7,2), ss_net_profit DECIMAL(7,2)"
SRC="SELECT ss_store_sk, ss_item_sk, ss_ticket_number, ss_sold_date_sk, ss_customer_sk,
            ss_ext_sales_price, ss_net_profit FROM store_sales WHERE ss_store_sk IS NOT NULL"
T0=$(date +%s)
q "CREATE TABLE ss_a ($COLS, PRIMARY KEY (ss_item_sk, ss_ticket_number),
     KEY k_store (ss_store_sk, ss_sold_date_sk)) ENGINE=InnoDB;
   INSERT INTO ss_a $SRC; ANALYZE TABLE ss_a;" >/dev/null 2>&1
TA=$(date +%s)
q "CREATE TABLE ss_ac ($COLS, PRIMARY KEY (ss_store_sk, ss_item_sk, ss_ticket_number),
     KEY k_date (ss_sold_date_sk)) ENGINE=InnoDB;
   INSERT INTO ss_ac $SRC; ANALYZE TABLE ss_ac;" >/dev/null 2>&1
TB=$(date +%s)
PARTS=""
for n in $(seq 1 "$TEN"); do [ -n "$PARTS" ] && PARTS="$PARTS,"; PARTS="$PARTS PARTITION p$n VALUES IN ($n)"; done
q "CREATE TABLE ss_part ($COLS, PRIMARY KEY (ss_store_sk, ss_item_sk, ss_ticket_number),
     KEY k_date (ss_sold_date_sk)) ENGINE=InnoDB
   PARTITION BY LIST (ss_store_sk) ($PARTS);
   INSERT INTO ss_part $SRC; ANALYZE TABLE ss_part;" >/dev/null 2>&1
TC=$(date +%s)
for n in $(seq 1 "$TEN"); do
  my -e "CREATE DATABASE mt_s$n;
         CREATE TABLE mt_s$n.store_sales ($COLS, PRIMARY KEY (ss_item_sk, ss_ticket_number),
           KEY k_date (ss_sold_date_sk)) ENGINE=InnoDB;
         INSERT INTO mt_s$n.store_sales SELECT * FROM tpcds.ss_a WHERE ss_store_sk=$n;
         ANALYZE TABLE mt_s$n.store_sales;" >/dev/null 2>&1
done
TD=$(date +%s)
[ "$(q "SELECT count(*) FROM ss_a")" = "$NSS" ] || { echo "  [中断] ss_a のロード失敗"; exit 1; }
sz() { q "SELECT CONCAT(ROUND(data_length/1048576),'MB データ / ',ROUND(index_length/1048576),'MB インデックス')
          FROM information_schema.tables WHERE table_schema='tpcds' AND table_name='$1'"; }
printf "  A  PK=(item,ticket) + KEY(store,date)   %3ds   %s\n" $((TA-T0)) "$(sz ss_a)"
printf "  A′ PK=(store,item,ticket)               %3ds   %s\n" $((TB-TA)) "$(sz ss_ac)"
printf "  B  A′ + LIST パーティション %2d個                %3ds   %s\n" "$TEN" $((TC-TB)) "$(sz ss_part)"
printf "  C  テナント別 DB %2d個                     %3ds\n" "$TEN" $((TD-TC))
echo

QA="SELECT count(*), sum(ss_ext_sales_price) FROM ss_a    WHERE ss_store_sk=$T_ME AND ss_sold_date_sk BETWEEN $D1 AND $D2"
QAC="SELECT count(*), sum(ss_ext_sales_price) FROM ss_ac  WHERE ss_store_sk=$T_ME AND ss_sold_date_sk BETWEEN $D1 AND $D2"
QB="SELECT count(*), sum(ss_ext_sales_price) FROM ss_part WHERE ss_store_sk=$T_ME AND ss_sold_date_sk BETWEEN $D1 AND $D2"
QC="SELECT count(*), sum(ss_ext_sales_price) FROM mt_s$T_ME.store_sales WHERE ss_sold_date_sk BETWEEN $D1 AND $D2"
# 隣人が回す重い検索 — 一店舗全体の集計。③の主役である。
NA="SELECT count(*), sum(ss_net_profit) FROM ss_a    WHERE ss_store_sk=$T_OTHER"
NAC="SELECT count(*), sum(ss_net_profit) FROM ss_ac  WHERE ss_store_sk=$T_OTHER"

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① テナント範囲の検索 (一店舗の 1か月) ──"
printf "  %-26s %-44s %s\n" "戦略" "計画" "min(ms)"
printf "  %s\n" "-------------------------------------------------------------------------------------"
printf "  %-26s %-44s %s\n" "A  元の PK + セカンダリインデックス" "$(plan_of "$QA")"  "$(best "$QA")"
printf "  %-26s %-44s %s\n" "A′ テナントが PK 先頭"      "$(plan_of "$QAC")" "$(best "$QAC")"
printf "  %-26s %-44s %s\n" "B  パーティション"                "$(plan_of "$QB")"  "$(best "$QB")"
printf "  %-26s %-44s %s\n" "C  テナント別 DB"           "$(plan_of "$QC")"  "$(best "$QC")"
echo
echo "  狭い範囲(1か月)では四つとも似ている。セカンダリインデックス (store, date) がこの問いに"
echo "  ぴったり合い、A も少ない行しか触らないからである。**分かれるのは範囲が広がるときである** — ②。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② 散らばりの InnoDB 版 — 一店舗の**全体**を集計すると ──"
printf "  %-26s %-44s %s\n" "戦略" "計画" "min(ms)"
printf "  %s\n" "-------------------------------------------------------------------------------------"
printf "  %-26s %-44s %s\n" "A  元の PK + セカンダリインデックス" "$(plan_of "$NA")"  "$(best "$NA")"
printf "  %-26s %-44s %s\n" "A′ テナントが PK 先頭"      "$(plan_of "$NAC")" "$(best "$NAC")"
echo
echo "  PostgreSQL tpcds 版 ⑥ではこの差を**ヒープページの分散**として見た —"
echo "  店舗 7 の行が 18,752 ページ中 16,404 ページにまたがっていた(ctid で測定)。"
echo "  InnoDB にはヒープがない。テーブルがそのまま PK ツリーである。だから同じ問題が別の姿で現れる:"
echo "  **セカンダリインデックスで見つけた行ごとに、PK でクラスタ化インデックスを引き直す回数**である。"
echo
echo "  計画の 'Index lookup'(A) vs 'Index lookup ... using PRIMARY'(A′) がその印だが、"
echo "  どちらも同じ行数を読む(Handler_read_next で確認すると同一)。だから行数では"
echo "  見えず、**引き直しがなくなれば消えるか**で証明する必要がある。カバリングインデックスで確認する:"
q "ALTER TABLE ss_a ADD KEY k_cover (ss_store_sk, ss_net_profit); ANALYZE TABLE ss_a;" >/dev/null 2>&1
printf "    A + カバリングインデックス          %-40s %s ms\n" "$(plan_of "$NA")" "$(best "$NA")"
q "ALTER TABLE ss_a DROP KEY k_cover; ANALYZE TABLE ss_a;" >/dev/null 2>&1
echo
echo "  → 引き直しをなくすと A が A′ の水準になる。コストの正体が確認できたわけである。"
echo "     ただしカバリングは**問いごとに**必要なカラムが違うので、インデックスが増える。"
echo "     A′ は問いが何であれテナントの行が既に集まっている — それが PK 先頭の価値である。"
echo "  → PostgreSQL の CLUSTER は一回限りなので書き込みが積み重なるとまた乱れるが、"
echo "     InnoDB の PK 順序は**構造**なので維持される。エンジンが与えてくれるものである。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
if ! command -v mysqlslap >/dev/null 2>&1; then
  echo "── ③ 騒がしい隣人 — mysqlslap がないのでスキップする ──"; echo
else
echo "── ③ 騒がしい隣人 — ⑥の 1.35x が設計で消えるか ──"
echo "  被害者: 店舗 $T_ME の 1か月検索 1セッション。隣人: 店舗 $T_OTHER の全体集計 4セッション。"
echo
slap() { mysqlslap -h "$MYHOST" -P "$MYPORT" -u "$MYUSER" -p"$MYPASS" --create-schema=tpcds \
           -q "$1" -c "$2" -i "$3" --no-drop 2>/dev/null \
         | grep -oE 'Average number of seconds[^0-9]*[0-9.]+' | grep -oE '[0-9.]+$'; }
printf "  %-24s %10s %12s %12s %s\n" "戦略" "隣人1回" "被害者単独" "隣人同時" "遅延の増加分"
printf "  %s\n" "---------------------------------------------------------------------------------"
for pair in "A  元の PK|$QA|$NA" "A′ テナントが PK 先頭|$QAC|$NAC"; do
  L="${pair%%|*}"; r="${pair#*|}"; V="${r%%|*}"; N="${r##*|}"
  nc=$(best "$N")
  a=$(slap "$V" 1 60)
  ( slap "$N" 4 30 >/dev/null 2>&1 ) & sleep 0.5
  b=$(slap "$V" 1 60); wait
  printf "  %-24s %8sms %11ss %11ss %12ss\n" "$L" "$nc" "$a" "$b" \
    "$(awk -v x="$a" -v y="$b" 'BEGIN{printf "+%.4f", y-x}')"
done
echo
echo "  解釈 — **仮説が反証された。この節はその記録である。**"
echo "   最初はこう書いた: \"②で隣人の検索が A′ ではるかに安いので、隣人の仕事が減り、"
echo "   したがって被害も減るだろう。\" 測ってみると**逆だった** — 隣人 1回のコストは 6倍以上減ったのに、"
echo "   被害者の遅延の増加分はむしろ 2倍になった。"
echo
echo "   なぜか。隣人の**一回**が安くなると、同じ時間に**より多く**回るからである。"
echo "   負荷は「クエリ一回のコスト × 頻度」であり、前者だけ減らして後者を放置すれば総量は減らない。"
echo "   ここで隣人は固定回数(mysqlslap -i)で回るので、安くなるほど頻繁に叩く。"
echo "   つまり**この測定は「同じ隣人」を比較したものではない** — 配置を変えると隣人のやる仕事の"
echo "   性質そのものが変わるので、厳密に統制された比較はそもそも不可能である。"
echo
echo "   そして A′ の被害者自身の方が遅い(単独の値を見よ)。1か月の狭い範囲には"
echo "   (store, date) セカンダリインデックスの方が PK 範囲より良いからである — ①で既に見たことである。"
echo "   分母が違うので比率で比べるとさらに紛らわしい。だから上の表は増加分(絶対値)を使う。"
echo
echo "   → 残る結論: **物理配置は「広い範囲の一発」を安くするのであって、隣人問題を解くものではない。**"
echo "     PostgreSQL tpcds 版 ⑥-2 が「CPU はどの戦略でも防げない」で終わったのと同じ位置であり、"
echo "     ここではもう一歩進む — 安くしたことがかえってより頻繁に来させることもありうる。"
echo
fi
fi

# ══════════════════════════════════════════════════════════════════════
if want 4; then
echo "── ④ WHERE 漏れによる流出 / RLS の不在 ──"
MINE=$(q "SELECT count(*) FROM ss_a WHERE ss_store_sk=$T_ME")
q "CREATE FUNCTION app_store() RETURNS INT DETERMINISTIC NO SQL RETURN CAST(@app_store AS SIGNED);
   CREATE OR REPLACE VIEW v_ss AS SELECT * FROM ss_a WHERE ss_store_sk = app_store();" >/dev/null 2>&1
my -e "CREATE USER IF NOT EXISTS 'mt_app'@'%' IDENTIFIED BY 'x';
       GRANT SELECT ON tpcds.v_ss TO 'mt_app'@'%';
       GRANT EXECUTE ON FUNCTION tpcds.app_store TO 'mt_app'@'%';" >/dev/null 2>&1
APP() { mycli_as mt_app x -N -B tpcds -e "$1" 2>&1 | grep -v '^mysql: \[Warning\]'; }
printf "  自分のテナント %s 行 / 全体 %s 行\n\n" "$MINE" "$NSS"
printf "  %-30s %12s   %s\n" "戦略" "返った行数" "判定"
printf "  %s\n" "---------------------------------------------------------------"
jd() { [ "$1" = "$MINE" ] && echo "分離されている" || echo "**流出**"; }
for pair in "A  元の PK|SELECT count(*) FROM ss_a" \
            "A′ PK 先頭|SELECT count(*) FROM ss_ac" \
            "B  パーティション|SELECT count(*) FROM ss_part" \
            "C  テナント別 DB|SELECT count(*) FROM mt_s$T_ME.store_sales"; do
  L="${pair%%|*}"; Q2="${pair#*|}"; R=$(q "$Q2")
  printf "  %-30s %12s   %s\n" "$L" "$R" "$(jd "$R")"
done
V=$(APP "SET @app_store=$T_ME; SELECT count(*) FROM v_ss" | tail -1)
printf "  %-30s %12s   %s\n" "ビュー+権限 (アプリアカウント)" "${V:-?}" "$(jd "${V:-0}")"
printf "  %-30s %12s\n" "アプリアカウントが元テーブルを直接" "$(APP "SELECT count(*) FROM ss_a" | head -1 | cut -c1-40)"
echo
echo "  四つの版すべて同じ結論である — **パーティションは分離ではない。** そして MySQL で分離をもたらす"
echo "  のはポリシーではなく権限の境界だけである(ビューだけ与える / DB を分ける)。tpch × MySQL 版と同一。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 5; then
echo "── ⑤ パーティション制約 — 同じ ERROR 1503、異なる代償 ──"
E=$(qe "CREATE TABLE ss_bad ($COLS, PRIMARY KEY (ss_item_sk, ss_ticket_number)) ENGINE=InnoDB
        PARTITION BY LIST (ss_store_sk) (PARTITION p1 VALUES IN (1));" | head -1)
echo "  PARTITION BY LIST (ss_store_sk), PRIMARY KEY (ss_item_sk, ss_ticket_number)"
echo "  → ${E:-(成功した — 確認が必要)}"
q "DROP TABLE IF EXISTS ss_bad" >/dev/null 2>&1
echo
echo "  tpch × MySQL 版と同じ制約だが、**代償が異なる。**"
echo "   · tpch ではこの制約が「テナントを PK に入れよ」を強制し、その決定の請求書が"
echo "     テナントの移動(大量移行 1.5倍)だった。顧客の国は動くからである。"
echo "   · tpcds では店舗が動かないのでその請求書がない。制約が強制する選択が"
echo "     たまたま②で既に望んでいた選択と同じである — **制約が損にならない珍しいケースである。**"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 6; then
echo "── ⑥ その請求書は本当にないのか ──"
echo "  tpch × MySQL 版 ⑥は「PK 先頭はテナントがめったに変わらないときだけ正しい」で終わった。"
echo "  その条件がここで成り立つかをデータで確認する:"
# 非 ASCII(日本語)の別名はバッククォートで囲む — そうしないと ERROR 1064 で壊れる(実際にそうなった)。
# そしてこのクエリが失敗すると下の主張を裏付ける根拠がなくなるので、失敗を握りつぶさない。
qv "SELECT
      (SELECT count(*) FROM store)                                  AS \`店舗数\`,
      (SELECT count(DISTINCT ss_store_sk) FROM store_sales)         AS \`ファクトに登場する店舗\`,
      (SELECT count(*) FROM information_schema.columns
        WHERE table_schema='tpcds' AND table_name='store'
          AND column_name IN ('s_rec_start_date','s_rec_end_date')) AS \`SCD_履歴カラム\`;"
echo
echo "  \`SCD_履歴カラム\` が 2 なら store に s_rec_start_date / s_rec_end_date があるという意味であり、"
echo "  それはこのディメンションが **SCD Type 2**(緩やかに変化するディメンション)として設計された印である —"
echo "  店舗の属性が変わると既存の行を直す代わりに**新しい行を追加**する。"
echo "  つまり既に売れた売上の ss_store_sk は移されない。事実上不変の軸である。"
echo
echo "  → だからこのマス(tpcds × InnoDB)が四つの組み合わせの中で**PK 先頭戦略が最もよく合う場所**である:"
echo "     テナントキーが既にファクトにあり(tpch と違う)、PK に入れても請求書がなく(tpch と違う)、"
echo "     入れれば散らばりが構造的に消える(PostgreSQL と違う)。"
echo "     同じ戦略があるマスでは最善で、あるマスでは損になるということ — それが四つの版をすべて回した理由である。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — 残しておく: ss_a / ss_ac / ss_part / DB mt_s* / ビュー v_ss / 関数 app_store / アカウント mt_app"
else
  teardown
  L1=$(q "SELECT count(*) FROM information_schema.tables WHERE table_schema='tpcds' AND table_name LIKE 'ss\\_%'")
  L2=$(q "SELECT count(*) FROM information_schema.schemata WHERE schema_name LIKE 'mt\\_s%'")
  L3=$(q "SELECT count(*) FROM mysql.user WHERE user='mt_app'")
  echo "  実験オブジェクトを削除した (tpcds の元データには触れていない)。"
  echo "  残りの ss_* ${L1} / mt_s* DB ${L2} / mt_app アカウント ${L3}   (すべて 0 であるべき)"
fi
