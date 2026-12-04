#!/usr/bin/env bash
# §T-2 (TPC-DS 版) — 選択度に応じてスキャン方式がどこで逆転するか。
#
# tpch 版(scripts/tpch/t2-selectivity-sweep.sh)は lineitem.l_shipdate という**日付カラムに
# 直接**範囲フィルタをかける。しかしスタースキーマにはそのようなカラムがない —
# store_sales が持つのは日付ではなく**代理キー ss_sold_date_sk** であり、
# 人が書く条件(「1998年3月」)は date_dim を経由しなければならない。
#
# そこでこのスクリプトは同じ範囲を**二通りの方法**でかけて比較する。
#   ① ファクト直接   : WHERE ss_sold_date_sk BETWEEN ... AND ...      (代理キーを直接知っていると仮定)
#   ② ディメンション経由 : JOIN date_dim ... WHERE d_date BETWEEN ...      (実務で実際に使う形)
#
# 二つの方法は**同じ行を読むのに計画が異なって出ることがある。** その差がスタースキーマチューニングの
# 出発点であり、§T-6(クエリダイアグラム)で扱う内容の予告編である。
#
# 使い方:
#   ./t2-selectivity-sweep.sh            # 現在の random_page_cost
#   ./t2-selectivity-sweep.sh 4.0        # random_page_cost=4.0 (HDD 想定) で比較
#
# 前提条件: schema → load → index (§0-4 参照)。統計がないと意味がない。
set -euo pipefail

RPC="${1:-}"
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
  run_sql() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -tAc "$1"; }
else
  run_sql() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -tAc "$1"; }
fi

SETUP=""
[ -n "$RPC" ] && SETUP="SET random_page_cost = $RPC; "

TOTAL=$(run_sql "SELECT count(*) FROM store_sales")
BASE=$(run_sql "SELECT min(d_date_sk) FROM date_dim WHERE d_date >= date '1998-01-01'")
echo "store_sales 総行数: $TOTAL   (基準 d_date_sk=$BASE = 1998-01-01)"
[ -n "$RPC" ] && echo "random_page_cost = $RPC (オーバーライド)"
echo

scan_of() { echo "$1" | grep -oE '(Parallel Seq Scan|Seq Scan|Parallel Index Scan|Index Scan|Bitmap Heap Scan|Index Only Scan)' | head -1; }
# **hit=0 だと PostgreSQL はその項目自体を省略する。** そのため 'shared hit=' で拾うと
# top ノードの行を飛ばして、より深いノードの値を拾ってしまう — テーブルが shared_buffers より大きいと
# (SF=10 など)常にそうなり、buffers 列が時間とまったく合わない小さな値で表示される。
# 最初の 'Buffers: shared' 行を捕まえ、二つの項目をそれぞれ既定値 0 で読む。
buf_of()  { echo "$1" | awk '/Buffers: shared/{h=0;r=0; if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4); if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); printf "hit=%d read=%d", h, r; exit}'; }
ms_of()   { echo "$1" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+'; }

echo "── ① ファクト直接: WHERE ss_sold_date_sk BETWEEN ... ──"
printf "%-10s %12s %8s  %-24s %14s %10s\n" "範囲" "取得行数" "選択度" "スキャン方式" "buffers" "時間(ms)"
printf "%s\n" "--------------------------------------------------------------------------------------"
for D in 1 7 30 90 180 365 550 730 1095 1826; do
  W="ss_sold_date_sk >= $BASE AND ss_sold_date_sk < $BASE + $D"
  M=$(run_sql "SELECT count(*) FROM store_sales WHERE $W")
  P=$(run_sql "SELECT round(100.0 * $M / $TOTAL, 3)")
  Q="SELECT sum(ss_ext_sales_price) FROM store_sales WHERE $W"
  run_sql "$SETUP$Q" > /dev/null
  PLAN=$(run_sql "${SETUP}EXPLAIN (ANALYZE, BUFFERS) $Q")
  printf "%-10s %12s %7s%%  %-24s %14s %10s\n" \
         "${D}日" "$M" "$P" "$(scan_of "$PLAN")" "$(buf_of "$PLAN")" "$(ms_of "$PLAN")"
done
echo

echo "── ② ディメンション経由: JOIN date_dim ON ... WHERE d_date BETWEEN ... ──"
echo "   (同じ行を選ぶが、オプティマイザはファクトテーブルの選択度を**推定**しなければならない)"
printf "%-10s %12s %8s  %-24s %14s %10s\n" "範囲" "取得行数" "選択度" "ファクトのスキャン方式" "buffers" "時間(ms)"
printf "%s\n" "--------------------------------------------------------------------------------------"
for D in 1 7 30 90 180 365 550 730 1095 1826; do
  W="d.d_date >= date '1998-01-01' AND d.d_date < date '1998-01-01' + $D"
  M=$(run_sql "SELECT count(*) FROM store_sales s JOIN date_dim d ON s.ss_sold_date_sk=d.d_date_sk WHERE $W")
  P=$(run_sql "SELECT round(100.0 * $M / $TOTAL, 3)")
  Q="SELECT sum(s.ss_ext_sales_price) FROM store_sales s JOIN date_dim d ON s.ss_sold_date_sk=d.d_date_sk WHERE $W"
  run_sql "$SETUP$Q" > /dev/null
  PLAN=$(run_sql "${SETUP}EXPLAIN (ANALYZE, BUFFERS) $Q")
  # ファクトテーブル側のノードだけを見る (date_dim のスキャンはどのみち小さい)
  FACT=$(echo "$PLAN" | grep -E 'on store_sales' | grep -oE '(Parallel Seq Scan|Seq Scan|Parallel Index Scan|Index Scan|Bitmap Heap Scan|Index Only Scan)' | head -1)
  printf "%-10s %12s %7s%%  %-24s %14s %10s\n" \
         "${D}日" "$M" "$P" "${FACT:-?}" "$(buf_of "$PLAN")" "$(ms_of "$PLAN")"
done
echo

echo "解釈:"
echo "  · ①で分岐点を探す。インデックス → Bitmap → Seq に変わる選択度の区間がそれである。"
echo "  · ②を①と比較する。同じ行数なのに**ディメンションを経由すると分岐点が前倒しになる**傾向がある —"
echo "    オプティマイザがファクト側の選択度を結合前に知ることができず、保守的に見積もるためである。"
echo "  · 実務のクエリは大半が②の形である。①だけを見て「インデックスがよく効く」と判断してはならない。"
echo "  · random_page_cost を変えて再実行すると分岐点が丸ごと移動する —"
echo "    分岐点はデータの性質ではなく**コストモデルのパラメータの関数**である。"
