#!/usr/bin/env bash
# §T-9 拡張: 非正規化をトリガで自動同期し、そのオーバーヘッドを測る。
#
# Dan Tow 10章は非正規化を「他に方法がないときだけ」と釘を刺しつつ、こう付け加える —
# 「厳密に設計されたトリガで自動同期すれば機能的には安全だ。ただしタダではない:
#  ディスクを使い、同期トリガを発火させるべきすべての INSERT/UPDATE/DELETE を遅くする。」
#
# このスクリプトはその一文を数字に変える。
#   1) 同期可能な形で非正規化テーブルを作る (元のキーを必ず含める)
#   2) トリガ3種を付ける (lineitem 自体 / orders 伝播 / customer 伝播)
#   3) 4種類の変更が正確に伝播するかを検証する
#   4) トリガ ON/OFF を交互にして書き込みオーバーヘッドを測る
#   5) コミットするワークロードの後、ドリフトが0かを確認する
#
# 注意: t9-preaggregation.sh の lineitem_denorm には l_linenumber がない。
#       参照専用なら関係ないが、行を特定できないので同期は不可能である。
#       非正規化テーブルには元のキーを必ず一緒に持ってこなければならない — このスクリプトがその形である。
#
# 使い方:
#   ./t9-trigger-sync.sh          # デフォルト 6ラウンド。終わるとトリガ・denorm・実験行を**自分で消す**
#   ./t9-trigger-sync.sh 10
#   KEEP=1 ./t9-trigger-sync.sh   # 残しておく (§T-9 の後続の節が denorm を使う)
#
# ⚠️ このスクリプトが付けるトリガは lineitem・orders・customer の**すべての書き込み**で発火する。
#    残ると以降のすべての測定が**エラーなしに**変わる。だからデフォルトは自動後片付けである。
#
# 前提条件: schema → load → index 完了
set -uo pipefail

ROUNDS="${1:-6}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

# work_mem — 大きなハッシュ・ソートがディスクに溢れないよう、**このスクリプトが開くセッションだけに**かける。
# PGOPTIONS は libpq の環境変数なので psql と pgbench の両方に渡る。
# サーバーのデフォルト値には触れない — 他の実習の測定条件を変えないためである。
#
# work_mem は**あらかじめ確保する量ではなく上限**である。溢れることがなければ上げても
# 何も起きず(200万行 tpcds・SF=0.5 tpch で 64MB と 4GB が同一)、
# **超えた瞬間から支配的になる** — ハッシュがディスクに流れ、コストが階段状に跳ねる。
# その境界は思ったより低い: t7 の UNION はファクト200万行あたり約 28.7MB を使うので、
# デフォルト 64MB を超える地点は約 457万行である(億単位ではない)。
# 溢れているかは EXPLAIN の 'Batches: N(N>1)' / 'Disk Usage' で判別する。
#
# ただし演算ノードごと・並列ワーカーごとにかかるので、RAM の小さいマシンでは低めにすること:
#   WORK_MEM=512MB ./<script>.sh
WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"

if command -v psql >/dev/null 2>&1; then
  PSQL() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q "$@"; }
else
  PSQL() { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -X -q "$@"; }
fi
sql()  { PSQL -tAc "$1"; }
sqlv() { PSQL -c "$1"; }

# ── 規模ガード ──────────────────────────────────────────────────────────
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_scale-guard.inc"
scale_guard "$(sql "SELECT count(*) FROM lineitem")" 2 "$0"
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_abort-trap.inc"

echo "§T-9 トリガ同期 — ${ROUNDS}ラウンド"
echo

