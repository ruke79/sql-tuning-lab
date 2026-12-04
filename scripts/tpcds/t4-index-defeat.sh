#!/usr/bin/env bash
# §T-4 (TPC-DS 版) — インデックスを殺す癖、そしてヒストグラムが実際にやること。
#
# tpch 版はドキュメント内の SQL だけでできている。tpcds 版はスクリプトにする — 特に④は
# **tpch では見せられなかった実験**なので、再現可能な形で残す価値がある。
#
#   ① 関数で包むと Index Cond が Filter に格下げされる
#   ② 型変換も同じことをする / 式インデックスで復活させる
#   ③ VACUUM が Index Only Scan を可能にする (visibility map)
#   ④ statistics_target は**偏ったデータでのみ**意味がある
#      → tpch は一様分布なのでこの効果を見せられなかった(訂正リスト 3番)。
#        tpcds の ss_coupon_amt は最頻値が 90% を占める本物の偏りカラムなので、ここで実証できる。
#   ⑤ スタースキーマ固有: 代理キーに型変換をかけると**結合そのもの**が死ぬ
#
# 使い方: ./t4-index-defeat.sh
# 前提条件: schema → load → index (統計・インデックスがある状態)
set -euo pipefail

PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"
# work_mem — 大きなハッシュ・ソートがディスクに溢れないよう、**このスクリプトが開くセッションにだけ**設定する。
# PGOPTIONS は libpq の環境変数なので psql と pgbench の両方に渡る。
# サーバーの既定値には触れない — 他の実習の測定条件を変えないためである。
#
# work_mem は**事前に確保する量ではなく上限**である。溢れることがなければ上げても
# 何も起きず(200万行の tpcds・SF=0.5 の tpch で 64MB と 4GB が同一)、
# **超えた瞬間から支配的になる** — ハッシュがディスクに流れ、コストが階段状に跳ね上がる。
# その境界は思ったより低い: t7 の UNION はファクト 200万行あたり約 28.7MB を使うので、
# 既定値 64MB を超える地点は約 457万行である(億単位ではない)。
# 溢れているかは EXPLAIN の 'Batches: N(N>1)' / 'Disk Usage' で判別する。
#
# ただし演算ノードごと・並列ワーカーごとに付くので、RAM の少ない機器では低めに設定すること:
#   WORK_MEM=512MB ./<script>.sh
WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"

if command -v psql >/dev/null 2>&1; then
  sql()  { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -tAc "$1"; }
  sqlv() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -q -c "$1"; }
else
  sql()  { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -tAc "$1"; }
  sqlv() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -q -c "$1"; }
fi

node_of() { echo "$1" | grep -oE '(Parallel Seq Scan|Seq Scan|Parallel Index Only Scan|Index Only Scan|Parallel Index Scan|Index Scan|Bitmap Heap Scan)' | head -1; }
cond_of() { echo "$1" | grep -oE '(Index Cond|Filter|Recheck Cond): .*' | head -1 | cut -c1-58; }
est_act() { echo "$1" | grep -m1 -oE 'rows=[0-9]+ width=[0-9]+\) \(actual time=[0-9.]+\.\.[0-9.]+ rows=[0-9]+' \
            | sed -E 's/rows=([0-9]+) width=[0-9]+\) \(actual time=[0-9.]+\.\.[0-9.]+ rows=([0-9]+)/推定 \1 · 実際 \2/'; }
