#!/usr/bin/env bash
# §T-9 実習 (TPC-DS 版) — インデックスで越えられない壁をモデル変更で越え、**その代償も一緒に測る。**
#
# Dan Tow 10章: 選択的なフィルタが結合ツリーの別々の枝に散らばっていると、その組み合わせに
# 到達する前に既に大きなテーブルをかき回すことになる。処方は二つ。
#   A. フィルタカラムをファクト側に引き上げて一つのテーブルに集める (非正規化)
#   B. 結果そのものを事前に計算しておく (事前集計 / Materialized View)
#
# tpch 版と決定的に異なる点 — **伝播のファンアウトが非対称である。**
#   tpch: customer 1行の変更 → その顧客の lineitem 群 (数十~数百行)
#   tpcds: item 1行の変更   → その商品の store_sales すべて
#          ディメンションが小さくファクトが大きいほど、ディメンション1行の波及が大きくなる。スタースキーマの構造的性質である。
#   だから「速くなった」だけを見て終わるのは、スタースキーマでは特に危険である。
#
# §T-8 でカバリングインデックスにより probe を 1,543 buffers まで減らした。それがインデックスの下限である
# (196回の B-tree 降下そのもの)。ここから先はアクセス経路ではなく、クエリとモデルを変えなければならない。
#
# 使い方:
#   ./t9-preaggregation.sh          # 既定 6ラウンド
#   ./t9-preaggregation.sh 10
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
  sql()  { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -X -q -tAc "$1"; }
  sqlv() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -X -q -c "$1"; }
else
  sql()  { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -X -q -tAc "$1"; }
  sqlv() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -X -q -c "$1"; }
fi

if ! sql "SELECT 1 FROM store_sales LIMIT 1" >/dev/null 2>&1; then
  echo "  store_sales がありません。§0-4 の tpcds 準備コマンドを先に実行してください。"
  exit 1
fi

