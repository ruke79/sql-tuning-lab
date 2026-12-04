#!/usr/bin/env bash
# §T-6 実習 — クエリダイアグラムの予測を実行計画で検証する (TPC-DS q19, 6-way スノーフレーク)
#
# Dan Tow 5・6章の規則: ダイアグラムを描き、**最も強いフィルタ(F が最も小さいノード)**から
# 出発して結合ツリーを下っていけ。オプティマイザがその規則に従うか、そして
# **フィルタを弱めると進入点が実際に移るか**を目で確認するのがこの実習である。
#
# q19 のダイアグラム:
#     store_sales (ルート/ディテール, 200万)
#        ↓ ss_item_sk        → item        [i_manager_id = 8         F ≈ 1/100]
#        ↓ ss_sold_date_sk   → date_dim    [d_year=1998, d_moy=11    F ≈ 1/60 ]
#        ↓ ss_customer_sk    → customer
#                                ↓ c_current_addr_sk → customer_address
#        ↓ ss_store_sk       → store       [substr(ca_zip)<>substr(s_zip) : 結合後フィルタ]
#
# item のフィルタだけを段階的に弱め、残りは固定する — §T-0 原則 ①(一度に一つ)。
#
# 使い方:
#   ./t6-query-diagram.sh          # 既定 5回測定
#   ./t6-query-diagram.sh 8
#
# 前提条件: tpcds schema → load → index (§0-4)
set -uo pipefail

REPEAT="${1:-5}"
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
  sql() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -X -q -tAc "$1"; }
else
  sql() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -X -q -tAc "$1"; }
fi

if ! sql "SELECT 1 FROM date_dim LIMIT 1" >/dev/null 2>&1; then
  echo "  date_dim がありません。先に:"
  echo "    ./gradlew :tpcds:bootRun --args=\"generate --sales=2000000\""
  echo "    ./gradlew :tpcds:bootRun --args=\"schema --db=postgres\""
  echo "    ./gradlew :tpcds:bootRun --args=\"load   --db=postgres\""
  echo "    ./gradlew :tpcds:bootRun --args=\"index  --db=postgres\""
  exit 1
fi

q() {  # $1 = item フィルタ
  cat <<EOF
select i_brand_id, i_brand, i_manufact_id, i_manufact, sum(ss_ext_sales_price) ext_price
from date_dim, store_sales, item, customer, customer_address, store
where d_date_sk = ss_sold_date_sk and ss_item_sk = i_item_sk
  and $1 and d_moy = 11 and d_year = 1998
  and ss_customer_sk = c_customer_sk and c_current_addr_sk = ca_address_sk
  and substr(ca_zip,1,5) <> substr(s_zip,1,5) and ss_store_sk = s_store_sk
group by i_brand_id, i_brand, i_manufact_id, i_manufact
order by ext_price desc, i_brand limit 100
EOF
}

