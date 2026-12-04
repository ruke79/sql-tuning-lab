#!/usr/bin/env bash
# §T-9 拡張: FOR SHARE のロック範囲は大口顧客でどれほど高くつくか。
#
# t9-concurrency.sh は sync_cust のドリフトを FOR SHARE で直した。しかし sync_cust は
# **1 顧客の注文すべて**をロックする。TPC-H の自然分布は顧客あたり平均 10 / 最大 25 件なので
# 問題は見えないが、実務には注文数千件規模の大口アカウントがある。
#
# 本スクリプトが答える問い
#   1) ロックする行が増えると FOR SHARE 自体が遅くなるか?      → なる。5,000 行で約 1.45 倍
#   2) ではコストの大半はどこから来るか?                       → 競合。被害側が丸ごとブロックされる
#   3) 待ち時間は顧客の大きさに比例するか?                     → しない。大きさは「ブロックされる範囲」を広げる
#   4) では処理量の損失は何に従うか?                           → ワークロードがロック範囲と重なる割合
#
# 注意: TPC-H には大口顧客がいないので**注文を 1 顧客に寄せて作る。**
#       元データを変更するので、終了後は再ロードを推奨する(末尾の案内参照)。
#
# 使い方:
#   ./t9-lock-range.sh
#
# 前提条件: schema → load → index 完了
set -uo pipefail

PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
# work_mem — 大きなハッシュ・ソートがディスクにあふれないよう、**このスクリプトが開くセッションにだけ**設定する。
# PGOPTIONS は libpq の環境変数なので psql と pgbench の両方に渡る。
# サーバーのデフォルト値には触れない — 他の実習の測定条件を変えないためである。
#
# work_mem は**事前に確保する量ではなく上限**である。あふれることがなければ上げても
# 何も起きず(200万行の tpcds・SF=0.5 の tpch では 64MB と 4GB が同一)、
# **超えた瞬間から支配的になる** — ハッシュがディスクに流れ、コストが階段状に跳ね上がる。
# その境界は思ったより低い: t7 の UNION はファクト 200万行あたり約 28.7MB を使うので
# デフォルト 64MB を超えるのは約 457万行である(億単位ではない)。
# あふれたかどうかは EXPLAIN の 'Batches: N(N>1)' / 'Disk Usage' で判別する。
#
# ただし演算ノードごと・並列ワーカーごとに効くので、RAM の小さいマシンでは低めに設定すること:
#   WORK_MEM=512MB ./<script>.sh
WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"

# PGPASSWORD は export する。pgbench もこの環境変数を使い、timeout で包む psql も
# シェル関数ではなく実コマンドでなければならないからだ(下の tsql のコメント参照)。
export PGPASSWORD=tuner
# クライアントはホストにあることも、コンテナ内にしかないこともある。ないのを放置すると
# psql 呼び出しがすべて空値を返し、その空値が**別の診断に化ける** —
# 実際に "psql: command not found" の後に「lineitem にインデックスがない」と表示され、
# ユーザーが正常な DB に index を再実行した。そこでここで分岐させておき、
# 下の pg_precheck が「クライアントなし」「接続不可」「インデックスなし」を区別して伝える。
CONTAINER="${CONTAINER:-tuninglab-postgres}"
if command -v psql >/dev/null 2>&1; then
  PG_VIA=host
else
  PG_VIA=docker
fi
if [ "$PG_VIA" = host ]; then
  PSQL(){ psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q "$@"; }
  PGBENCH(){ pgbench -h "$PGHOST_" -p "$PGPORT_" -U tuner "$@"; }