ms()  { sql "EXPLAIN (ANALYZE) $1" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+'; }
# **hit=0 だと PostgreSQL はその項目自体を省略する。** そのため 'shared hit=' で拾うと
# top ノードの行を飛ばして、より深いノードの値を拾ってしまう — テーブルが shared_buffers より大きいと
# (SF=10 など)常にそうなり、buffers 列が時間とまったく合わない小さな値で表示される。
# 最初の 'Buffers: shared' 行を捕まえ、二つの項目をそれぞれ既定値 0 で読む。
buf() { sql "EXPLAIN (ANALYZE, BUFFERS) $1" | awk '/Buffers: shared/{h=0;r=0; if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4); if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); printf "hit=%d read=%d", h, r; exit}'; }

# 元のクエリ: 3つのディメンションにフィルタが散らばったスター結合
Q="select i_brand_id, i_brand, d_year, sum(ss_ext_sales_price) as ext_price
   from store_sales, item, date_dim
   where ss_item_sk = i_item_sk and ss_sold_date_sk = d_date_sk
     and i_manager_id = 8 and d_moy = 11 and d_year = 1999
   group by i_brand_id, i_brand, d_year"

echo "§T-9 事前集計 / フィルタの引き上げ (TPC-DS) — ${ROUNDS}ラウンド"
echo

# ── 1) 問題を定量化する ──────────────────────────────────────────────
echo "── 分散したフィルタ: フィルタが二つのディメンションに散らばり、ファクトには一つもない ──"
sqlv "SELECT 'item.i_manager_id=8'   AS 位置,
             round(count(*) FILTER (WHERE i_manager_id=8)::numeric/count(*),4) AS 選択度 FROM item
      UNION ALL
      SELECT 'date_dim.d_moy=11 AND d_year=1999',
             round(count(*) FILTER (WHERE d_moy=11 AND d_year=1999)::numeric/count(*),4) FROM date_dim;"
TOTAL=$(sql "SELECT count(*) FROM store_sales")
HIT=$(sql "SELECT count(*) FROM store_sales s JOIN item i ON s.ss_item_sk=i.i_item_sk
           JOIN date_dim d ON s.ss_sold_date_sk=d.d_date_sk
           WHERE i.i_manager_id=8 AND d.d_moy=11 AND d.d_year=1999")
echo "  store_sales ${TOTAL} 行のうち最終的に必要な行: ${HIT} 行 ($(sql "SELECT round(100.0*$HIT/$TOTAL,3)")%)"
echo "  しかしその ${HIT} 行は**ファクトだけを見ても特定できない。** 二つのディメンションをすべて経由して"
echo "  初めて分かり、そのときには既にファクトをかき回した後である — これが「分散したフィルタ」である。"
echo

# ── 2) 解法 A: フィルタをファクトに引き上げる ───────────────────────────────
echo "── 解法 A: 非正規化 (ディメンションのフィルタカラムをファクトに継承) ──"
sql "SET client_min_messages=warning; DROP TABLE IF EXISTS ss_denorm;" >/dev/null 2>&1
sql "CREATE TABLE ss_denorm AS
     SELECT s.ss_item_sk, s.ss_ticket_number, s.ss_ext_sales_price,
            i.i_manager_id, i.i_brand_id, i.i_brand, d.d_year, d.d_moy
     FROM store_sales s JOIN item i ON s.ss_item_sk=i.i_item_sk
                        JOIN date_dim d ON s.ss_sold_date_sk=d.d_date_sk;" >/dev/null 2>&1
sql "CREATE INDEX idx_ssd_filters ON ss_denorm (i_manager_id, d_year, d_moy);
     ANALYZE ss_denorm;" >/dev/null 2>&1

QD="select i_brand_id, i_brand, d_year, sum(ss_ext_sales_price) as ext_price
    from ss_denorm where i_manager_id=8 and d_moy=11 and d_year=1999
    group by i_brand_id, i_brand, d_year"
ms "$QD" >/dev/null
sql "EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) $QD" \
  | grep -E "Bitmap Index Scan|Index Cond|Index Scan|Buffers: shared" | head -3 | sed 's/^ */  /'
echo "  ↑ 三つのフィルタが一つの Index Cond にまとまった。結合は 0個。"
echo

# ── 3) 解法 B: 結果を事前集計する ───────────────────────────────────
echo "── 解法 B: 事前集計 (Materialized View) ──"
sql "SET client_min_messages=warning; DROP MATERIALIZED VIEW IF EXISTS mv_brand_month;" >/dev/null 2>&1
sql "CREATE MATERIALIZED VIEW mv_brand_month AS
     select i.i_manager_id, i.i_brand_id, i.i_brand, d.d_year, d.d_moy,
            sum(s.ss_ext_sales_price) as ext_price
     from store_sales s join item i on s.ss_item_sk=i.i_item_sk
                        join date_dim d on s.ss_sold_date_sk=d.d_date_sk
     group by i.i_manager_id, i.i_brand_id, i.i_brand, d.d_year, d.d_moy;" >/dev/null 2>&1
sql "CREATE INDEX ON mv_brand_month (i_manager_id, d_year, d_moy); ANALYZE mv_brand_month;" >/dev/null 2>&1
QM="select i_brand_id, i_brand, d_year, ext_price
    from mv_brand_month where i_manager_id=8 and d_moy=11 and d_year=1999"
MVROWS=$(sql "SELECT count(*) FROM mv_brand_month")
echo "  汎用 MV 行数: ${MVROWS}  (ファクト ${TOTAL} 行 → $(sql "SELECT round(${TOTAL}::numeric/${MVROWS},1)")分の1にしか畳まれない)"
echo "  この MV には**パラメータが埋め込まれていない。** フィルタカラムを group by に残しておいたので、"
echo "  manager/year/moy を変えてもそのまま使える — tpch 版 MV(mv_q03)とは逆の設計である。"
echo "  しかしその汎用性の代償がすぐ上の数字である。どれほどかを、パラメータを埋め込んだ MV と並べて測る。"
echo
sql "SET client_min_messages=warning; DROP MATERIALIZED VIEW IF EXISTS mv_baked;
     CREATE MATERIALIZED VIEW mv_baked AS
     select i.i_brand_id, i.i_brand, d.d_year, sum(s.ss_ext_sales_price) as ext_price
     from store_sales s join item i on s.ss_item_sk=i.i_item_sk
                        join date_dim d on s.ss_sold_date_sk=d.d_date_sk
     where i.i_manager_id=8 and d.d_moy=11 and d.d_year=1999
     group by i.i_brand_id, i.i_brand, d.d_year;" >/dev/null 2>&1
RB=$( { time -p sql "REFRESH MATERIALIZED VIEW mv_brand_month;" >/dev/null; } 2>&1 | awk '/real/{printf "%.0f", $2*1000}')
RK=$( { time -p sql "REFRESH MATERIALIZED VIEW mv_baked;"       >/dev/null; } 2>&1 | awk '/real/{printf "%.0f", $2*1000}')
printf "  %-34s %10s %10s %10s\n" "" "行数" "サイズ" "REFRESH"
printf "  %-34s %10s %10s %8s ms\n" "汎用 (パラメータなし)" "$MVROWS" \
       "$(sql "SELECT pg_size_pretty(pg_total_relation_size('mv_brand_month'))")" "$RB"
printf "  %-34s %10s %10s %8s ms\n" "パラメータ埋め込み (この問い専用)" \
       "$(sql "SELECT count(*) FROM mv_baked")" \
       "$(sql "SELECT pg_size_pretty(pg_total_relation_size('mv_baked'))")" "$RK"
echo "  → 事前集計の本当のつまみは「集計したか」ではなく、**どの粒度で畳んだか**である。"
echo "     i_brand_id が $(sql "SELECT count(DISTINCT i_brand_id) FROM item")種 × 年月 $(sql "SELECT count(*) FROM (SELECT DISTINCT d_year,d_moy FROM date_dim) x")個で、組み合わせがファクトの行数に迫るため、"
echo "     汎用 MV はほとんど畳まれない。汎用性はタダではない。"
echo

# ── 4) まず整合性を検証する ───────────────────────────────────────────
echo "── 整合性検証: 三つの方式の結果は同じか ──"
hash_of() { sql "SELECT md5(string_agg(i_brand_id||':'||i_brand||':'||d_year||':'||round(ext_price,2), '|' ORDER BY i_brand_id, i_brand)) FROM ( $1 ) x"; }
H1=$(hash_of "$Q"); H2=$(hash_of "$QD"); H3=$(hash_of "$QM")
printf "  元クエリ %s\n  非正規化 %s\n  事前集計 %s\n" "$H1" "$H2" "$H3"
if [ "$H1" = "$H2" ] && [ "$H2" = "$H3" ]; then
  echo "  ✓ 一致 — 以下の測定には意味がある"
else
  echo "  ✗ 不一致 — 以下の測定は無意味。まず定義を直さなければならない。"
fi
echo

# ── 5) 時間測定 (交互) ───────────────────────────────────────────────
BQ=$(buf "$Q"); BD=$(buf "$QD"); BM=$(buf "$QM")
A=""; B=""; C=""
for r in $(seq 1 "$ROUNDS"); do
  A="$A $(ms "$Q")"; B="$B $(ms "$QD")"; C="$C $(ms "$QM")"; printf "."
done
echo; echo
stat(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g \
  |awk -v l="$2" -v b="$3" '{a[NR]=$1}
     END{printf "%-26s %-22s min=%8.2f  median=%8.2f\n", l, b, a[1], (NR%2)?a[(NR+1)/2]:(a[NR/2]+a[NR/2+1])/2}'; }
printf "%-26s %-22s %s\n" "方式" "buffers" "実行時間(ms)"
printf "%s\n" "--------------------------------------------------------------------------------"
stat "$A" "① スター結合 (元クエリ)"   "$BQ"
stat "$B" "② 非正規化 (結合 0)"  "$BD"
stat "$C" "③ 事前集計 MV"       "$BM"
echo

# ── 6) 代償を測る — スタースキーマで特に重要な部分 ─────────────────
echo "── 代償 ①: ストレージ容量 ──"
sqlv "SELECT pg_size_pretty(pg_total_relation_size('store_sales'))    AS 元_ファクト,
             pg_size_pretty(pg_total_relation_size('ss_denorm'))      AS 非正規化,
             pg_size_pretty(pg_total_relation_size('mv_brand_month')) AS MV;"

echo "── 代償 ②: 伝播のファンアウト (スタースキーマ固有のリスク) ──"
TARGET=$(sql "SELECT i_item_sk FROM item WHERE i_manager_id=8 ORDER BY i_item_sk LIMIT 1")
FAN=$(sql "SELECT count(*) FROM store_sales WHERE ss_item_sk=$TARGET")
echo "  商品 1件(i_item_sk=$TARGET)の担当者が変わったとしよう。"
echo "    正規化モデル   : item 1行だけ UPDATE"
echo "    非正規化モデル : ss_denorm ${FAN} 行を追従して直さなければならない (ファンアウト ${FAN}倍)"
T1=$( { time -p sql "BEGIN; UPDATE item SET i_manager_id=99 WHERE i_item_sk=$TARGET; ROLLBACK;" >/dev/null; } 2>&1 | awk '/real/{printf "%.0f", $2*1000}')
T2=$( { time -p sql "BEGIN; UPDATE ss_denorm SET i_manager_id=99 WHERE ss_item_sk=$TARGET; ROLLBACK;" >/dev/null; } 2>&1 | awk '/real/{printf "%.0f", $2*1000}')
printf "    正規化(1行)      %5s ms\n" "$T1"
printf "    非正規化(伝播)   %5s ms\n" "$T2"
echo
echo "  担当者一人をまるごと再割り当てすると:"
ALLITEM=$(sql "SELECT count(*) FROM item WHERE i_manager_id=8")
ALLFAN=$(sql "SELECT count(*) FROM ss_denorm WHERE i_manager_id=8")
echo "    item ${ALLITEM} 行の変更 → ss_denorm ${ALLFAN} 行の更新 (ファンアウト $(sql "SELECT round(${ALLFAN}::numeric/${ALLITEM},0)")倍)"
echo

echo "── 代償 ③: MV の更新 — 一点の変更で全量再計算になる ──"
T3=$( { time -p sql "REFRESH MATERIALIZED VIEW mv_brand_month;" >/dev/null; } 2>&1 | awk '/real/{printf "%.0f", $2*1000}')
printf "    非正規化の伝播 (1商品)   %6s ms   ← 変わった %s 行だけに触れる\n" "$T2" "$FAN"
printf "    MV REFRESH (汎用)       %6s ms   ← ファクト %s 行をまるごと読み直す\n" "$T3" "$TOTAL"
awk -v a="$T2" -v b="$T3" 'BEGIN{printf "    → 一点の変更を反映するコストは MV 側が %.0f倍高い。\n", b/a}'
echo "    PostgreSQL の REFRESH は増分ではない(CONCURRENTLY も全量再計算の後に差し替える)。"
echo "    この間 MV は以前の値をそのまま見せる。つまり**遅延ウィンドウ**が生じる。"
echo "    その遅延ウィンドウを管理する方法が §T-9 後半(トリガー同期 / 変更キュー)のテーマである。"
echo

echo "解釈:"
echo "  §T-8 がインデックスで 1,543 buffers で止まった壁を、モデルを変えると一気に越える。"
echo "  ただし順序を守らなければならない — インデックスで解決できるものを非正規化で解くと、"
echo "  書き込みコスト数百倍を払って数ミリ秒を買う悪い取引になる。"
echo "  スタースキーマでこの取引が tpch より悪い理由はファンアウトである — ディメンションが小さいので"
echo "  ディメンション1行の変更がファクトの多数の行に波及する。上で測った値がその大きさである。"
echo "  Tow が非正規化を本の最後に「他に方法がないときだけ」と釘を刺した理由である。"
echo
echo "  ②と③のどちらが良いか — **読み取りだけ見れば③、書き込みまで見れば②である。**"
echo "  ③は読み取りが最も速いが、一点の変更で全量再計算になるので維持費が数十倍高い。"
echo "  ②は変わった行だけ直せばよい。始めるときに「③は畳まれているから維持も安いだろう」と書いておいたが、"
echo "  実測で覆された — 畳み込みは**格納量**の性質であって、**更新コスト**の性質ではない。"
echo "  ③を使うなら REFRESH の周期を決めなければならず、その周期がそのまま答えが間違っている時間である。"
echo "  そして③は元データそのままの詳細検索には使えない。何を諦めるのかを分かった上で選ぶべきである。"
echo
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — 残しておく。⚠️ マテビューが残ると schema の再ロードが妨げられる:"
  echo "     psql -d tpcds -c 'DROP MATERIALIZED VIEW IF EXISTS mv_brand_month, mv_baked; DROP TABLE IF EXISTS ss_denorm;'"
else
  sql "DROP MATERIALIZED VIEW IF EXISTS mv_brand_month, mv_baked; DROP TABLE IF EXISTS ss_denorm;" >/dev/null 2>&1
  LMV=$(sql "SELECT count(*) FROM pg_matviews WHERE matviewname IN ('mv_brand_month','mv_baked')")
  echo "  マテビュー 2種・ss_denorm を削除した。  残りのマテビュー ${LMV}   (0 であるべき)"
fi