ms_of() { echo "$1" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+'; }

# 最小値(N回) — 1回の測定はキャッシュ状態を測っているのであって、クエリを測っているのではない(§T-0 原則 ④・⑤)。
best_ms() {
  local Q="$1" b="" v
  sql "EXPLAIN (ANALYZE) $Q" >/dev/null 2>&1        # ウォームアップ
  for _ in $(seq "$REPEAT"); do
    v=$(ms_of "$(sql "EXPLAIN (ANALYZE) $Q")")
    [ -z "$b" ] && b="$v" || b=$(awk -v a="$b" -v c="$v" 'BEGIN{print (c+0<a+0)?c:a}')
  done
  echo "$b"
}

# 計画の**最も深い(=最初にアクセスする)スキャンノード** = オプティマイザが選んだ進入点
driver_of() {
  sql "EXPLAIN (COSTS OFF) $1" \
    | grep -oE '(Parallel Seq Scan|Seq Scan|Bitmap Heap Scan|Index Only Scan|Index Scan) on [a-z_]+' \
    | head -1
}
methods_of() {
  sql "EXPLAIN (COSTS OFF) $1" | grep -oE '(Nested Loop|Hash Join|Merge Join)' \
    | sort | uniq -c | awk '{printf "%s×%s ", $3" "$4, $1}'
}

FILTERS=(
  "i_manager_id = 8|= 8"
  "i_manager_id between 1 and 5|1~5"
  "i_manager_id between 1 and 10|1~10"
  "i_manager_id between 1 and 25|1~25"
  "i_manager_id between 1 and 50|1~50"
  "i_manager_id between 1 and 100|1~100(フィルタなし)"
)

NITEM=$(sql "SELECT count(*) FROM item")
echo "§T-6 クエリダイアグラム — q19 の進入点はフィルタが決める"
echo "item ${NITEM} 行 / store_sales $(sql "SELECT count(*) FROM store_sales") 行 · 各条件 ${REPEAT}回の最小値"
echo

printf "%-14s %8s %10s  %-34s %-26s %10s\n" "i_manager_id" "item行" "F(item)" "進入点(最も深いスキャン)" "結合方式" "時間(ms)"
printf "%s\n" "-------------------------------------------------------------------------------------------------------------"
for pair in "${FILTERS[@]}"; do
  F="${pair%%|*}"; L="${pair##*|}"
  M=$(sql "SELECT count(*) FROM item WHERE $F")
  P=$(sql "SELECT round(100.0*$M/$NITEM,1)")
  Q="$(q "$F")"
  printf "%-14s %8s %9s%%  %-34s %-26s %10s\n" \
    "$L" "$M" "$P" "$(driver_of "$Q")" "$(methods_of "$Q")" "$(best_ms "$Q")"
done
echo

# ── ダイアグラムが予測した進入点を強制的に塞いでみる ──────────────────────
# 強いフィルタでのみ損が出るかを確かめるには、**弱いフィルタ側も一緒に測らなければ**ならない。
# 強い側だけ測って「弱い側はどうせ同じだろう」と書けば、それは測定ではなく推測である。
best_noNL() {
  local Q="$1" b="" v
  sql "SET enable_nestloop=off; EXPLAIN (ANALYZE) $Q" >/dev/null 2>&1
  for _ in $(seq "$REPEAT"); do
    v=$(ms_of "$(sql "SET enable_nestloop=off; EXPLAIN (ANALYZE) $Q")")
    [ -z "$b" ] && b="$v" || b=$(awk -v a="$b" -v c="$v" 'BEGIN{print (c+0<a+0)?c:a}')
  done
  echo "$b"
}

echo "── 検証: NL の進入を塞ぐとどこで損が出るか ──"
printf "%-24s %12s %12s %8s\n" "フィルタ" "自然な計画" "NL 禁止" "倍率"
printf "%s\n" "-----------------------------------------------------------"
for pair in "i_manager_id = 8|= 8 (1%)" \
            "i_manager_id between 1 and 10|1~10 (10%)" \
            "i_manager_id between 1 and 100|1~100 (100%)"; do
  F="${pair%%|*}"; L="${pair##*|}"
  QS="$(q "$F")"
  NAT=$(best_ms "$QS"); BLK=$(best_noNL "$QS")
  printf "%-24s %10s ms %10s ms %7sx\n" "$L" "$NAT" "$BLK" \
         "$(awk -v a="$NAT" -v b="$BLK" 'BEGIN{printf "%.2f", b/a}')"
done
echo

echo "解釈:"
echo "  · フィルタが強いとき(1%)、オプティマイザは item から出発し NL で store_sales に突っ込んでいく。"
echo "    このとき使われるインデックスは store_sales_pkey(ss_item_sk, ss_ticket_number) の先頭カラムである —"
echo "    ダイアグラムが「アイテムから下れ」と言ったその経路が実在する。"
echo "  · フィルタを弱めると進入点が**date_dim に移り**、さらに弱めると NL がすべて"
echo "    Hash に変わり、ディメンションテーブル群が Seq Scan になる。"
echo "    → 「結合順序はフィルタ比率が決める」(Tow 6章)の直接観測。"
echo "  · ただし NL は**完全には消えない。** フィルタなしの区間でも結合方式の列に"
echo "    'Loop ×1' が残る — date_dim(60行) → store_sales を idx_ss_sold_date で"
echo "    突っ込んでいくその一つである。そのため NL を禁止するとフィルタなしでも損が出る。"
echo "    損の倍率は 5.4x → 3.5x → 2.0x と**縮むだけで 0 にはならない。**"
echo "    (「弱い区間ではどうせ Hash だから差はないだろう」と先に書いておいたが、測定で覆された)"
echo "  · 注意: この表の時間は**最小値**である。1回の測定はキャッシュ状態を測るものなので、"
echo "    最強フィルタの区間がかえって一番遅く出る錯覚が生じる(実際に経験した, §T-0 原則 ④)。"
