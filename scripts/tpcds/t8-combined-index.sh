#!/usr/bin/env bash
# §T-8 実習 (TPC-DS 版) — 結合キー + フィルタの複合インデックスがファクトの probe をどれだけ減らすか。
#
# Dan Tow 9章(Merged Join and Filter Index): 外部キーとフィルタカラムを一つのインデックスにまとめると、
# ヒープに行く**前に**インデックスのレベルで行を捨てられる。
#
# tpch 版との違い — ここがスタースキーマ固有のポイントである:
#   · tpch では結合キー(l_orderkey)とフィルタ(l_shipdate)が**異なる性質**だった。
#   · tpcds でファクトを突く結合キーは ss_item_sk で、フィルタも代理キー(ss_sold_date_sk)である。
#     つまり**二つの代理キーをまとめる**形になる。
#   · さらに store_sales の PK が既に (ss_item_sk, ss_ticket_number) なので、
#     先頭カラムが同じインデックスが**既に存在する。** tpch では「狭いインデックスを消せ」が
#     結論だったが、ここではその狭いインデックスが PK なので消せない — だから結果が異なる。
#
# §T-6 で最強フィルタ(i_manager_id=8)のとき、オプティマイザが item から出発して NL で
# store_sales を突くことを確認した。このスクリプトは**その probe ノード一つ**を攻略する。
#
# 使い方:
#   ./t8-combined-index.sh          # 既定 6ラウンド
#   ./t8-combined-index.sh 10
#
# 前提条件: tpcds schema → load → index (§0-4)
set -uo pipefail

ROUNDS="${1:-6}"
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

if ! sql "SELECT 1 FROM store_sales LIMIT 1" >/dev/null 2>&1; then
  echo "  store_sales がありません。§0-4 の tpcds 準備コマンドを先に実行してください。"
  exit 1
fi

BASE=$(sql "SELECT min(d_date_sk) FROM date_dim WHERE d_date >= date '1999-01-01'")
[ -z "$BASE" ] && { echo "date_dim が空です。"; exit 1; }

# 結合キー(ss_item_sk)で探し、フィルタ(ss_sold_date_sk 1年分)で捨てる形 — Tow 9章の原型
QUERY="select i_brand_id, sum(ss_ext_sales_price)
       from item, store_sales
       where ss_item_sk = i_item_sk and i_manager_id = 8
         and ss_sold_date_sk >= $BASE and ss_sold_date_sk < $BASE + 365
       group by i_brand_id order by 2 desc limit 20"

IDX_COMBINED="CREATE INDEX idx_ss_item_solddate ON store_sales (ss_item_sk, ss_sold_date_sk)"
IDX_COVER="CREATE INDEX idx_ss_cover ON store_sales (ss_item_sk, ss_sold_date_sk) INCLUDE (ss_ext_sales_price)"

