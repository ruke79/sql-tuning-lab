#!/usr/bin/env bash
# §T-2 (TPC-DS 版) — 本当の分岐点はどこか、オプティマイザはどこで切り替えるか。
#
# t2-selectivity-sweep.sh は「オプティマイザが何を選んだか」を見せる。しかしその選択が
# **正しかったかは別問題**である。ここでは二つの方式をそれぞれ強制して実行し、実測の勝者を決め、
# オプティマイザの選択と比較する。両者が食い違う区間こそが損をしている区間である。
#
# tpch 版との違い: スタースキーマではフィルタがディメンション(date_dim)にかかるので、
# **ディメンション経由の形**でも併せて測る。ファクトに直接かける形だけを測ると実務からかけ離れる。
#
# 使い方:
#   ./t2-crossover-verify.sh          # 各組み合わせ 4回、最小値を比較
#   ./t2-crossover-verify.sh 6        # 6回
#
# 前提条件: schema → load → index
set -euo pipefail

REPEAT="${1:-4}"
TIMEOUT="${TIMEOUT:-60s}"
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
  run_sql()  { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -tAc "$1"; }
  run_file() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -q -f "$1"; }
else
  run_sql()  { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -tAc "$1"; }
  run_file() { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -q < "$1"; }
fi

TOTAL=$(run_sql "SELECT count(*) FROM store_sales")
PAGES=$(run_sql "SELECT relpages FROM pg_class WHERE relname='store_sales'")
BASE=$(run_sql "SELECT min(d_date_sk) FROM date_dim WHERE d_date >= date '1998-01-01'")
echo "store_sales: $TOTAL 行 / $PAGES ページ"
echo "各組み合わせを ${REPEAT}回実行した最小値(ms) — 初回は捨てる(キャッシュ未充填)。"
echo

timed() {  # $1 = SET 文, $2 = クエリ
  local tmp=/tmp/_t2x_ds.sql out
  { echo "\\set ON_ERROR_STOP on"; echo "\\timing on";
    echo "SET statement_timeout = '${TIMEOUT}';"; echo "$1";
    for _ in $(seq "$REPEAT"); do echo "$2;"; done; } > "$tmp"
  out=$(run_file "$tmp" 2>&1 || true)
  echo "$out" | grep -q "statement timeout" && { echo ">${TIMEOUT}"; return; }
  echo "$out" | grep -oE '^Time: [0-9.]+' | awk '{print $2}' \
    | tail -n $((REPEAT - 1)) | sort -n | head -1
}

sweep() {  # $1 = ラベル, $2 = クエリテンプレート関数名
  printf "%-8s %8s %11s %11s   %-14s %s\n" "範囲" "選択度" "インデックス経路" "SeqScan" "実測の勝者" "オプティマイザの選択"
  printf "%s\n" "----------------------------------------------------------------------------------------"
  for D in 30 90 180 365 550 730; do
    local W Q M P TI TS WIN CHOSE
    if [ "$1" = "fact" ]; then
      W="ss_sold_date_sk >= $BASE AND ss_sold_date_sk < $BASE + $D"
      Q="SELECT sum(ss_ext_sales_price) FROM store_sales WHERE $W"
      M=$(run_sql "SELECT count(*) FROM store_sales WHERE $W")
    else
      W="d.d_date >= date '1998-01-01' AND d.d_date < date '1998-01-01' + $D"
      Q="SELECT sum(s.ss_ext_sales_price) FROM store_sales s JOIN date_dim d ON s.ss_sold_date_sk=d.d_date_sk WHERE $W"
      M=$(run_sql "SELECT count(*) FROM store_sales s JOIN date_dim d ON s.ss_sold_date_sk=d.d_date_sk WHERE $W")
    fi
    P=$(run_sql "SELECT round(100.0 * $M / $TOTAL, 2)")
    TI=$(timed "SET enable_seqscan=off;" "$Q")
    TS=$(timed "SET enable_indexscan=off; SET enable_bitmapscan=off;" "$Q")
    # オプティマイザが自然な状態で何を選んだか (ファクトノード基準)
    CHOSE=$(run_sql "EXPLAIN $Q" | grep -E 'store_sales' \
            | grep -oE '(Parallel Seq Scan|Seq Scan|Parallel Index Scan|Index Scan|Bitmap Heap Scan|Index Only Scan)' | head -1)
    WIN=$(awk -v a="$TI" -v b="$TS" 'BEGIN{
            if (a ~ /^>/) {print "SeqScan"; exit}
            if (b ~ /^>/) {print "インデックス経路"; exit}
            printf (a+0 < b+0) ? "インデックス経路" : "SeqScan" }')
    printf "%-8s %7s%% %11s %11s   %-14s %s\n" "${D}日" "$P" "$TI" "$TS" "$WIN" "${CHOSE:-?}"
  done
}

echo "── ① ファクト直接 (ss_sold_date_sk 範囲) ──"
sweep fact
echo
echo "── ② ディメンション経由 (date_dim 結合) ──"
sweep dim
echo
echo "解釈:"
echo "  · 「実測の勝者」と「オプティマイザの選択」が食い違う行が損をしている区間である。"
echo "  · ①と②の分岐点の位置を比較する。ディメンションを経由すると、オプティマイザはファクト側の選択度を"
echo "    結合前に知ることができず、より早く Seq に切り替わる傾向がある。"
echo "  · ここで得た分岐点はこの機器・このキャッシュ状態での値である。random_page_cost と"
echo "    shared_buffers を変えると移動する(§T-2 tpch 版で実測)。"
