#!/usr/bin/env bash
# §T-9 実習: インデックスでは越えられない壁をモデル変更で越える。
#
# Dan Tow 10章: 選択的なフィルタが結合ツリーの別々の枝に散らばっていると、
# その組み合わせに到達する前に、すでに大きなテーブルを全部かき回すことになる(「分散したフィルタ」)。
# 処方は2つ。
#   A. フィルタ列を結合ツリーの上へ引き上げて1つのテーブルに集める (非正規化)
#   B. 結果そのものを事前に計算しておく (事前集計 / Materialized View)
#
# §T-8 で lineitem probe の 228,320 buffers がインデックスでは越えられない下限であることを確認した
# (74,024 回の B-tree 下降そのもの)。本スクリプトはその壁を越えるのが目的である。
#
# 重要: この実習は**代償も一緒に測る。** 速くなった点だけ見て終えるのは片手落ちである。
#   - 非正規化: ストレージ増加 + 伝播コスト(元データ 1 件の変更 → N 行の更新)
#   - MV: 更新コスト + パラメータが定義に埋め込まれ汎用性を失うこと
#
# 使い方:
#   ./t9-preaggregation.sh          # デフォルト 8 ラウンド
#   ./t9-preaggregation.sh 12
#
# 前提条件: schema → load → index 完了
set -uo pipefail

ROUNDS="${1:-8}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

HERE="$(cd "$(dirname "$0")" && pwd)"
for CAND in "$HERE/../../tpch/src/main/resources/queries/q03.sql" \
            "./tpch/src/main/resources/queries/q03.sql"; do
  [ -f "$CAND" ] && QFILE="$CAND" && break
done
[ -z "${QFILE:-}" ] && { echo "q03.sql が見つからない。"; exit 1; }
Q=$(grep -v '^\s*--' "$QFILE" | sed 's/;[[:space:]]*$//' | tr '\n' ' ')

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

if command -v psql >/dev/null 2>&1; then
  sql()  { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q -tAc "$1"; }
  sqlv() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q -c "$1"; }
else
  sql()  { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -X -q -tAc "$1"; }
  sqlv() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -X -q -c "$1"; }
fi

ms()  { sql "EXPLAIN (ANALYZE, BUFFERS) $1" | grep "Execution Time" | grep -oE "[0-9]+\.[0-9]+"; }
buf() { sql "EXPLAIN (ANALYZE, BUFFERS) $1" | grep -m1 -oE "hit=[0-9]+" | head -1; }
hash_of() { sql "SELECT md5(string_agg(l_orderkey||':'||round(revenue,2)||':'||o_orderdate||':'||o_shippriority,'|' ORDER BY revenue DESC, o_orderdate)) FROM ( $1 ) x"; }

echo "§T-9 事前集計 / フィルタの引き上げ — ${ROUNDS} ラウンド"
echo

# ── 1) 問題を定量化する ──────────────────────────────────────────────
echo "── 分散したフィルタ: q03 のフィルタは 3 つのテーブルに散らばっている ──"
sqlv "SELECT 'customer.c_mktsegment' AS 位置, round(count(*) FILTER (WHERE c_mktsegment='BUILDING')::numeric/count(*),4) AS 選択率 FROM customer
      UNION ALL SELECT 'orders.o_orderdate', round(count(*) FILTER (WHERE o_orderdate < date '1995-03-15')::numeric/count(*),4) FROM orders
      UNION ALL SELECT 'lineitem.l_shipdate', round(count(*) FILTER (WHERE l_shipdate > date '1995-03-15')::numeric/count(*),4) FROM lineitem;"
ACTUAL=$(sql "SELECT count(*) FROM customer, orders, lineitem WHERE c_mktsegment='BUILDING' AND c_custkey=o_custkey AND l_orderkey=o_orderkey AND o_orderdate < date '1995-03-15' AND l_shipdate > date '1995-03-15'")
echo "  独立と仮定して掛け合わせると約 149,646 行になるはずが、実際は ${ACTUAL} 行。"
echo "  o_orderdate と l_shipdate が相関しており(注文後に出荷)、結合選択率が 10 倍強い。"
echo "  → 最終的に必要なのは 0.5% だけなのに、フィルタが散らばっているためその組み合わせに到達するには"
echo "     先に大きなテーブルを全部かき回さねばならない — これが問題の本質である。"
echo