# ── 1) 同期可能な非正規化テーブル (元のキーを含む) ───────────────────
echo "── 非正規化テーブル構築 (l_linenumber を含む — 同期に必須) ──"
sql "SET client_min_messages=warning; DROP TABLE IF EXISTS lineitem_denorm CASCADE;" >/dev/null 2>&1
sql "CREATE TABLE lineitem_denorm (
       l_orderkey BIGINT NOT NULL, l_linenumber INTEGER NOT NULL,
       l_extendedprice DECIMAL(15,2) NOT NULL, l_discount DECIMAL(15,2) NOT NULL,
       l_shipdate DATE NOT NULL, c_mktsegment CHAR(10) NOT NULL,
       o_orderdate DATE NOT NULL, o_shippriority INTEGER NOT NULL,
       CONSTRAINT pk_ld PRIMARY KEY (l_orderkey, l_linenumber));" >/dev/null 2>&1
sql "INSERT INTO lineitem_denorm
     SELECT l.l_orderkey, l.l_linenumber, l.l_extendedprice, l.l_discount, l.l_shipdate,
            c.c_mktsegment, o.o_orderdate, o.o_shippriority
     FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                     JOIN customer c ON o.o_custkey=c.c_custkey;" >/dev/null 2>&1
sql "CREATE INDEX idx_ld_filters ON lineitem_denorm (c_mktsegment, o_orderdate, l_shipdate);
     ANALYZE lineitem_denorm;" >/dev/null 2>&1
echo "  行数: $(sql 'SELECT count(*) FROM lineitem_denorm')"
echo

# ── 2) トリガ3種 ─────────────────────────────────────────────────────
echo "── トリガ設置 ──"
PSQL >/dev/null 2>&1 <<'EOSQL'
CREATE OR REPLACE FUNCTION sync_li() RETURNS trigger AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    DELETE FROM lineitem_denorm WHERE l_orderkey=OLD.l_orderkey AND l_linenumber=OLD.l_linenumber;
    RETURN OLD;
  END IF;
  IF TG_OP='UPDATE' THEN
    DELETE FROM lineitem_denorm WHERE l_orderkey=OLD.l_orderkey AND l_linenumber=OLD.l_linenumber;
  END IF;
  -- 継承列を埋めるには結合ツリーを遡らなければならない (ここが最も高くつく部分)
  INSERT INTO lineitem_denorm
  SELECT NEW.l_orderkey, NEW.l_linenumber, NEW.l_extendedprice, NEW.l_discount, NEW.l_shipdate,
         c.c_mktsegment, o.o_orderdate, o.o_shippriority
    FROM orders o JOIN customer c ON o.o_custkey=c.c_custkey
   WHERE o.o_orderkey=NEW.l_orderkey;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sync_ord() RETURNS trigger AS $$
BEGIN
  IF NEW.o_orderdate IS DISTINCT FROM OLD.o_orderdate
     OR NEW.o_shippriority IS DISTINCT FROM OLD.o_shippriority THEN
    UPDATE lineitem_denorm SET o_orderdate=NEW.o_orderdate, o_shippriority=NEW.o_shippriority
     WHERE l_orderkey=NEW.o_orderkey;
  END IF;
  IF NEW.o_custkey IS DISTINCT FROM OLD.o_custkey THEN
    UPDATE lineitem_denorm d SET c_mktsegment=c.c_mktsegment FROM customer c
     WHERE c.c_custkey=NEW.o_custkey AND d.l_orderkey=NEW.o_orderkey;
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sync_cust() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
     WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=NEW.c_custkey);
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS t_sync_li ON lineitem;
DROP TRIGGER IF EXISTS t_sync_ord ON orders;
DROP TRIGGER IF EXISTS t_sync_cust ON customer;
CREATE TRIGGER t_sync_li   AFTER INSERT OR UPDATE OR DELETE ON lineitem FOR EACH ROW EXECUTE FUNCTION sync_li();
CREATE TRIGGER t_sync_ord  AFTER UPDATE ON orders   FOR EACH ROW EXECUTE FUNCTION sync_ord();
CREATE TRIGGER t_sync_cust AFTER UPDATE ON customer FOR EACH ROW EXECUTE FUNCTION sync_cust();
EOSQL
sqlv "SELECT tgrelid::regclass AS テーブル, tgname AS トリガ FROM pg_trigger WHERE tgname LIKE 't_sync%' ORDER BY 1;"

