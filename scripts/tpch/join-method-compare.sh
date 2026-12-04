#!/usr/bin/env bash
# §T-3 実習: 同じクエリを結合方式だけ変えて強制実行し、比較する。
#
# Dan Tow 2・6・9章: NL は少量+インデックスでロバスト、Hash は小さい側がメモリに収まるとき最良、
# フィルタのない大量結合は Hash/Merge が有利。
# その主張を自分のデータで直接確認するのが目的である。
#
# 使い方:
#   ./join-method-compare.sh q03            # 狭いフィルタの 3-way 結合
#   ./join-method-compare.sh q05            # 6-way 結合
#   ./join-method-compare.sh q09            # フィルタの弱い大量結合 (NL が悲惨になる例)
#   ./join-method-compare.sh q03 5          # 繰り返し 5 回 (デフォルト 4)
#   TIMEOUT=5min ./join-method-compare.sh q03   # 個別実行の制限時間 (デフォルト 60s)
#
# 結合方式を強制すると、オプティマイザが決して選ばなかったはずの計画になるため
# 数十分〜無期限にかかり得る。statement_timeout で打ち切り「中断」と表示する。
# 中断そのものが結果である — 「この方式はこのデータでは使えない」という意味だからだ。
#
# 前提条件: schema → load → index 完了
set -uo pipefail

QNAME="${1:-q03}"
# モジュールを切り替えられるよう一箇所にまとめた。デフォルトは tpch なので従来の使い方はそのまま。
# tpcds で使うには scripts/tpcds/join-method-compare.sh を使う(同じスクリプトを呼び出す)。
MODULE="${MODULE:-tpch}"
DBNAME="${DBNAME:-$MODULE}"
REPEAT="${2:-4}"
TIMEOUT="${TIMEOUT:-60s}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

# クエリファイルの場所 (プロジェクトルート基準 / スクリプト位置基準の両方を試す)
HERE="$(cd "$(dirname "$0")" && pwd)"
for CAND in "$HERE/../../$MODULE/src/main/resources/queries/$QNAME.sql" \
            "./$MODULE/src/main/resources/queries/$QNAME.sql"; do
  [ -f "$CAND" ] && QFILE="$CAND" && break
done
if [ -z "${QFILE:-}" ]; then
  echo "クエリファイルが見つからない: $QNAME.sql"
  echo "利用可能: $(ls "$HERE/../../$MODULE/src/main/resources/queries/" 2>/dev/null | sed 's/\.sql$//' | tr '\n' ' ')"
  exit 1
fi
QUERY=$(grep -v '^\s*--' "$QFILE" | sed 's/;\s*$//')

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
  run_file() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d "$DBNAME" -q -f "$1"; }
  run_sql()  { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d "$DBNAME" -tAc "$1"; }
else
  run_file() { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d "$DBNAME" -q < "$1"; }
  run_sql()  { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d "$DBNAME" -tAc "$1"; }
fi

echo "クエリ: $QNAME   (繰り返し ${REPEAT} 回, 最小値基準, 個別制限時間 ${TIMEOUT})"

# 事前チェック: インデックスがなければ NL 強制は必ず暴走する。あらかじめ知らせる。
NIDX=$(run_sql "SELECT count(*) FROM pg_indexes WHERE schemaname='public' AND tablename IN ('lineitem','orders','customer')" 2>/dev/null | tr -d ' ')
if [ "${NIDX:-0}" -eq 0 ]; then
  echo
  echo "  [警告] lineitem/orders/customer にインデックスが一つもない。"
  echo "         NL 強制はフルスキャンの繰り返しになり、必ず制限時間に引っかかる。"
  echo "         先に実行すること:  ./gradlew :$MODULE:bootRun --args=\"index --db=postgres\""
fi
echo
printf "%-26s %-42s %12s %10s\n" "強制条件" "実際に使われた結合" "buffers" "時間(ms)"
printf "%s\n" "------------------------------------------------------------------------------------------------"

compare() {  # $1 = ラベル, $2 = SET 文
  local tmp=/tmp/_t3.sql out MS PLAN JOINS BUF

  # まず計画を見る (EXPLAIN だけなら実行しないので安全で即座に終わる)
  local PLANONLY
  PLANONLY=$(run_sql "$2 EXPLAIN $QUERY" 2>&1 || true)
  JOINS=$(echo "$PLANONLY" | grep -oE '(Nested Loop|Hash Join|Merge Join)' \
          | sort | uniq -c | awk '{printf "%s x%s  ", $2" "$3, $1}')

  # 実測: statement_timeout で暴走する計画を打ち切る。
  # ON_ERROR_STOP で最初のタイムアウト時点で即中断 → 繰り返し回数分は待たない。
  { echo "\set ON_ERROR_STOP on";
    echo "\timing on";
    echo "SET statement_timeout = '${TIMEOUT}';";
    echo "$2";
    for _ in $(seq "$REPEAT"); do echo "$QUERY;"; done; } > "$tmp"
  out=$(run_file "$tmp" 2>&1 || true)

  if echo "$out" | grep -q "statement timeout"; then
    printf "%-26s %-42s %12s %10s\n" "$1" "${JOINS:-?}" "-" ">${TIMEOUT} 中断"
    return
  fi

  MS=$(echo "$out" | grep -oE '^Time: [0-9.]+' | awk '{print $2}' \
        | tail -n $((REPEAT - 1)) | sort -n | head -1)

  PLAN=$(run_sql "$2 SET statement_timeout='${TIMEOUT}'; EXPLAIN (ANALYZE, BUFFERS) $QUERY" 2>&1 || true)
  BUF=$(echo "$PLAN" | awk '/Buffers: shared/{h=0;r=0; if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4); if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); printf "hit=%d read=%d", h, r; exit}')
  printf "%-26s %-42s %12s %10s\n" "$1" "${JOINS:-?}" "${BUF:-?}" "${MS:-?}"
}

compare "オプティマイザ自律選択"  ""
compare "Hash 禁止"           "SET enable_hashjoin=off;"
compare "Hash+Merge 禁止(NLのみ)" "SET enable_hashjoin=off; SET enable_mergejoin=off;"
compare "NL 禁止"             "SET enable_nestloop=off;"

echo
echo "読み方:"
echo "  · 'オプティマイザ自律選択' が他の行より遅ければ、コストモデルがずれている。"
echo "  · '>${TIMEOUT} 中断' は失敗ではなく結果である。その結合方式がこのデータでは"
echo "    使えないという意味で、通常は内側テーブルに使えるインデックスがないときに起きる。"
echo "    (NL が「ロバスト」であるには内側の結合キーのインデックスが前提となる — 本の 6・9章)"
echo "  · buffers(LIO) と時間が同じ方向に動くかどうかも併せて見る。"
echo "    LIO が増えたのに速いなら、アクセス回数よりアクセス単価が効いている状況である。"
echo "  · 自律選択が Hash なのに NL が中断するなら、lineitem の l_orderkey のクラスタリングが"
echo "    崩れている可能性がある(§T-2 の CLUSTER 実習後の状態)。以下で確認:"
echo "      SELECT attname, correlation FROM pg_stats"
echo "      WHERE tablename='lineitem' AND attname IN ('l_orderkey','l_shipdate');"