# ── 2) 解法 A: フィルタを 1 つのテーブルへ引き上げる ──────────────────────────
echo "── 解法 A: 非正規化 (フィルタ列を lineitem 側へ継承) ──"
sql "SET client_min_messages=warning; DROP TABLE IF EXISTS lineitem_denorm;" >/dev/null 2>&1
sql "CREATE TABLE lineitem_denorm AS
     SELECT l.l_orderkey, l.l_extendedprice, l.l_discount, l.l_shipdate,
            c.c_mktsegment, o.o_orderdate, o.o_shippriority
     FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                     JOIN customer c ON o.o_custkey=c.c_custkey;" >/dev/null 2>&1
sql "CREATE INDEX idx_ld_filters ON lineitem_denorm (c_mktsegment, o_orderdate, l_shipdate); ANALYZE lineitem_denorm;" >/dev/null 2>&1

QD="select l_orderkey, sum(l_extendedprice*(1-l_discount)) as revenue, o_orderdate, o_shippriority
    from lineitem_denorm
    where c_mktsegment='BUILDING' and o_orderdate < date '1995-03-15' and l_shipdate > date '1995-03-15'
    group by l_orderkey, o_orderdate, o_shippriority
    order by revenue desc, o_orderdate limit 10"
ms "$QD" >/dev/null
sql "EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) $QD" | grep -E "Bitmap Index Scan|Index Cond|Buffers: shared hit" | head -3 | sed 's/^ */  /'
echo "  ↑ 3 つのフィルタが 1 つの Index Cond にまとまった。結合は 0 個。"
echo

# ── 3) 解法 B: 結果を事前集計する ───────────────────────────────────
echo "── 解法 B: 事前集計 (Materialized View) ──"
sql "SET client_min_messages=warning; DROP MATERIALIZED VIEW IF EXISTS mv_q03;" >/dev/null 2>&1
sql "CREATE MATERIALIZED VIEW mv_q03 AS
     select l_orderkey, sum(l_extendedprice*(1-l_discount)) as revenue, o_orderdate, o_shippriority
     from customer, orders, lineitem
     where c_mktsegment='BUILDING' and c_custkey=o_custkey and l_orderkey=o_orderkey
       and o_orderdate < date '1995-03-15' and l_shipdate > date '1995-03-15'
     group by l_orderkey, o_orderdate, o_shippriority;" >/dev/null 2>&1
sql "CREATE INDEX ON mv_q03 (revenue DESC, o_orderdate); ANALYZE mv_q03;" >/dev/null 2>&1
QM="select l_orderkey, revenue, o_orderdate, o_shippriority from mv_q03 order by revenue desc, o_orderdate limit 10"

# ── 4) まず整合性を検証する (速くても答えが違えば意味がない) ────────────
echo "── 整合性検証: 3 方式の結果は同じか ──"
H1=$(hash_of "$Q"); H2=$(hash_of "$QD"); H3=$(hash_of "$QM")
printf "  元クエリ %s\n  非正規化 %s\n  事前集計 %s\n" "$H1" "$H2" "$H3"
if [ "$H1" = "$H2" ] && [ "$H2" = "$H3" ]; then echo "  ✓ 一致"; else echo "  ✗ 不一致 — 以下の測定は意味がない"; fi
echo

# ── 5) 時間測定 (交互) ───────────────────────────────────────────────
BQ=$(buf "$Q"); BD=$(buf "$QD"); BM=$(buf "$QM")
A=""; B=""; C=""
for r in $(seq 1 "$ROUNDS"); do
  A="$A $(ms "$Q")"; B="$B $(ms "$QD")"; C="$C $(ms "$QM")"; printf "."