# ── 3) 正確性の検証 (すべて ROLLBACK) ────────────────────────────────────
echo "── 正確性の検証 ──"
PSQL <<'EOSQL'
BEGIN;
UPDATE customer SET c_mktsegment='MACHINERY' WHERE c_custkey=1;
SELECT 'customer 伝播' AS 検証, count(*) FILTER (WHERE c_mktsegment='MACHINERY') AS 反映, count(*) AS 対象
  FROM lineitem_denorm WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=1);
ROLLBACK;
BEGIN;
UPDATE orders SET o_orderdate=date '1999-12-31' WHERE o_orderkey=1;
SELECT 'orders 伝播' AS 検証, count(*) FILTER (WHERE o_orderdate=date '1999-12-31') AS 反映, count(*) AS 対象
  FROM lineitem_denorm WHERE l_orderkey=1;
ROLLBACK;
BEGIN;
DELETE FROM lineitem WHERE l_orderkey=1 AND l_linenumber=1;
SELECT 'lineitem DELETE' AS 検証, count(*) AS 残行_0であるべき FROM lineitem_denorm WHERE l_orderkey=1 AND l_linenumber=1;
ROLLBACK;
EOSQL
echo

# ── 4) オーバーヘッド測定 (トリガ ON/OFF 交互) ─────────────────────────────
run_ops(){
  if [ "$1" = "on" ]; then EN="ENABLE"; else EN="DISABLE"; fi
  PSQL 2>/dev/null <<EOF | grep -E "^Time:" | grep -oE "[0-9]+\.[0-9]+" | tail -n +2 | head -5
ALTER TABLE lineitem $EN TRIGGER t_sync_li;
ALTER TABLE orders $EN TRIGGER t_sync_ord;
ALTER TABLE customer $EN TRIGGER t_sync_cust;
BEGIN; UPDATE customer SET c_mktsegment='MACHINERY' WHERE c_custkey=1; ROLLBACK;
\timing on
BEGIN;
UPDATE customer SET c_mktsegment='MACHINERY' WHERE c_custkey=2;
UPDATE orders   SET o_shippriority=9 WHERE o_orderkey=1;
UPDATE lineitem SET l_discount=0.09 WHERE l_orderkey=1 AND l_linenumber=1;
DELETE FROM lineitem WHERE l_orderkey=2;
INSERT INTO lineitem SELECT l_orderkey,l_partkey,l_suppkey,l_linenumber+90,l_quantity,l_extendedprice,
       l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,l_receiptdate,
       l_shipinstruct,l_shipmode,l_comment FROM lineitem WHERE l_orderkey <= 300;
ROLLBACK;
EOF
}
run_ops off >/dev/null; run_ops on >/dev/null   # ウォームアップ
LBL=(cust ord li_upd li_del li_ins); declare -A OFF ON
echo "── オーバーヘッド測定 (${ROUNDS}ラウンド交互) ──"
for r in $(seq 1 "$ROUNDS"); do
  i=0; while read -r t; do [ -n "$t" ] && OFF[${LBL[$i]}]="${OFF[${LBL[$i]}]:-} $t" && i=$((i+1)); done < <(run_ops off)
  i=0; while read -r t; do [ -n "$t" ] && ON[${LBL[$i]}]="${ON[${LBL[$i]}]:-} $t"  && i=$((i+1)); done < <(run_ops on)
  printf "."
