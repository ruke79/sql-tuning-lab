#!/usr/bin/env bash
# §T-8 実習: 結合キー+フィルタの複合インデックスが NL をどれだけ生かすかを測定する。
#
# Dan Tow 9章(Merged Join and Filter Index): 外部キーとフィルタ列を1つのインデックスにまとめると
# テーブル(ヒープ) に行く前にインデックスの段階で行を捨てられる。
# q03 の lineitem probe が全体 LIO の 60% を使うことは §T-5 で確認済みで、
# そのノードを狙い撃ちするのがこの実習である。
#
# 確認すること:
#   1) l_shipdate が Filter → Index Cond に上がるか
#   2) Rows Removed by Filter が消えるか
#   3) その結果 NL が再び Hash に勝つか
#   4) カバリング(INCLUDE)まで行くとさらに良くなるか — どこで止めるべきか
#
# 使い方:
#   ./t8-combined-index.sh            # デフォルト 6ラウンド
#   ./t8-combined-index.sh 10         # 10ラウンド
#
# このスクリプトは条件群を**1ラウンドの中で交互(interleave)に**測定する。
# 条件 A を N回、次に条件 B を N回測る batch 方式は、その間の時間帯ドリフトを
# 条件の差と誤認させる — 実際にこの実習でその誤判定が一度あった(§T-0 原則 6)。
#
# 前提条件: schema → load → index 完了 (+ VACUUM ANALYZE 推奨)
set -uo pipefail

ROUNDS="${1:-6}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

HERE="$(cd "$(dirname "$0")" && pwd)"
for CAND in "$HERE/../../tpch/src/main/resources/queries/q03.sql" \
            "./tpch/src/main/resources/queries/q03.sql"; do
  [ -f "$CAND" ] && QFILE="$CAND" && break
done
if [ -z "${QFILE:-}" ]; then
  echo "q03.sql が見つかりません。"
  exit 1
fi
QUERY=$(grep -v '^\s*--' "$QFILE" | sed 's/;\s*$//' | tr '\n' ' ')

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
  run_sql() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q -tAc "$1"; }
else
  run_sql() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -X -q -tAc "$1"; }
fi

# 事前チェック
NIDX=$(run_sql "SELECT count(*) FROM pg_indexes WHERE schemaname='public' AND tablename='lineitem'" | tr -d ' ')
if [ "${NIDX:-0}" -lt 2 ]; then
  echo "  [警告] lineitem のインデックスが足りません。先に実行してください:"
  echo "         ./gradlew :tpch:bootRun --args=\"index --db=postgres\""
  echo
fi

# 実行時間(ms) 1回
one() { run_sql "$1 EXPLAIN (ANALYZE, BUFFERS) $QUERY" | grep "Execution Time" | grep -oE "[0-9]+\.[0-9]+"; }

# インデックス状態の切り替え ($1 = 作るインデックスの DDL、空ならデフォルト状態)
setidx() {
  run_sql "SET client_min_messages=warning;
           DROP INDEX IF EXISTS idx_li_orderkey_shipdate; DROP INDEX IF EXISTS idx_li_cover;" >/dev/null 2>&1
  [ -n "$1" ] && run_sql "$1" >/dev/null 2>&1
  run_sql "ANALYZE lineitem;" >/dev/null 2>&1
}

IDX_COMBINED="CREATE INDEX idx_li_orderkey_shipdate ON lineitem (l_orderkey, l_shipdate)"
IDX_COVER="CREATE INDEX idx_li_cover ON lineitem (l_orderkey, l_shipdate) INCLUDE (l_extendedprice, l_discount)"

echo "§T-8 複合インデックス — ${ROUNDS}ラウンド交互測定"
echo

# ── 1) 計画がどう変わるかを先に見せる (この実習の核心) ─────────────
echo "── lineitem probe ノードの変化 ──"
for pair in "デフォルト(lineitem_pkey)|" "複合インデックス|$IDX_COMBINED" "カバリングインデックス|$IDX_COVER"; do
  label="${pair%%|*}"; ddl="${pair#*|}"
  setidx "$ddl"
  one "SET enable_nestloop=on;" >/dev/null   # ウォームアップ
  echo "[$label]"
  # lineitem ノードからそのノードの Buffers 行までだけを切り出す
  # (-A4 で切るとノードが短いとき、後続の Planning の Buffers までついてくる)
  run_sql "SET enable_nestloop=on; EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) $QUERY" \
    | awk '/on lineitem/{f=1} f{print; if(/Buffers: shared hit/) exit}' \
    | grep -E "on lineitem|Index Cond|Filter:|Rows Removed|Heap Fetches|Buffers: shared hit" \
    | sed 's/^ */  /'
  echo
done

# ── 2) 時間測定 (交互) ────────────────────────────────────────────────
A=""; B=""; C=""; H=""
echo "── 測定中 (${ROUNDS}ラウンド) ──"
for r in $(seq 1 "$ROUNDS"); do
  setidx "";            one "SET enable_nestloop=on;" >/dev/null
  A="$A $(one 'SET enable_nestloop=on;')"
  H="$H $(one 'SET enable_nestloop=off;')"
  setidx "$IDX_COMBINED"; one "SET enable_nestloop=on;" >/dev/null
  B="$B $(one 'SET enable_nestloop=on;')"
  setidx "$IDX_COVER";    one "SET enable_nestloop=on;" >/dev/null
  C="$C $(one 'SET enable_nestloop=on;')"
  printf "."