else
  PSQL(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" psql -U tuner -d tpch -X -q "$@"; }
  PGBENCH(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" pgbench -U tuner "$@"; }
fi
# 診断を混ぜない — 原因ごとに別のメッセージを出す。
pg_precheck() {
  if [ "$PG_VIA" = docker ] && ! command -v docker >/dev/null 2>&1; then
    echo "  [中断] psql も docker もない。どちらか一方を:"
    echo "         sudo apt install postgresql-client"
    echo "         docker compose -f docker/docker-compose.yml up -d postgres"
    exit 1
  fi
  # この時点で sql() はまだ定義前かもしれない(スクリプトごとに順序が異なる)。
  # 定義済みの方を選んで直接叩いてみる。
  local ok=""
  if declare -f PSQL >/dev/null 2>&1; then ok=$(PSQL -tAc "SELECT 1" 2>/dev/null)
  elif declare -f q >/dev/null 2>&1;    then ok=$(q "SELECT 1" 2>/dev/null); fi
  if ! printf %s "$ok" | grep -q 1; then
    echo "  [中断] PostgreSQL に接続できない (経路: $PG_VIA)。"
    [ "$PG_VIA" = docker ] && echo "         docker start $CONTAINER   # コンテナ名が異なれば CONTAINER=... で指定する"
    echo "         ./scripts/restore-lab.sh --check"
    exit 1
  fi
}
# コンテナ経路では -f に渡すファイルが**コンテナ内に**なければならない。パスを置き換える。
pg_stage() {
  if [ "$PG_VIA" = host ]; then printf %s "$1"; return; fi
  docker cp "$1" "$CONTAINER:/tmp/$(basename "$1")" >/dev/null 2>&1
  printf %s "/tmp/$(basename "$1")"
}


pg_precheck

sql(){ PSQL -tAc "$1"; }
# ── 規模ガード ── (sql/q の定義より**後**であること — 前に置いたら "sql: command not found" になった)
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_scale-guard.inc"
scale_guard "$(sql "SELECT count(*) FROM lineitem")" 4 "$0"
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_abort-trap.inc"
# timeout は外部バイナリなので**シェル関数を実行できない。**
#   timeout 20 sql "..."  →  "failed to run command 'sql'" で即失敗する(訂正リスト 10 番)。
# **ラッパーを経由しなければならない。** ここだけ psql を直接呼んでいたため、ホストにクライアントがない
# 環境で `psql: command not found` で即終了した。2>&1 >/dev/null で握りつぶされ、
# ② の競合測定が「3ms / 2ms — ブロックされなかった」と表示された。**実行されなかったものを結果と読むところだった。**
# 外側の `timeout` の代わりに**サーバーの statement_timeout** を使う。関数は bash -c のサブシェルから
# 見えないので timeout とラッパーは併用できず、どのみちここで測りたいのは
# 「ロックをどれだけ待つか」なのでサーバー側で打ち切るのが正しい(転送経路に依存しなくなる)。
tsql(){ PSQL -tAc "SET statement_timeout='$1s'; $2" 2>/dev/null; }

NIDX=$(sql "SELECT count(*) FROM pg_indexes WHERE tablename='lineitem'")
[ "${NIDX:-0}" -lt 2 ] && { echo "  [中断] 先に index を実行すること。"; exit 1; }

echo "§T-9 FOR SHARE ロック範囲"
echo
echo "── TPC-H 自然分布 (偏りがない) ──"
PSQL -c "WITH c AS (SELECT o_custkey, count(*) n FROM orders GROUP BY 1)
         SELECT min(n) AS 最小, round(avg(n),1) AS 平均, max(n) AS 最大 FROM c;"
echo "  → 大口アカウントがないので人為的に作る。"
echo

# ── 準備 ──────────────────────────────────────────────────────────────
sql "SET client_min_messages=warning; DROP TABLE IF EXISTS lineitem_denorm CASCADE;" >/dev/null 2>&1
sql "CREATE TABLE lineitem_denorm (
       l_orderkey BIGINT NOT NULL, l_linenumber INTEGER NOT NULL,
       l_extendedprice DECIMAL(15,2) NOT NULL, l_discount DECIMAL(15,2) NOT NULL,
       l_shipdate DATE NOT NULL, c_mktsegment CHAR(10) NOT NULL,
       o_orderdate DATE NOT NULL, o_shippriority INTEGER NOT NULL,
       CONSTRAINT pk_ld PRIMARY KEY (l_orderkey, l_linenumber));" >/dev/null 2>&1
sql "CREATE INDEX ix_ld_ord ON lineitem_denorm(l_orderkey);" >/dev/null 2>&1
# setsize() が orders.o_custkey を丸ごと再配置する — 元に戻すには元データが必要である。
# (t9-change-queue・t9-queue-tuning はこのバックアップを持っていたがここだけなかったため、
#  本スクリプトを回すと再ロード以外に復旧手段がなかった。)
sql "DROP TABLE IF EXISTS orders_cust_bak;
     CREATE TABLE orders_cust_bak AS SELECT o_orderkey, o_custkey FROM orders;
     ALTER TABLE orders_cust_bak ADD PRIMARY KEY (o_orderkey);" >/dev/null 2>&1

PSQL >/dev/null 2>&1 <<'EOSQL'
CREATE OR REPLACE FUNCTION sync_cust_naive() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
     WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=NEW.c_custkey);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION sync_cust_fs() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
     WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=NEW.c_custkey FOR SHARE);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