done; echo; echo
mn(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|head -1; }
printf "%-34s %11s %11s %9s\n" "作業 (伝播ファンアウト)" "トリガOFF" "トリガON" "倍率"
printf "%s\n" "------------------------------------------------------------------------"
# 倍率を集めながら**範囲も一緒に計算する。** 以前は表の下の解釈文に「1.5~3.2倍」が
# 埋め込まれていて、SF=10 で実測が 1.3~4.4倍と出ても同じ文を出力していた。
# 測定しておいて結論を固定すると、表と解説が食い違う — 測ってから書く。
RMIN=""; RMAX=""; FLOOR=""
# psql \timing で 0.1ms 未満を測ると、文の実行より計測・往復の分が大きくなる。その区間の
# 値同士で割った倍率は「小さい数をさらに小さい数で割ったもの」なので信頼できない — 印を付ける。
FLOOR_MS=0.1
row(){ a=$(mn "${OFF[$1]}"); b=$(mn "${ON[$1]}")
  local rt mark=""
  rt=$(awk -v x=$a -v y=$b 'BEGIN{if(x>0)printf "%.1f",y/x; else print "0"}')
  if awk -v x="$a" -v f="$FLOOR_MS" 'BEGIN{exit !(x<f)}'; then mark="†"; FLOOR="$FLOOR $2"; fi
  [ -z "$RMIN" ] && RMIN="$rt" || RMIN=$(awk -v a="$RMIN" -v b="$rt" 'BEGIN{print (b<a)?b:a}')
  [ -z "$RMAX" ] && RMAX="$rt" || RMAX=$(awk -v a="$RMAX" -v b="$rt" 'BEGIN{print (b>a)?b:a}')
  printf "%-34s %8s ms %8s ms %7s倍%s\n" "$2" "$a" "$b" "$rt" "$mark"; }
row cust   "customer 1行 UPDATE (→38行)"
row ord    "orders 1行 UPDATE (→4行)"
row li_upd "lineitem 1行 UPDATE (→1行)"
row li_del "lineitem DELETE 1注文 (→4行)"
row li_ins "lineitem INSERT 約1,200行"
echo
if [ -n "$FLOOR" ]; then
  echo "  † トリガOFF が ${FLOOR_MS}ms 未満 — その区間では計測・往復の分が文の実行より大きいので"
  echo "    **倍率を信じてはいけない。** 該当行:${FLOOR}"
  echo "    (SF=10 の実行で DELETE の OFF が 0.062ms と出て、倍率が 4.4倍まで膨らんだ。)"
  echo
fi
echo "  注目: 38行を直す customer UPDATE が最も安く、1行だけ直す lineitem UPDATE が"
echo "        最も高い。前者はトリガ1回発火 + 集合 UPDATE 1回で終わるが、"
echo "        後者は継承列を埋めるために orders・customer を毎回遡るからである。"
echo "        → 非正規化の書き込みコストを決めるのはファンアウトではなく「上を辿り直す必要があるか」だ。"
echo

# ── 5) ドリフト検査 (コミットされるワークロード) ──────────────────────────────
echo "── ドリフト検査: コミットするワークロードの後、元データと照合 ──"
sql "ALTER TABLE lineitem ENABLE TRIGGER t_sync_li; ALTER TABLE orders ENABLE TRIGGER t_sync_ord;
     ALTER TABLE customer ENABLE TRIGGER t_sync_cust;" >/dev/null 2>&1
PSQL >/dev/null 2>&1 <<'EOSQL'
UPDATE customer SET c_mktsegment='MACHINERY' WHERE c_custkey BETWEEN 1 AND 50;
UPDATE orders   SET o_orderdate = o_orderdate + 1 WHERE o_orderkey BETWEEN 1 AND 200;
UPDATE lineitem SET l_shipdate = l_shipdate + 1  WHERE l_orderkey BETWEEN 1 AND 200;
DELETE FROM lineitem WHERE l_orderkey BETWEEN 300 AND 320;
INSERT INTO lineitem SELECT l_orderkey,l_partkey,l_suppkey,l_linenumber+90,l_quantity,l_extendedprice,
       l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,l_receiptdate,
       l_shipinstruct,l_shipmode,l_comment FROM lineitem WHERE l_orderkey BETWEEN 400 AND 450;
