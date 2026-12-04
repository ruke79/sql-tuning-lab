#!/usr/bin/env bash
# §T-2 実習の自動化: 検索範囲を広げながら Index Scan → Seq Scan の切り替え点を探す。
#
# Dan Tow 『SQL Tuning』 2章: 「全体の 20% 超ならフルスキャン、0.5% 未満ならインデックス」
# その切り替え点が自分のハードウェア/設定で実際に何 % なのかを直接測定するのが目的である。
#
# 使い方:
#   ./t2-selectivity-sweep.sh                      # デフォルト (random_page_cost の現在値)
#   ./t2-selectivity-sweep.sh 4.0                  # random_page_cost=4.0 (HDD 想定) で比較
#
# 前提条件: tpch スキーマ + データロード + index コマンドまで完了した状態
set -euo pipefail

RPC="${1:-}"                       # random_page_cost のオーバーライド (任意)
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

# psql がローカルにあれば直接、なければ docker exec で実行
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
  run_sql() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -tAc "$1"; }
else
  run_sql() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -tAc "$1"; }
fi

SETUP=""
[ -n "$RPC" ] && SETUP="SET random_page_cost = $RPC; "

TOTAL=$(run_sql "SELECT count(*) FROM lineitem")
echo "lineitem 総行数: $TOTAL"
[ -n "$RPC" ] && echo "random_page_cost = $RPC (オーバーライド)"
echo
printf "%-10s %12s %8s  %-26s %12s %10s\n" \
       "範囲" "該当行数" "選択率" "スキャン方式" "buffers" "時間(ms)"
printf "%s\n" "------------------------------------------------------------------------------------------"

for IV in "1 day" "15 day" "1 month" "3 month" "6 month" "1 year" "18 month" "20 month" "2 year" "3 year"; do
  WHERE="l_shipdate >= date '1994-01-01' AND l_shipdate < date '1994-01-01' + interval '$IV'"

  MATCHED=$(run_sql "SELECT count(*) FROM lineitem WHERE $WHERE")
  PCT=$(run_sql "SELECT round(100.0 * $MATCHED / $TOTAL, 3)")

  Q="SELECT sum(l_extendedprice * l_discount) FROM lineitem WHERE $WHERE"

  # ウォームアップ 1 回 (キャッシュ状態を揃えて公平に比較)
  run_sql "$SETUP$Q" > /dev/null

  PLAN=$(run_sql "${SETUP}EXPLAIN (ANALYZE, BUFFERS) $Q")
  SCAN=$(echo "$PLAN" | grep -oE '(Parallel Seq Scan|Seq Scan|Parallel Index Scan|Index Scan|Bitmap Heap Scan|Index Only Scan)' | head -1)
  # **hit=0 だと PostgreSQL はその項目自体を省略する。** そのため 'shared hit=' で拾うと
  # top ノードの行を飛ばしてより深いノードの値を拾ってしまう — テーブルが shared_buffers より大きいと
  # (SF=10 など) 常にそうなり、buffers 列が時間とまったく合わない小さな値で出力される。
  # 最初の 'Buffers: shared' 行を取り、2 項目をそれぞれデフォルト 0 で読む。
  BUF=$(echo "$PLAN"  | awk '/Buffers: shared/{h=0;r=0; if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4); if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); printf "hit=%d read=%d", h, r; exit}')
  MS=$(echo "$PLAN"   | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+')
  JIT=$(echo "$PLAN"  | grep -qE '^JIT:' && echo " +JIT" || echo "")

  printf "%-10s %12s %7s%%  %-26s %12s %10s%s\n" \
         "$IV" "$MATCHED" "$PCT" "$SCAN" "$BUF" "$MS" "$JIT"
done

echo
echo "物理的相関 (correlation: 1.0 = インデックス順と格納順が一致, 0 = 完全に分散):"
run_sql "SELECT '  ' || attname || ' = ' || round(correlation::numeric, 4)
         FROM pg_stats WHERE tablename='lineitem'
           AND attname IN ('l_shipdate','l_orderkey') ORDER BY attname"

echo
echo "観察ポイント:"
echo "  · スキャン方式が Index Scan → Bitmap Heap Scan → Parallel Seq Scan へ"
echo "    切り替わる選択率を記録する。その値がこのハードウェア/設定での「真の切り替え点」である。"
echo "  · 本の 0.5% / 20% 基準とどれほど違うか?"
echo "  · l_shipdate の correlation が 0 に近ければ、インデックス順と格納順が無関係だということ。"
echo "    そのため狭い範囲を除けば plain Index Scan の代わりに Bitmap Heap Scan が選ばれる。"
echo "    (ビットマップスキャンは TID を事前にソートしてランダムアクセスを順次アクセスに変える手法で、"
echo "     2003年の本が言う '0.5%~20% のグレーゾーン' に対する現代のオプティマイザの答えである)"
echo "  · ./t2-selectivity-sweep.sh 4.0 で再実行し、HDD 想定での切り替え点と比較する。"