setidx() {
  sql "SET client_min_messages=warning;
       DROP INDEX IF EXISTS idx_ss_item_solddate; DROP INDEX IF EXISTS idx_ss_cover;" >/dev/null 2>&1
  [ -n "$1" ] && sql "$1" >/dev/null 2>&1
  sql "ANALYZE store_sales;" >/dev/null 2>&1
}
one() { sql "$1 EXPLAIN (ANALYZE) $QUERY" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+'; }
probe() {
  sql "SET enable_nestloop=on; EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) $QUERY" \
    | awk '/on store_sales/{f=1} f{print; if(/Buffers: shared/) exit}' \
    | grep -E "on store_sales|Index Cond|Filter:|Rows Removed|Heap Fetches|Buffers: shared" \
    | sed 's/^ */  /'
}
bufnum() {
  sql "SET enable_nestloop=on; EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) $QUERY" \
    | awk '/on store_sales/{f=1} f{if(/Buffers: shared/){print; exit}}' \
    | grep -oE 'hit=[0-9]+' | grep -oE '[0-9]+'
}

echo "§T-8 複合インデックス (TPC-DS) — ${ROUNDS}ラウンドの交互測定"
echo "対象: item(i_manager_id=8, $(sql "SELECT count(*) FROM item WHERE i_manager_id=8")行) → store_sales NL probe"
echo "フィルタ: ss_sold_date_sk ∈ [$BASE, $((BASE+365))) = 1999年の1年分"
echo

# ── 1) probe ノードがどう変わるか (この実習の核心) ────────────────────
echo "── store_sales probe ノードの変化 ──"
for pair in "既定(store_sales_pkey のみ)|" "複合インデックス|$IDX_COMBINED" "カバリングインデックス|$IDX_COVER"; do
  label="${pair%%|*}"; ddl="${pair#*|}"
  setidx "$ddl"
  one "SET enable_nestloop=on;" >/dev/null
  echo "[$label]"; probe; echo
done

# ── 2) 時間測定 (交互) ────────────────────────────────────────────────
echo "── 測定中 (${ROUNDS}ラウンド) ──"
setidx "";              B_A=$(bufnum)
setidx "$IDX_COMBINED"; B_B=$(bufnum)
setidx "$IDX_COVER";    B_C=$(bufnum)
A=""; B=""; C=""; H=""
for r in $(seq 1 "$ROUNDS"); do
  setidx "";              one "SET enable_nestloop=on;" >/dev/null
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
  | awk -v l="$2" -v b="$3" '{a[NR]=$1}
      END{printf "%-30s %10s   min=%8.2f   median=%8.2f\n", l, b, a[1], (NR%2)?a[(NR+1)/2]:(a[NR/2]+a[NR/2+1])/2}'; }

printf "%-30s %10s   %s\n" "条件" "probe buf" "実行時間(ms)"
printf "%s\n" "---------------------------------------------------------------------------"
stat "$A" "① NL, 複合インデックスなし"  "$B_A"
stat "$B" "② NL + 複合インデックス"      "$B_B"
stat "$C" "③ NL + カバリングインデックス"    "$B_C"
stat "$H" "④ NL 禁止 (Hash)"        "-"
echo

# ── 3) tpch 版と分かれるポイント: PK は消せない ───────────────────────
echo "════════════════════════════════════════════════════════════════"
echo "tpch 版と分かれるポイント — 先頭カラムが同じ狭いインデックスが PK である"
echo "════════════════════════════════════════════════════════════════"
echo
echo "  store_sales_pkey = (ss_item_sk, ss_ticket_number)"
echo "  複合インデックス  = (ss_item_sk, ss_sold_date_sk)"
echo "  → 先頭カラムが同じ。tpch 版ではこういうとき、オプティマイザが「より小さい」という理由で"
echo "     狭い方を選び続けたので、狭いインデックスを消すしかなかった。"
echo "     ここでは狭い方が**PK なので消せない。** それでも選んでくれるか?"
echo
setidx "$IDX_COMBINED"
CHOSE=$(sql "EXPLAIN (COSTS OFF) $QUERY" | grep -oE 'Index Scan using [a-z_]+ on store_sales' | head -1)
echo "  実際の選択: ${CHOSE:-?}"
sql "SELECT '  サイズ  pkey='||pg_size_pretty(pg_relation_size('store_sales_pkey'))||
            '   複合='||pg_size_pretty(pg_relation_size('idx_ss_item_solddate'))"
echo
echo "  → 選んでくれる。そして理由は tpch 版の規則と**まったく同じ**: 小さい方が勝つ。"
echo "     ここでは複合インデックスが PK より小さい —"
echo "     2番目のカラムが ss_ticket_number(bigint 8B) ではなく ss_sold_date_sk(integer 4B) だからである。"
echo "     つまり「狭いインデックスが勝つ」ではなく**「小さいインデックスが勝つ」**が規則であり、"
echo "     tpch で狭い方が勝ったのは、それがたまたま小さかったからである。"
echo "     運が良かっただけで、カラム幅が逆だったら PK を消せずに損をしていたはずである。"
echo

setidx ""   # 後片付け
echo "解釈:"
echo "  ①→② で ss_sold_date_sk が Filter → Index Cond に格上げされ、"
echo "  'Rows Removed by Filter' の行自体が消える。probe buffers がその分減る。"
echo
echo "  ②→③ は tpch 版と結論が分かれる。tpch ではカバリングの追加利得が小さく"
echo "  「②で止めよ」が答えだったが、ここでは③が②をもう一度大きく上回る。"
echo "  差の原因は Heap Fetches: 0 である — 集計対象の ss_ext_sales_price までインデックスに"
echo "  入り、ヒープにまったく触れない。ファクトテーブルの行が広いほど(store_sales は 23カラム)"
echo "  ヒープ 1ページから得られる有効行が少なく、カバリングの利得が大きくなる。"
echo "  → 「カバリングはたいてい過剰」という tpch 版の感覚をスタースキーマにそのまま持ち込んではならない。"
echo "     その代わり③は書き込みコストを払う: インデックスが一つ増え、INCLUDE カラムが更新されると"
echo "     そのインデックスも一緒に更新される。§T-9 が測るのはまさにその種の代償である。"
echo
echo "  ④(Hash) と比べて②が勝ったなら、複合インデックスが結合方式の判定を覆したということである。"
echo
echo "  注意: このスクリプトは実験が終わると作ったインデックスを自ら削除する。"
echo "        store_sales 200万行にインデックスを作っては消すことを ${ROUNDS}回繰り返すので、"
echo "        ラウンドを増やすとその分時間がかかる(インデックス作成の方が測定より高くつく)。"