EOSQL
sqlv "WITH truth AS (
  SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,l.l_shipdate,
         c.c_mktsegment,o.o_orderdate,o.o_shippriority
  FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                  JOIN customer c ON o.o_custkey=c.c_custkey)
SELECT (SELECT count(*) FROM truth) AS 元データ基準,
       (SELECT count(*) FROM lineitem_denorm) AS denorm,
       (SELECT count(*) FROM (SELECT * FROM truth EXCEPT SELECT * FROM lineitem_denorm) x) AS 欠落_不一致,
       (SELECT count(*) FROM (SELECT * FROM lineitem_denorm EXCEPT SELECT * FROM truth) y) AS 幽霊行;"
echo "  欠落・幽霊行がともに0なら、トリガが完璧に同期したということだ。"
echo
echo "解釈:"
echo "  Tow の前提(「厳密なトリガなら機能的に安全だ」)は成り立つ。"
echo "  ただしその代償はすべての書き込みに付く**今回の実行基準で ${RMIN}~${RMAX}倍**であり、"
echo "  参照があろうとなかろうと永久に支払われる(ドキュメントの実測 SF=0.5 では 1.5~3.2倍だった)。"
echo "  読み取り偏重 + 頻繁な参照 + §T-8 では解決しない場合、の3つをすべて満たすときだけ成り立つ取引だ。"
echo
# ── 6) 後片付け ───────────────────────────────────────────────────────────
# **コマンドを表示するだけではいけない。** このスクリプトが付けるトリガは lineitem・orders・customer の
# **すべての書き込み**で発火するため、残ると以降のすべての測定をエラーなしに変えてしまう。
# 実際に手で消さずに残したまま次の実習を回したことがある(restore-lab の残骸検査が
# t_sync%/t_enq% の両方を見るようになったきっかけ)。だから自分で消す — 残すなら KEEP=1。
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — トリガ3種と lineitem_denorm を残しておく。"
  echo "  ⚠️ トリガは lineitem・orders・customer の**すべての書き込み**で発火する。"
  echo "     次の測定の前に必ず消すこと:"
  echo "       psql -d tpch -c \"DROP TRIGGER IF EXISTS t_sync_li ON lineitem;"
  echo "                         DROP TRIGGER IF EXISTS t_sync_ord ON orders;"
  echo "                         DROP TRIGGER IF EXISTS t_sync_cust ON customer;"
  echo "                         DROP TABLE IF EXISTS lineitem_denorm;\""
else
  sql "DROP TRIGGER IF EXISTS t_sync_li ON lineitem;
       DROP TRIGGER IF EXISTS t_sync_ord ON orders;
       DROP TRIGGER IF EXISTS t_sync_cust ON customer;
       DROP TABLE IF EXISTS lineitem_denorm;" >/dev/null 2>&1
  LTRG=$(sql "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't\_sync%'")
  # ドリフトワークロードが lineitem に l_linenumber+90 の行を入れてコミットする — これも残骸である。
  # (SF=0.5・SF=10 の両方で +92行として再現する。元の行数が変わると以降の表が黙って食い違う。)
  sql "DELETE FROM lineitem WHERE l_linenumber >= 90" >/dev/null 2>&1
  LROW=$(sql "SELECT count(*) FROM lineitem WHERE l_linenumber >= 90")
  echo "  トリガ3種・lineitem_denorm・実験行を消した。"
  echo "  残った t_sync% トリガ ${LTRG} / 実験 lineitem 行 ${LROW}   (どちらも 0 でなければならない)"
  echo "  ※ ドリフト検査の UPDATE・DELETE はコミットされた — l_orderkey 300~320 の lineitem 行は"
  echo "    消えたままである。元の状態が必要なら ./scripts/restore-lab.sh --force-tpch で再ロードする。"
fi

# ここまで来たら本体の後片付けは終わっている — EXIT トラップが同じことを再度しないようにする。
LAB_DONE=1