ms_of()   { echo "$1" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+'; }
# §T-0 ②: 単発の EXPLAIN ANALYZE を性能指標に使わない。4回中の最小値を使う。
# (最初にこのスクリプトを書いたとき単発で測り、⑤の結論を正反対に書いた — 実際に陥った罠である。)
best_ms() { local q="$1" b="" v; for _ in 1 2 3 4; do
              v=$(ms_of "$(sql "EXPLAIN (ANALYZE) $q")")
              [ -z "$b" ] && b="$v" || b=$(awk -v a="$b" -v c="$v" 'BEGIN{print (c+0<a+0)?c:a}')
            done; echo "$b"; }
# 推定行数はスキャンノードから取り出さなければならない。集計クエリの最上位ノードは常に rows=1 なので、
# そこから読むと target をいくら変えても「推定 1」しか出ない(最初はそう誤って取り出していた)。
est_rows() { sql "EXPLAIN (FORMAT JSON) SELECT * FROM $1 WHERE $2" | grep -oE '"Plan Rows": [0-9]+' | head -1 | grep -oE '[0-9]+'; }

BASE=$(sql "SELECT min(d_date_sk) FROM date_dim WHERE d_date >= date '1998-06-01'")

echo "═══ ① 関数で包むとインデックスが死ぬ ═══"
echo "   同じ行を数える二つのクエリ。idx_ss_sold_date はどちらにも「存在」する。"
for Q in \
  "SELECT count(*) FROM store_sales WHERE ss_sold_date_sk >= $BASE AND ss_sold_date_sk < $BASE + 30" \
  "SELECT count(*) FROM store_sales WHERE ss_sold_date_sk - $BASE BETWEEN 0 AND 29"
do
  P=$(sql "EXPLAIN (ANALYZE, BUFFERS) $Q")
  printf "   %-24s %-40s %9s ms\n" "$(node_of "$P")" "$(cond_of "$P")" "$(best_ms "$Q")"
done
echo "   → スキャンノード名ではなく、**Index Cond か Filter か**を見なければならない。"
echo

echo "═══ ② 型変換で無力化 → 式インデックスで復活させる ═══"
Q="SELECT * FROM item WHERE i_item_sk = 1000"; P=$(sql "EXPLAIN (ANALYZE) $Q")
printf "   %-26s %-24s %9s ms\n" "正常 (PK)" "$(node_of "$P")" "$(best_ms "$Q")"
Q="SELECT * FROM item WHERE i_item_sk + 0 = 1000"; P=$(sql "EXPLAIN (ANALYZE) $Q")
printf "   %-26s %-24s %9s ms\n" "数式 (+0)" "$(node_of "$P")" "$(best_ms "$Q")"
Q="SELECT * FROM item WHERE i_item_sk::text = '1000'"; P=$(sql "EXPLAIN (ANALYZE) $Q")
printf "   %-26s %-24s %9s ms\n" "型変換 (::text)" "$(node_of "$P")" "$(best_ms "$Q")"
sqlv "CREATE INDEX IF NOT EXISTS idx_item_sk_text ON item ((i_item_sk::text)); ANALYZE item;" > /dev/null
P=$(sql "EXPLAIN (ANALYZE) $Q")
printf "   %-26s %-24s %9s ms\n" "型変換 + 式インデックス" "$(node_of "$P")" "$(best_ms "$Q")"
sqlv "DROP INDEX IF EXISTS idx_item_sk_text;" > /dev/null
echo

echo "═══ ③ VACUUM が Index Only Scan を開く (visibility map) ═══"
sqlv "CREATE TABLE IF NOT EXISTS t4_vm AS SELECT ss_sold_date_sk, ss_item_sk FROM store_sales;" > /dev/null
sqlv "CREATE INDEX IF NOT EXISTS idx_t4_vm ON t4_vm(ss_sold_date_sk); ANALYZE t4_vm;" > /dev/null
Q="SELECT count(*) FROM t4_vm WHERE ss_sold_date_sk >= $BASE AND ss_sold_date_sk < $BASE + 30"
V=$(sql "SELECT relpages||' ページ中 relallvisible '||relallvisible FROM pg_class WHERE relname='t4_vm'")
P=$(sql "EXPLAIN (ANALYZE, BUFFERS) $Q")
printf "   VACUUM 前  %-28s %8s ms   (%s)\n" "$(node_of "$P")" "$(ms_of "$P")" "$V"
sqlv "VACUUM ANALYZE t4_vm;" > /dev/null
V=$(sql "SELECT relpages||' ページ中 relallvisible '||relallvisible FROM pg_class WHERE relname='t4_vm'")
P=$(sql "EXPLAIN (ANALYZE, BUFFERS) $Q")
printf "   VACUUM 後  %-28s %8s ms   (%s)\n" "$(node_of "$P")" "$(ms_of "$P")" "$V"
sqlv "DROP TABLE IF EXISTS t4_vm;" > /dev/null
echo

echo "═══ ④ statistics_target — 偏ったデータでのみ意味がある ═══"
echo "   ss_coupon_amt: 0.00 が 90.04%、残りの値は 21行以下の**本物の偏りカラム**。"
echo "   (tpch は一様分布なのでこの実験は何の差も出せなかった — 訂正リスト 3番)"
RARE=$(sql "SELECT ss_coupon_amt FROM store_sales WHERE ss_coupon_amt > 0 GROUP BY 1 ORDER BY count(*) DESC LIMIT 1")
ACT_C=$(sql "SELECT count(*) FROM store_sales WHERE ss_coupon_amt = 0")
ACT_R=$(sql "SELECT count(*) FROM store_sales WHERE ss_coupon_amt = $RARE")
printf "   %-8s │ %-26s │ %-23s │ %s\n" "target" "最頻値 0.00 (実際 $ACT_C)" "希少値 $RARE (実際 $ACT_R)" "MCV/ヒストグラム"
printf "   %-8s─┼─%-26s─┼─%-23s─┼─%s\n" "--------" "--------------------------" "-----------------------" "--------------"
for T in 1 10 100 1000; do
  sqlv "ALTER TABLE store_sales ALTER COLUMN ss_coupon_amt SET STATISTICS $T; ANALYZE store_sales;" > /dev/null
  EC=$(est_rows store_sales "ss_coupon_amt = 0")
  ER=$(est_rows store_sales "ss_coupon_amt = $RARE")
  MCV=$(sql "SELECT coalesce(array_length(most_common_vals::text::text[],1),0)||'/'||
                    coalesce(array_length(histogram_bounds::text::text[],1),0)
             FROM pg_stats WHERE tablename='store_sales' AND attname='ss_coupon_amt'")
  printf "   %-8s │ 推定 %-9s (%-7s) │ 推定 %-6s (%-7s) │ %s\n" "$T" "$EC" \
     "$(awk -v e=$EC -v a=$ACT_C 'BEGIN{printf "%.2f倍", (e>a)?e/a:a/e}')" "$ER" \
     "$(awk -v e=$ER -v a=$ACT_R 'BEGIN{printf "%.2f倍", (e>a)?e/a:a/e}')" "$MCV"
done
sqlv "ALTER TABLE store_sales ALTER COLUMN ss_coupon_amt SET STATISTICS -1; ANALYZE store_sales;" > /dev/null
echo "   → 予想と異なる結果である。**最頻値は target=1 でも正確**(誤差 1.00倍)。"
echo "     MCV リストは target=1 でも 1個は収めるので、90% を占める値はその一枠に入る。"
echo "   → 逆に希少値は target を 1000 に上げても誤差が残る(2.95 → 2.62倍)。"
echo "     21行/200万 = 0.001% は**どの target でも MCV に入れない**からである。"
echo "   ⇒ statistics_target は「偏りを捉えるつまみ」ではない。支配的な最頻値はタダで捉えられる。"
echo "     target がやることは MCV リストを増やして**中間頻度の値**を収めることであり、"
echo "     極端に希少な値はどのみちヒストグラム補間で推定される。"
echo "     つまり本当の変数は「データが偏っているか」ではなく、**「検索する値が MCV にあるか」**である。"
echo

echo "═══ ⑤ スタースキーマ固有 — 代理キーに型変換をかけると結合が死ぬ ═══"
for J in "s.ss_item_sk = i.i_item_sk" "s.ss_item_sk::text = i.i_item_sk::text"; do
  Q="SELECT count(*) FROM store_sales s JOIN item i ON $J WHERE i.i_manufact_id = 128"
  P=$(sql "EXPLAIN (ANALYZE) $Q")
  JN=$(echo "$P" | grep -oE '(Nested Loop|Hash Join|Merge Join)' | head -1)
  printf "   %-36s %-13s %9s ms\n" "${J:0:36}" "$JN" "$(best_ms "$Q")"
done
echo "   → 結合条件に型変換が入ると代理キーのインデックスを使えず、全量ハッシュになる。"
echo "     スタースキーマは結合がすべてなので、ここで死ぬと §T-3 の NL の利点が丸ごと消える。"
echo "     (バッファ数を併せて見ると差がよりはっきりする — EXPLAIN (ANALYZE, BUFFERS) で確認すること)"