done
echo; echo

stat() { echo "$1" | tr ' ' '\n' | grep -v '^$' | sort -g \
  | awk -v l="$2" '{a[NR]=$1} END{printf "%-28s min=%8.1f   median=%8.1f\n", l, a[1], a[int(NR/2)+1]}'; }

printf "%-28s %s\n" "条件" "実行時間(ms)"
printf "%s\n" "---------------------------------------------------------------"
stat "$A" "① NL、複合インデックスなし"
stat "$B" "② NL + 複合インデックス"
stat "$C" "③ NL + カバリングインデックス"
stat "$H" "④ Hash (インデックスと無関係)"
echo
echo "解釈:"
echo "  ①→② で時間が減り、②が④より速くなったなら、複合インデックスが結合方式の判定を覆したということだ。"
echo "  ②→③ の利得が小さければ、残るコストは B-tree の降下そのものなので、②で止めるのが正しい。"
echo "  (probe 74,024回 × 約 3 buffers ≈ 222,000 が NL の下限である)"
echo

# ── 3) ボトルネックが移った orders probe に同じ手法を適用する ─────────────
echo "════════════════════════════════════════════════════════════════"
echo "続いて: orders probe (②を適用するとここが新たなボトルネックになる)"
echo "════════════════════════════════════════════════════════════════"
echo

setidx "$IDX_COMBINED"   # ② の状態に固定
run_sql "SET client_min_messages=warning;
         DROP INDEX IF EXISTS idx_ord_custkey_orderdate;
         CREATE INDEX IF NOT EXISTS idx_orders_custkey ON orders(o_custkey);
         ANALYZE orders;" >/dev/null 2>&1
one "SET enable_nestloop=on;" >/dev/null

show_orders() {
  run_sql "SET enable_nestloop=on; EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) $QUERY" \
    | awk '/on orders/{f=1} f{print; if(/Buffers: shared hit/) exit}' \
    | grep -E "on orders|Index Cond|Filter:|Rows Removed|Buffers: shared hit" | sed 's/^ */  /'
}
echo "[改善前]"; show_orders; echo

# 複合インデックスを作ってもオプティマイザが使わないことを見せる
run_sql "CREATE INDEX idx_ord_custkey_orderdate ON orders (o_custkey, o_orderdate); ANALYZE orders;" >/dev/null 2>&1
one "SET enable_nestloop=on;" >/dev/null
echo "[複合インデックスを作った直後 — 狭いインデックスがまだ残っている]"; show_orders
echo "  ↑ 作ったのに狭いインデックスを使い続けるなら、それがこの実習の核心だ。"
echo "     推定コストの差が 2% 未満なので、小さい方が勝つ:"
run_sql "EXPLAIN $QUERY" | grep -E "Index Scan.*orders" | sed 's/^ */       /'
echo

run_sql "SET client_min_messages=warning; DROP INDEX IF EXISTS idx_orders_custkey; ANALYZE orders;" >/dev/null 2>&1
one "SET enable_nestloop=on;" >/dev/null
echo "[狭いインデックスを消した後]"; show_orders; echo

# orders 段階の時間比較 (交互)
D=""; E=""
for r in $(seq 1 "$ROUNDS"); do
  run_sql "SET client_min_messages=warning; DROP INDEX IF EXISTS idx_ord_custkey_orderdate;
           CREATE INDEX IF NOT EXISTS idx_orders_custkey ON orders(o_custkey); ANALYZE orders;" >/dev/null 2>&1
  one "SET enable_nestloop=on;" >/dev/null
  D="$D $(one 'SET enable_nestloop=on;')"
  run_sql "SET client_min_messages=warning; DROP INDEX IF EXISTS idx_orders_custkey;
           CREATE INDEX IF NOT EXISTS idx_ord_custkey_orderdate ON orders(o_custkey,o_orderdate); ANALYZE orders;" >/dev/null 2>&1
  one "SET enable_nestloop=on;" >/dev/null
  E="$E $(one 'SET enable_nestloop=on;')"
  printf "."
done
echo; echo
stat "$D" "② orders 狭いインデックス"
stat "$E" "③ orders 複合インデックス"
echo
echo "解釈:"
echo "  (A) と (A,B) が共存すると、PostgreSQL は「より小さい」という理由で狭い方を選び続ける。"
echo "  (A) は (A,B) の先頭部分集合なので機能的には重複しているのに、である。"
echo "  → 広いインデックスを作ったなら、狭い方を必ず消さなければならない。"
echo
echo "後片付け:"
echo "  psql -d tpch -c \"DROP INDEX IF EXISTS idx_li_orderkey_shipdate, idx_li_cover,"
echo "                    idx_ord_custkey_orderdate;"
echo "                    CREATE INDEX IF NOT EXISTS idx_orders_custkey ON orders(o_custkey);\""