done
echo; echo
stat(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|awk -v l="$2" -v b="$3" '{a[NR]=$1} END{printf "%-26s %-12s min=%8.1f  median=%8.1f\n", l, b, a[1], a[int(NR/2)+1]}'; }
printf "%-26s %-12s %s\n" "方式" "buffers" "実行時間(ms)"
printf "%s\n" "----------------------------------------------------------------------------"
stat "$A" "① 結合 3 個 (元クエリ)"   "$BQ"
stat "$B" "④ 非正規化 (結合 0)" "$BD"
stat "$C" "⑤ 事前集計 MV"      "$BM"
echo

# ── 6) 代償を測る — これがなければ片手落ちの結論になる ────────────────────
echo "── 代償 ──"
sqlv "SELECT pg_size_pretty(pg_total_relation_size('lineitem_denorm')) AS 非正規化_ストレージ,
             pg_size_pretty(pg_total_relation_size('mv_q03')) AS MV_ストレージ,
             (SELECT round(count(*)::numeric/(SELECT count(*) FROM customer),1) FROM lineitem_denorm) AS 顧客1件あたり_伝播行数;"
echo "  伝播コストの実測 (顧客 1 人のセグメント変更):"
T1=$( { time -p sql "BEGIN; UPDATE customer SET c_mktsegment='MACHINERY' WHERE c_custkey=1; ROLLBACK;" >/dev/null; } 2>&1 | awk '/real/{printf "%.0f", $2*1000}')
T2=$( { time -p sql "BEGIN; UPDATE lineitem_denorm SET c_mktsegment='MACHINERY' WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=1); ROLLBACK;" >/dev/null; } 2>&1 | awk '/real/{printf "%.0f", $2*1000}')
echo "    正規化(1行)      ${T1} ms"
echo "    非正規化(伝播)   ${T2} ms"
echo "  MV 更新コスト:"
T3=$( { time -p sql "REFRESH MATERIALIZED VIEW mv_q03;" >/dev/null; } 2>&1 | awk '/real/{printf "%.0f", $2*1000}')
echo "    REFRESH          ${T3} ms  (全量再計算)"
echo
echo "  MV の根本的な制約 — パラメータが定義に埋め込まれている:"
sql "SELECT substring(definition from 'o_orderdate < [^)]*') FROM pg_matviews WHERE matviewname='mv_q03'" | sed 's/^/    /'
echo "    → 日付やセグメントが変わるとこの MV は使えない。"
echo

echo "解釈:"
echo "  §T-8 でインデックスでは 228,320 で止まった壁を、モデルを変えると一気に越える。"
echo "  ただし順序は守ること — インデックスで済むものを非正規化で解くと"
echo "  書き込みコストを何倍も払って数ミリ秒を買う、割に合わない取引になる。"
echo "  Tow が非正規化を本の最後に「他に方法がないときだけ」と釘を刺した理由である。"
echo
# **自分で削除する。** マテビューは元テーブルに依存するので、残ると schema の再ロードが丸ごと止まる
# (DROP TABLE lineitem が拒否され、気づかずに load を続けて回すと「重複キー」という見当違いの
#  エラーになる)。実際にそうして止まった — コマンドを表示しておくだけでは不十分だった。
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — mv_q03 / lineitem_denorm を残しておく。"
  echo "  ⚠️ マテビューが残ると schema の再ロードが止まる。次の再ロード前に削除すること:"
  echo "     psql -d tpch -c 'DROP MATERIALIZED VIEW IF EXISTS mv_q03; DROP TABLE IF EXISTS lineitem_denorm;'"
else
  sql "DROP MATERIALIZED VIEW IF EXISTS mv_q03; DROP TABLE IF EXISTS lineitem_denorm;" >/dev/null 2>&1
  LMV=$(sql "SELECT count(*) FROM pg_matviews WHERE matviewname='mv_q03'")
  echo "  mv_q03 / lineitem_denorm を削除した。  残ったマテビュー ${LMV}   (0 であること)"
fi