EOSQL

# 顧客1 が注文 $1 件を持つようにする (キー 1..$1 を寄せる)
setsize(){
  sql "UPDATE orders SET o_custkey=(2+(o_orderkey%1000)) WHERE o_custkey=1;" >/dev/null 2>&1
  sql "UPDATE orders SET o_custkey=1 WHERE o_orderkey <= $1;" >/dev/null 2>&1
  sql "TRUNCATE lineitem_denorm;
       INSERT INTO lineitem_denorm SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,
              l.l_shipdate,c.c_mktsegment,o.o_orderdate,o.o_shippriority
       FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                       JOIN customer c ON o.o_custkey=c.c_custkey; ANALYZE lineitem_denorm;" >/dev/null 2>&1
}
usetrg(){ sql "DROP TRIGGER IF EXISTS t_sync_cust ON customer;
               CREATE TRIGGER t_sync_cust AFTER UPDATE ON customer
                 FOR EACH ROW EXECUTE FUNCTION $1();" >/dev/null 2>&1; }
mn(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|head -1; }

# ── ① 単一セッションのコスト ──────────────────────────────────────────────────
echo "── ① 単一セッション: ロックする行が増えると FOR SHARE は遅くなるか ──"
# セグメント値はシーケンスで毎回違う値にする。random() だと新しい値が古い値と同じになり
# IS DISTINCT FROM ガードに引っかかってトリガーが no-op になる試行が混じり、
# **最小値を取った瞬間、まさにその no-op だけを選び出すことになる**(訂正リスト 11 番)。
sql "DROP SEQUENCE IF EXISTS seg_seq; CREATE SEQUENCE seg_seq;" >/dev/null 2>&1
one(){ PSQL -c "\timing on" -c "BEGIN; UPDATE customer SET c_mktsegment='S'||nextval('seg_seq')
                                 WHERE c_custkey=1; ROLLBACK;" 2>/dev/null \
        | grep -m1 "^Time:" | grep -oE "[0-9]+\.[0-9]+"; }
printf "  %-10s %-11s %11s %12s %8s\n" "注文数" "denorm行" "naive(ms)" "FOR SHARE" "倍率"
for N in 10 100 1000 5000; do
  setsize $N
  LD=$(sql "SELECT count(*) FROM lineitem_denorm d JOIN orders o ON d.l_orderkey=o.o_orderkey WHERE o.o_custkey=1")
  usetrg sync_cust_naive; one >/dev/null; A=""; for i in 1 2 3 4 5; do A="$A $(one)"; done
  usetrg sync_cust_fs;    one >/dev/null; B=""; for i in 1 2 3 4 5; do B="$B $(one)"; done
  a=$(mn "$A"); b=$(mn "$B")
  printf "  %-10s %-11s %11s %12s %8s\n" "$N" "$LD" "$a" "$b" "$(awk -v x=$a -v y=$b 'BEGIN{printf "%.2f倍",y/x}')"
done
echo "  → 本体は確かに denorm 行の更新コストである。ただし同じ行数で比べると 1,000 件以上で"
echo "     1.4~1.5 倍が上乗せされる — 行共有ロック取得のコストは実在する。ただし下の競合コストよりは小さい。"
echo

# ── ② 競合コスト ───────────────────────────────────────────────────────
echo "── ② 競合: ロックされた注文 1 件を無関係なトランザクションが触ると ──"
setsize 5000
V=$(sql "SELECT o_orderkey FROM orders WHERE o_custkey=1 ORDER BY o_orderkey LIMIT 1")
for T in sync_cust_naive sync_cust_fs; do
  usetrg $T
  ( sql "BEGIN; UPDATE customer SET c_mktsegment='LK' WHERE c_custkey=1; SELECT pg_sleep(5); ROLLBACK;" >/dev/null 2>&1 ) &
  sleep 2.5
  s=$(date +%s%N); tsql 20 "UPDATE orders SET o_shippriority=7 WHERE o_orderkey=$V;" >/dev/null 2>&1; e=$(date +%s%N)
  printf "  %-18s 無関係な UPDATE orders 所要: %6d ms\n" "$T" $(( (e-s)/1000000 ))
  wait
done
echo "  → セグメントと何の関係もないトランザクションが、セグメント変更トランザクションのコミットまで丸ごとブロックされる。"
echo "  ※ 待ち時間は顧客の大きさではなく「先行トランザクションがどれだけ長く開いているか」で決まる。"
echo "     顧客の大きさが広げるのは待ち時間ではなく「ブロックされる範囲」だ — それを ③ で測る。"
echo

# ── ③ 処理量: 命中率だけを変えて ─────────────────────────────────────────
echo "── ③ 処理量: ワークロードのキー範囲は 1~5,000 固定、顧客1 の所有割合だけを変更 ──"
cat > /tmp/t9_skew.sql <<'EOF'
\set r random(1, 100)
\set ord random(1, 5000)
BEGIN;
\if :r <= 5
  UPDATE customer SET c_mktsegment = 'S' || :r WHERE c_custkey = 1;
\endif
UPDATE orders SET o_shippriority = :r % 7 WHERE o_orderkey = :ord;
END;
EOF
# **標本サイズも併せて見る。** 12 秒固定なので tps の低い条件(=命中率 100%)では
# トランザクションが 1,000 件にも満たず比率が大きくぶれる。実際に同条件 5 回で 100% 列が
# 0.50~2.47 と 4.9 倍開いた(1% 列は 0.94~1.01 で安定)。そこで tps だけでなく
# 「この値が何件から出たか」を覚えておき、少なければそう伝える。
SECS_T=12
run(){ PGBENCH -f "$(pg_stage /tmp/t9_skew.sql)" \
         -c 8 -j 4 -T "$SECS_T" -n tpch 2>&1 | grep -oP 'tps = \K[0-9.]+' | head -1; }
# 標本サイズは**親シェルで**数える。run() 内で変数に入れると $(run) がサブシェルなので
# 値が親に渡らず、set -u の下で unbound variable で落ちる(実際にそうなった)。
tx_of(){ awk -v t="${1:-0}" -v s="$SECS_T" 'BEGIN{printf "%.0f", t*s}'; }
printf "  %-10s %-9s %13s %13s %8s\n" "注文数" "命中率" "naive tps" "FOR SHARE" "損失"
declare -A LOSS NAIVE TX
for N in 50 500 5000; do
  setsize $N
  for T in sync_cust_naive sync_cust_fs; do
    usetrg $T; r=$(run); [ "$T" = "sync_cust_naive" ] && A=$r || B=$r
  done
  LOSS[$N]=$(awk -v x="$A" -v y="$B" 'BEGIN{ if (y+0>0) printf "%.2f", x/y; else print "0" }')
  NAIVE[$N]="$A"; TX[$N]="$(tx_of "$A")"
  printf "  %-10s %-9s %13s %13s %7s倍\n" "$N" "$(awk -v n=$N 'BEGIN{printf "%.0f%%",n/5000*100}')" \
         "$A" "$B" "${LOSS[$N]}"
done
echo
# **解釈を固定文にしない。** ドキュメントの実測(SF=0.5)では損失が 1% 0.95 倍 → 100% 2.47 倍と
# 命中率に従って上がった。ところが SF=10 では 1% 1.23 倍 → 100% 0.99 倍と**方向が逆転した。**
# 100% では naive も FOR SHARE も同じ地点で直列化され(ファンアウト自体がボトルネック)、ロックが
# 上乗せするものがないからだ。それなのに古い文がそのまま表示され、表と食い違った。
echo "解釈:"
echo "  今回の実行の損失: 1% ${LOSS[50]}倍 / 10% ${LOSS[500]}倍 / 100% ${LOSS[5000]}倍"
# 100% 条件は tps が低く 12 秒に収まるトランザクションが少ない — 比率を断定してはならない。
if [ "${TX[5000]:-0}" -lt 2000 ]; then
  echo "  ⚠️ **100% 列の倍率は信用しないこと。** この条件は ${SECS_T} 秒で約 ${TX[5000]} 件しか"
  echo "     回らず(1% 条件は約 ${TX[50]} 件)標本が小さい。同条件 5 回の繰り返しでこの列が"
  echo "     **0.50~2.47 倍と 4.9 倍開いた** — 1% 列は 0.94~1.01 で安定していた。"
  echo "     さらに測るなら時間を延ばす: SECS_T を大きくするか、複数回回して中央値を見る。"
fi
echo "  安定して再現するのは損失倍率ではなく **naive 列の 100% の値**である:"
echo "     1% ${NAIVE[50]} → 10% ${NAIVE[500]} → 100% ${NAIVE[5000]} tps."
echo "     8 回の測定(マシン 2 台 · SF 0.5/10)で 100% 列は **44~84 tps** と狭かった —"
echo "     その条件がやる仕事(顧客1 の denorm 20,075 行の更新)は SF に関係なく同じだからだ。"
echo "     一方 1% 列は 761~7,691 とマシンに左右される。崩壊倍率(9~130 倍)はだから環境の関数である。"
echo "  **ロックをまったく使わなくても**偏りが生じれば処理量は崩れる — 主な被害はロックではなく"
echo "  ファンアウトそのもの(セグメント 1 件変更 = denorm 2 万行更新)だ。ロックを外すのは解法ではない。"
echo "  → 整合性ロックのコストは「何をロックするか」ではなく「誰がそれに触るか」で決まる。"
echo "  → 判断基準はロック範囲の大きさではなく、その範囲が書き込みトラフィックと重なる割合であり、"
echo "     それはスキーマではなくワークロードを見なければ分からない。"
echo "  → 大口アカウントに書き込みが集中するシステムなら、行ロックの代わりに変更キュー + 非同期伝播 +"
echo "     整合性バッチを検討するか、そもそもその列を非正規化しない方向を考えるべきである。"
echo

# ── 後片付け ──────────────────────────────────────────────────────────────
# **コマンドを表示するだけではいけない。** 本スクリプトが付けるトリガーは元テーブルのすべての書き込みで
# 発火し、残った denorm/キューテーブルは次の実習の数字を黙って変える。実際に
# t9-preaggregation が残したマテビューのせいで再ロードが丸ごと止まったことがある。
# 戻せるものは戻し、戻せないものは**何が残ったかを正確に伝える。**
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — 残しておく。⚠️ t_sync_cust は customer のすべての UPDATE で発火し、"
  echo "     orders.o_custkey は人為的な分布のままである。次の測定前に削除すること。"
else
  sql "UPDATE orders o SET o_custkey=b.o_custkey FROM orders_cust_bak b
       WHERE o.o_orderkey=b.o_orderkey AND o.o_custkey IS DISTINCT FROM b.o_custkey;" >/dev/null 2>&1
  sql "DROP TRIGGER IF EXISTS t_sync_cust ON customer;
       DROP TABLE IF EXISTS lineitem_denorm;
       DROP TABLE IF EXISTS orders_cust_bak;
       DROP SEQUENCE IF EXISTS seg_seq;" >/dev/null 2>&1
  LT=$(sql "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't\\_sync%'")
  LD=$(sql "SELECT count(*) FROM pg_tables WHERE tablename IN ('lineitem_denorm','orders_cust_bak')")
  echo "  トリガー・denorm・バックアップを削除し、orders.o_custkey を元の分布に戻した。"
  echo "  残った t_sync% ${LT} / 実験テーブル ${LD}   (どちらも 0 であること)"
  echo "  ※ customer.c_mktsegment は測定中に変わったままである(値が違うだけで行数は同じ)。"
  echo "    ドキュメントの実測と合わせる必要があれば ./scripts/restore-lab.sh --force-tpch で再ロードする。"
fi

# ここまで来たら本体の後片付けは終わっている — EXIT トラップが同じことを繰り返さないようにする。
LAB_DONE=1
