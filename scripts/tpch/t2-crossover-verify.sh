#!/usr/bin/env bash
# §T-2 発展: 「オプティマイザが計画を切り替えた地点」と「実際に速くなる地点」は異なる。
#
# t2-selectivity-sweep.sh はオプティマイザが *選んだ* 計画を示す。
# 本スクリプトは各範囲で Bitmap と Seq Scan を**両方とも強制実行**して直接比較する。
# 2つの時間が逆転する地点がこのハードウェアの「真の交差点」であり、
# オプティマイザが計画を切り替えた地点との差がそのままコストモデルの誤差である。
#
# 使い方: ./t2-crossover-verify.sh
#         TIMEOUT=5min ./t2-crossover-verify.sh    # 個別実行の制限 (デフォルト 60s)
# 前提条件: schema → load → index 完了
set -uo pipefail

PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"
REPEAT="${REPEAT:-6}"
TIMEOUT="${TIMEOUT:-60s}"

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
  run_file() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -q -f "$1"; }
else
  run_sql() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -tAc "$1"; }
  run_file() { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -q < "$1"; }
fi

TOTAL=$(run_sql "SELECT count(*) FROM lineitem")
PAGES=$(run_sql "SELECT relpages FROM pg_class WHERE relname='lineitem'")
echo "lineitem: $TOTAL 行 / $PAGES ページ"
echo "各組み合わせを ${REPEAT} 回実行した最小値(ms)。最小値はキャッシュが最も温まった状態を表す。"
echo

printf "%-10s %8s %9s  %10s %10s   %-18s %s\n" \
       "範囲" "選択率" "読込ページ" "Bitmap" "SeqScan" "実測の勝者" "オプティマイザの選択"
printf "%s\n" "---------------------------------------------------------------------------------------------------"

timed() {  # $1 = SET 文, $2 = クエリ
  local tmp=/tmp/_t2x.sql out
  { echo "\set ON_ERROR_STOP on";
    echo "\timing on";
    echo "SET statement_timeout = '${TIMEOUT}';";
    echo "$1";
    for _ in $(seq "$REPEAT"); do echo "$2;"; done; } > "$tmp"
  out=$(run_file "$tmp" 2>&1 || true)
  if echo "$out" | grep -q "statement timeout"; then
    echo ">${TIMEOUT}"
    return
  fi
  echo "$out" | grep -oE '^Time: [0-9.]+' | awk '{print $2}' \
    | tail -n $((REPEAT - 1)) | sort -n | head -1
}

for IV in "1 month" "3 month" "6 month" "1 year" "18 month" "20 month" "2 year" "3 year"; do
  W="l_shipdate >= date '1994-01-01' AND l_shipdate < date '1994-01-01' + interval '$IV'"
  Q="SELECT sum(l_extendedprice * l_discount) FROM lineitem WHERE $W"

  MATCHED=$(run_sql "SELECT count(*) FROM lineitem WHERE $W")
  PCT=$(run_sql "SELECT round(100.0 * $MATCHED / $TOTAL, 2)")

  # インデックスベース(ビットマップ)を強制 / 順次スキャンを強制
  T_BITMAP=$(timed "SET enable_seqscan=off;" "$Q")
  T_SEQ=$(timed    "SET enable_bitmapscan=off; SET enable_indexscan=off;" "$Q")

  # ビットマップが実際に読んだページ数
  RP=$(run_sql "SET enable_seqscan=off; EXPLAIN (ANALYZE,BUFFERS) $Q" \
        | awk '/Buffers: shared/{h=0;r=0; if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4); if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); print h+r; exit}')
  RPPCT=$(run_sql "SELECT round(100.0 * ${RP:-0} / $PAGES, 1)")

  CHOSEN=$(run_sql "EXPLAIN $Q" \
        | grep -oE '(Parallel Seq Scan|Seq Scan|Index Scan|Bitmap Heap Scan)' | head -1)

  # 片方でもタイムアウトなら倍率比較は無意味 (文字列が 0 として扱われ誤判定になる)
  WINNER=$(awk -v b="$T_BITMAP" -v s="$T_SEQ" 'BEGIN {
      if (b !~ /^[0-9.]+$/ || s !~ /^[0-9.]+$/) { printf "比較不可(タイムアウト)" }
      else if (b+0 <= 0 || s+0 <= 0)           { printf "比較不可" }
      else if (b+0 <  s+0)                     { printf "Bitmap  (%.2fx)", s/b }
      else                                      { printf "SeqScan (%.2fx)", b/s } }')

  printf "%-10s %7s%% %8s%%  %9sms %9sms   %-18s %s\n" \
         "$IV" "$PCT" "$RPPCT" "$T_BITMAP" "$T_SEQ" "$WINNER" "$CHOSEN"
done

echo
echo "読み方:"
echo "  · '読込ページ%' が 100% に近づくと、ビットマップスキャンはすでにテーブル全体を読んでいることになる。"
echo "    その上にインデックス探索 + ビットマップ生成のコストが加わるので、順次スキャンより速くはなり得ない。"
echo "  · '実測の勝者' が Bitmap → SeqScan に入れ替わる行が、このハードウェアの真の交差点である。"
echo "  · その行と 'オプティマイザの選択' が切り替わる行が異なれば、その差の分だけコストモデルがずれている。"
echo "    (切り替えが遅ければその区間で損をしているということ → random_page_cost 再調整の候補)"
