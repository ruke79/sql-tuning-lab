#!/usr/bin/env bash
# §T-6 拡張: **オプティマイザが並列を選ぶ / 選べない地点**
#
# Dan Tow 6章は「どのテーブルから入るか(駆動テーブル)が計画を決める」と言う。
# 2003年のその規則は並列実行にもそのまま当てはまる — ただし軸がもう1つ加わる。
# この実習は3つを測る。3つとも「行を余計に読んだから」遅いのではなく
# **プロセスをどう分けるかの判定で**遅くなったケースである。
#
#   ① q13 — 並列経路は存在する。却下したのはコストである。
#            犯人は parallel_tuple_cost ただ1つ(他のノブでは覆らない)。
#   ② q05 — lineitem に触れるのにワーカーが 1 つ。
#            ワーカー数を決めたのは最大のテーブルではなく**駆動スキャン**である。
#   ③ q18 — 下位集計がプロセスごとに**丸ごと再実行**される(loops=N)。
#            並列が付いたのに仕事が N 倍になる。
#   ④ だから work_mem が答えでない理由 — グループあたりのバイト数を測って換算する。
#   ⑤ 処方: 下位集計を一度だけ計算するとどうなるか。
#
# なぜ1つのスクリプトなのか: 3つとも「並列度は計画が決める」の異なる顔だからだ。
# ① は Gather を通過する**行数**が、② は**駆動テーブルの大きさ**が、③ はノードが
# 並列区間内の**非並列側**に置かれたかどうかが決める。行数・インデックスでは3つとも見えない。
#
# 使い方:
#   ./t6-parallel-decision.sh              # すべて (SF=0.5 で約 20 秒、SF=10 なら数分)
#   ONLY=13 ./t6-parallel-decision.sh      # ①③のみ
#   ROUNDS=5 ./t6-parallel-decision.sh     # 測定の繰り返し回数(デフォルト 3、最小値を使う)
#   WORK_MEM=512MB ./t6-parallel-decision.sh
#
# 規模が大きいほど ①③ の差は開く。SF=0.5 は**方向だけ**が見える規模なので、
# 各節がその判定に使った指標(Gather 通過行数 / 駆動テーブルの大きさ / loops)を
# 併せて出力する — 数値が小さくてもその指標で自分の環境を判定できるようにするためだ。
#
# 前提条件: tpch ロード + ANALYZE。インデックスの有無はこの実習の結論を変えない
# (3つともフルスキャン経路の並列度の問題である)。
set -uo pipefail

ROUNDS="${ROUNDS:-3}"
ONLY="${ONLY:-12345}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"
WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"

want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }

HERE="$(cd "$(dirname "$0")" && pwd)"
QDIR=""
for CAND in "$HERE/../../tpch/src/main/resources/queries" "./tpch/src/main/resources/queries"; do
  [ -d "$CAND" ] && QDIR="$CAND" && break
done
if [ -z "$QDIR" ]; then echo "queries ディレクトリが見つからない。"; exit 1; fi
qfile() { grep -v '^\s*--' "$QDIR/$1.sql" | sed 's/;\s*$//' | tr '\n' ' '; }
Q13=$(qfile q13); Q05=$(qfile q05); Q18=$(qfile q18)

if command -v psql >/dev/null 2>&1 &&
   PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -tAc "SELECT 1" >/dev/null 2>&1; then
  run_sql() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q -tAc "$1" 2>&1; }
  psql_in()  { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q -tA 2>&1; }
elif command -v docker >/dev/null 2>&1 &&
     docker exec -e PGPASSWORD=tuner "$CONTAINER" psql -U tuner -d tpch -X -tAc "SELECT 1" >/dev/null 2>&1; then
  run_sql() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -X -q -tAc "$1" 2>&1; }
  psql_in()  { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -X -q -tA 2>&1; }
else
  echo "PostgreSQL(tpch) に接続できなかった。サーバーが起動しているか確認すること:"
  echo "  docker compose -f docker/docker-compose.yml up -d postgres"
  echo "  (ホストにインストールした場合) ./scripts/restore-lab.sh"
  exit 1
fi

# 事前チェック — 空の DB で「差なし」を結果として記録しないためだ(訂正 8 番)。
NLI=$(run_sql "SELECT count(*) FROM lineitem" | tr -d ' ')
case "$NLI" in ''|*[!0-9]*) echo "lineitem を読めなかった: $NLI"; exit 1;; esac
if [ "$NLI" -lt 100000 ]; then
  echo "  [中断] lineitem が ${NLI} 行しかない。先にロードすること:"
  echo "         ./gradlew :tpch:bootRun --args=\"load --db=postgres\""
  exit 1
fi

# 測定: サーバーが報告した Execution Time の N 回の最小値。
# psql 呼び出しごとに新しい接続なので SET が次の測定に漏れない — RESET ALL が不要な構造である。
one() { run_sql "$1 EXPLAIN (ANALYZE, TIMING OFF) $2" | grep -oE "Execution Time: [0-9.]+" | grep -oE "[0-9.]+"; }
best() {
  local b="" t
  for _ in $(seq 1 "$ROUNDS"); do
    t=$(one "$1" "$2")
    case "$t" in ''|*[!0-9.]*) continue;; esac
    [ -z "$b" ] && b="$t"
    awk -v a="$t" -v c="$b" 'BEGIN{exit !(a<c)}' && b="$t"
  done
  echo "${b:-?}"
}
# printf の %-Ns は文字数で数えるが、端末は全角文字(日本語など)を 2 桁で描く — 表がずれる。
# 全角文字が混じるラベルは表示幅を自前で計算して埋める。
# ロケールが UTF-8 でなければ ${#s} も printf の %-Ns も**バイト**を数える(このラボのコンテナがそうだ)。
# そこでロケールに頼らず、バイトだけで表示幅を求める:
#   全角 1 文字 = 3 バイト(先頭 1 + 継続 2) = 画面 2 桁  →  幅 = バイト数 − 継続バイト数/2
dispw() { local b k; b=$(printf %s "$1" | wc -c); k=$(printf %s "$1" | LC_ALL=C tr -dc '\200-\277' | wc -c)
          echo $(( b - k / 2 )); }
padr()  { local n; n=$(dispw "$1"); printf "%s" "$1"; while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; }
padl()  { local n; n=$(dispw "$1"); while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; printf "%s" "$1"; }

plan()    { run_sql "$1 EXPLAIN $2"; }
workers() { plan "$1" "$2" | grep -oE "Workers Planned: [0-9]+" | grep -oE "[0-9]+" | head -1; }
topcost() { plan "$1" "$2" | grep -oE "cost=[0-9.]+\.\.[0-9.]+" | head -1 | sed 's/.*\.\.//'; }

SB=$(run_sql "SHOW shared_buffers"); HM=$(run_sql "SHOW hash_mem_multiplier")
echo "§T-6 拡張 — オプティマイザが並列を選ぶ / 選べない地点"
echo "  lineitem ${NLI} 行 / work_mem=$WORK_MEM / shared_buffers=$SB / ${ROUNDS} 回の最小値"
echo

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① q13 — 並列経路は存在する。却下したのはコストである ──"
echo
printf "  %s%s %12s\n" "$(padr 設定 38)" "$(padl ワーカー 8)" "総コスト"
printf "  %s\n" "------------------------------------------------------------"
for pair in "デフォルト|" \
            "parallel_setup_cost=0|SET parallel_setup_cost=0;" \
            "min_parallel_table_scan_size=0|SET min_parallel_table_scan_size=0;" \
            "parallel_tuple_cost=0|SET parallel_tuple_cost=0;"; do
  L="${pair%%|*}"; S="${pair#*|}"
  W=$(workers "$S" "$Q13")
  printf "  %s%s %12s\n" "$(padr "$L" 38)" "$(padl "${W:-直列}" 8)" "$(topcost "$S" "$Q13")"
done
echo
echo "  ノブを**1つずつ**入れた。まとめて入れるとどれが犯人か分からない(§T-2 発展 1)。"
echo "  setup_cost でもテーブルサイズの下限でもない — parallel_tuple_cost 単独で覆る。"
echo
# なぜ tuple_cost か: 部分集計で減らせないグループ数がそのまま Gather を通過する。
NCUST=$(run_sql "SELECT count(*) FROM customer" | tr -d ' ')
GW=$(workers "SET parallel_tuple_cost=0;" "$Q13")
SERIAL_COST=$(topcost "" "$Q13")
echo "  なぜ tuple_cost か —"
echo "    c_custkey のグループが ${NCUST} 個ある。顧客がワーカーのチャンクに散らばっていて部分集計で減らせないので、"
echo "    ワーカーごとに**全グループ**を作って Gather に上げる: ${NCUST} × ${GW:-4} ≈ $(awk -v a="$NCUST" -v b="${GW:-4}" 'BEGIN{printf "%d", a*b}') 行。"
echo "    デフォルトの parallel_tuple_cost=0.1 だとそれだけで $(awk -v a="$NCUST" -v b="${GW:-4}" 'BEGIN{printf "%.0f", a*b*0.1}') — 直列計画全体(${SERIAL_COST})に匹敵する。"
echo "    **グループ数は規模に比例するので、データを増やしても自然に並列にはならない。**"
echo
S1=$(best "" "$Q13"); P1=$(best "SET parallel_tuple_cost=0;" "$Q13")
printf "  %s%10s ms\n" "$(padr "デフォルト (直列)" 38)" "$S1"
printf "  %s%10s ms\n" "$(padr "parallel_tuple_cost=0 (並列)" 38)" "$P1"
awk -v s="$S1" -v p="$P1" 'BEGIN{ if (s+0>0 && p+0>0) printf "  → 並列が %.2f 倍速い。プランナーの判定が誤っていた。\n", s/p }'
echo
echo "  本番で parallel_tuple_cost をグローバルに下げるのは危険である(すべてのクエリの判定が動く)。"
echo "  この形(高カーディナリティの GROUP BY)に出会ったときに**セッション単位で**下げるのが安全な使い方である。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② q05 — lineitem に触れるのに、ワーカー数を決めたのは駆動スキャンである ──"
echo
BASEW=$(workers "" "$Q05")
echo "  デフォルトのワーカー数: ${BASEW:-直列}"
echo
# 推測しない。計画に出てくる並列スキャン対象ごとに parallel_workers を固定してみて、
# **どのテーブルが全体の並列度を動かすか**を実際に確認する。
CANDS=$(plan "" "$Q05" | grep -oE "Parallel Seq Scan on [a-z_]+" | awk '{print $NF}' | sort -u)
printf "  %s%s %s %s\n" "$(padr テーブル 14)" "$(padl サイズ 10)" "$(padl 自ワーカー 10)" "$(padl "これを4に固定" 16)"
printf "  %s\n" "----------------------------------------------------------"
DRIVER=""
for t in $CANDS; do
  SZ=$(run_sql "SELECT pg_size_pretty(pg_relation_size('$t'))")
  # PostgreSQL の規則: 8MB→1, 24MB→2, 72MB→3 … (min_parallel_table_scan_size × 3^n)
  # min_parallel_table_scan_size は '8MB' のような文字列で返る — pg_size_bytes で変換する必要がある。
  OWN=$(run_sql "SELECT count(*) FROM generate_series(0,9) g
                  WHERE pg_relation_size('$t')
                        >= pg_size_bytes(current_setting('min_parallel_table_scan_size')) * power(3,g)")
  run_sql "ALTER TABLE $t SET (parallel_workers=4)" >/dev/null
  NW=$(workers "" "$Q05")
  run_sql "ALTER TABLE $t RESET (parallel_workers)" >/dev/null
  MARK=""
  if [ -n "$NW" ] && [ -n "$BASEW" ] && [ "$NW" -gt "$BASEW" ]; then MARK="  ← 駆動"; DRIVER="$t"; fi
  printf "  %s%s %s %s%s\n" "$(padr "$t" 14)" "$(padl "$SZ" 10)" "$(padl "${OWN:-?}" 10)" "$(padl "${NW:-直列}" 16)" "$MARK"
done
echo
if [ -n "$DRIVER" ]; then
  B2=$(best "" "$Q05")
  run_sql "ALTER TABLE $DRIVER SET (parallel_workers=4)" >/dev/null
  A2=$(best "" "$Q05")
  run_sql "ALTER TABLE $DRIVER RESET (parallel_workers)" >/dev/null
  printf "  %sワーカー %-3s %10s ms\n" "$(padr "デフォルト" 38)" "${BASEW:-0}" "$B2"
  printf "  %sワーカー %-3s %10s ms\n" "$(padr "$DRIVER に parallel_workers=4" 38)" "4" "$A2"
  awk -v s="$B2" -v p="$A2" 'BEGIN{ if (s+0>0 && p+0>0) printf "  → %.2f 倍\n", s/p }'
  echo
  echo "  ハッシュ結合の並列度は**駆動(外側)経路から継承**される。そのため結合ツリーに lineitem が"
  echo "  含まれていても、最も外側のスキャンが小さいテーブルならそのサイズが全体の並列度の上限になる。"
  echo "  ${DRIVER} 1 つに固定した値が計画全体を動かしたのがその証拠である。"
  echo "  → Tow 6章の「どのテーブルから入るか」が、並列の時代には「何人で入るか」まで決める。"
else
  echo "  この環境ではどのテーブルを変えても並列度が動かなかった。"
  echo "  (すでに最大値か、max_parallel_workers_per_gather に引っかかっている。以下を確認:"
  echo "   max_parallel_workers_per_gather=$(run_sql 'SHOW max_parallel_workers_per_gather'))"
fi
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ q18 — 下位集計がプロセスごとに丸ごと再実行される ──"
echo
P18=$(run_sql "EXPLAIN (ANALYZE, BUFFERS, TIMING OFF) $Q18")
SUBLINE=$(echo "$P18" | grep -E "Seq Scan on lineitem lineitem_1" | head -1)
[ -z "$SUBLINE" ] && SUBLINE=$(echo "$P18" | grep -E "  Seq Scan on lineitem" | grep -v Parallel | head -1)
LOOPS=$(echo "$SUBLINE" | grep -oE "loops=[0-9]+" | grep -oE "[0-9]+")
SROWS=$(echo "$SUBLINE" | grep -oE "rows=[0-9]+" | tail -1 | grep -oE "[0-9]+")
echo "  下位集計(`o_orderkey IN (... GROUP BY l_orderkey HAVING ...)`)のスキャンノード:"
echo "    ${SUBLINE:-(見つからなかった — 計画の形が異なる)}" | sed 's/^ *//;s/^/    /'
echo
if [ -n "$LOOPS" ] && [ "$LOOPS" -gt 1 ]; then
  echo "  **Parallel Seq Scan ではなく loops=${LOOPS} である。**"
  echo "  リーダーとワーカーがそれぞれ ${SROWS} 行を丸ごと走査し、各自でハッシュ集計を作る —"
  echo "  計 $(awk -v a="${SROWS:-0}" -v b="$LOOPS" 'BEGIN{printf "%d", a*b}') 行。並列が付いたのに仕事が ${LOOPS} 倍になった。"
else
  echo "  (この環境では loops=1 である — 計画が異なり重複がない。下の ④ はそれでも有効である。)"
fi
echo
echo "$P18" | grep -E "Batches: [0-9]+|Disk Usage|temp read=" | sed 's/^ *//;s/^/    /' | sort -u | head -5
echo
echo "  なぜ並列にならないか — GROUP BY l_orderkey は**削減率がほとんどない**:"
NGRP=$(run_sql "SELECT count(DISTINCT l_orderkey) FROM lineitem" | tr -d ' ')
awk -v r="$NLI" -v g="$NGRP" 'BEGIN{printf "    %d 行 → %d グループ (%.1f:1)\n", r, g, r/g}'
echo "    部分集計しても減るものがないので Gather に上げる利得がなく(① と同じ算数)、"
echo "    そのためこのノードは並列区間内の**非並列ハッシュ側**に置かれ、プロセスごとに再実行される。"
echo "    → インデックスでも work_mem でも見えないコストである。loops でしか見えない。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 4; then
echo "── ④ だから今回は work_mem が答えではない — グループあたりのバイト数を測る ──"
echo
SUBQ="SELECT l_orderkey FROM lineitem GROUP BY l_orderkey HAVING sum(l_quantity) > 300"
MEMKB=$(run_sql "SET max_parallel_workers_per_gather=0;
                 EXPLAIN (ANALYZE, TIMING OFF) $SUBQ" \
        | grep -oE "Memory Usage: [0-9]+kB" | grep -oE "[0-9]+" | head -1)
NGRP=${NGRP:-$(run_sql "SELECT count(DISTINCT l_orderkey) FROM lineitem" | tr -d ' ')}
BPG=$(awk -v m="${MEMKB:-0}" -v g="$NGRP" 'BEGIN{ if(g>0) printf "%.0f", m*1024/g }')
RATIO=$(awk -v r="$NLI" -v g="$NGRP" 'BEGIN{printf "%.2f", r/g}')
echo "  実測: ${NGRP} グループで ${MEMKB}kB → **グループあたり ${BPG} バイト**"
echo "        (numeric の合計 + ハッシュエントリのオーバーヘッド。キーの 8 バイトだけ考えると大きく外れる。)"
echo
echo "  ハッシュ集計が使えるメモリは work_mem × hash_mem_multiplier(=$HM) である。"
echo "  今の設定ならプロセスあたり $(run_sql "SELECT pg_size_pretty((pg_size_bytes('$WORK_MEM')*$HM)::bigint)") まで。"
echo
printf "  %14s %14s %14s %16s\n" "lineitem 行数" "グループ数" "プロセスあたり" "×プロセス数"
printf "  %s\n" "--------------------------------------------------------------------"
for mult in 1 2 10 20; do
  awk -v n="$NLI" -v m="$mult" -v ratio="$RATIO" -v bpg="$BPG" -v lp="${LOOPS:-5}" 'BEGIN{
    rows=n*m; grp=rows/ratio; per=grp*bpg;
    printf "  %14d %14d %11.2f GB %13.2f GB\n", rows, grp, per/1073741824, per*lp/1073741824
  }'
done
echo
echo "  ③ で見たとおりこの集計は**プロセスごとに**作られるので、右端の列が実際の必要量である。"
echo "  work_mem を上げて合わせるのはある地点から不可能になる — t7-complex-sql.sh で"
echo "  4GB が数時間を数分に変えたのとは**性質の違う病**である。"
echo "  あちらは 1 つのノードが 1 回あふれただけで、こちらは同じ仕事を N 回やっている。"
echo "  → 直すべきはメモリではなく**重複**である(⑤)。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 5; then
echo "── ⑤ 処方: 下位集計を一度だけ計算する ──"
echo
Q18R="select c_name, c_custkey, o_orderkey, o_orderdate, o_totalprice, sum(l_quantity) as total_qty
      from customer, orders, lineitem
      where o_orderkey in (select l_orderkey from big_orders)
        and c_custkey = o_custkey and o_orderkey = l_orderkey
      group by c_name, c_custkey, o_orderkey, o_orderdate, o_totalprice
      order by o_totalprice desc, o_orderdate limit 100"
B18=$(best "" "$Q18")
# 一時テーブルはセッションに紐づくので**1 つの接続内で**作って測る必要がある。
# 準備段階も実際に動く設定のまま測る(④ の直列強制をここに持ち込んではならない)。
# ANALYZE も必ず行う — 統計のない一時テーブルはプランナーがデフォルト値で当て推量する(§T-1)。
OUT=$(psql_in <<EOF
\\echo ---PREP---
EXPLAIN (ANALYZE, TIMING OFF) CREATE TEMP TABLE big_orders AS
  SELECT l_orderkey FROM lineitem GROUP BY l_orderkey HAVING sum(l_quantity) > 300;
DROP TABLE big_orders;
\\echo ---PREP2---
SET parallel_tuple_cost=0;
EXPLAIN (ANALYZE, TIMING OFF) CREATE TEMP TABLE big_orders AS
  SELECT l_orderkey FROM lineitem GROUP BY l_orderkey HAVING sum(l_quantity) > 300;
RESET parallel_tuple_cost;
ANALYZE big_orders;
\\echo ---NBIG---
SELECT count(*) FROM big_orders;
\\echo ---PLAN---
EXPLAIN (COSTS OFF) $Q18R;
\\echo ---MAIN---
$(for _ in $(seq 1 "$ROUNDS"); do echo "EXPLAIN (ANALYZE, TIMING OFF) $Q18R;"; done)
EOF
)
sec() { echo "$OUT" | sed -n "/---$1---/,/---$2---/p"; }
PREP=$(sec PREP PREP2 | grep -oE "Execution Time: [0-9.]+" | grep -oE "[0-9.]+" | head -1)
PREP2=$(sec PREP2 NBIG | grep -oE "Execution Time: [0-9.]+" | grep -oE "[0-9.]+" | head -1)
NBIG=$(sec NBIG PLAN | grep -oE "^[0-9]+$" | head -1)
A18=$(echo "$OUT" | sed -n '/---MAIN---/,$p' | grep -oE "Execution Time: [0-9.]+" | grep -oE "[0-9.]+" \
      | sort -g | head -1)
printf "  %s%10s ms\n" "$(padr "元の q18 (下位集計を ${LOOPS:-N} 重に実行)" 46)" "$B18"
printf "  %s%10s ms\n" "$(padr "  下位集計を一度だけ (一時テーブル ${NBIG:-?} 行)" 46)" "${PREP:-?}"
printf "  %s%10s ms\n" "$(padr "  同じもの + parallel_tuple_cost=0 (①)" 46)" "${PREP2:-?}"
printf "  %s%10s ms\n" "$(padr "  + それを結合する本体クエリ" 46)" "${A18:-?}"
sumline() { printf "  %s%10.1f ms  (%s 倍)\n" "$(padr "$1" 46)" "$2" \
              "$(awk -v b="$B18" -v t="$2" 'BEGIN{printf "%.2f", b/t}')"; }
T1=$(awk -v p="${PREP:-0}" -v a="${A18:-0}" 'BEGIN{printf "%.1f", p+a}')
T2=$(awk -v q="${PREP2:-0}" -v a="${A18:-0}" 'BEGIN{printf "%.1f", q+a}')
sumline "合計" "$T1"
sumline "合計 (① のノブまで使うと)" "$T2"
echo
echo "  ① と ③ が出会う地点である — 切り出した下位集計も高カーディナリティの GROUP BY なので"
echo "  そのままだと**直列で**回る。つまり ③ の処方が残したコストは ① のあの問題である。"
echo
# 本体クエリが目に見えて安くなったなら、それは単に重複が消えたからではない —
# 計画自体が変わった可能性があるので必ず併せて示す(数値だけ書くと誤解する)。
echo "  変わった本体クエリの計画:"
sec PLAN MAIN | grep -E "Scan|Join|Nested|Gather|Aggregate" | sed 's/^ *//;s/^/    /' | head -10
echo
echo "  解釈 — 利得は 2 つの経路から来る。"
echo "   (a) 重複が消える — ③ の loops 倍率の分だけ。あふれる規模ではこれが支配的である。"
echo "   (b) **計画が変わる** — 下位集計の結果がテーブルになると、オプティマイザがその行数を知る。"
echo "        ${NBIG:-?} 行しかないと分かれば、lineitem を走査する代わりにインデックスで突いて入れる。"
echo "        上の計画に Index Scan / Nested Loop が見えれば (b) が起きたということだ。"
echo "        推定値で当て推量していたサブクエリが実測値になったということ — §T-1 の「統計がインデックスより」と同じ話である。"
echo
echo "   注意: 下位集計がメモリに収まる規模なら (a) は小さい — ここでもそうだ。"
echo "   **重複はあふれるまで並列に隠れる。** N 個が同時にやるので壁時計では 1 倍のように見える。"
echo "   あふれた瞬間、N 個がディスク帯域を分け合って一気に表に出る(だから階段状に跳ねる)。"
echo "   ③ の Batches/Disk Usage と ④ の表で**自分の規模がどの区間か**をまず判定すること。"
echo "   また一時テーブルはセッションに紐づく — 繰り返し参照するなら実際の派生テーブル(§T-9)の問題になる。"
echo
fi

echo "まとめ: 3 ケースとも「行を余計に読んだから」遅いのではなかった。"
echo "  ① Gather を通過する行数が並列を高くつかせ(高カーディナリティの GROUP BY)、"
echo "  ② 駆動スキャンの大きさが結合ツリー全体の並列度を決め、"
echo "  ③ 非並列ノードが並列区間に置かれ、仕事がプロセス数の分だけ増えた。"
echo "  EXPLAIN で見る箇所: Workers Planned / Parallel 接頭辞 / loops= / Batches。"
echo
# ② が ALTER TABLE でテーブルオプションに触れた。戻したかを確認する —
# 残ると他の実習の並列度が黙って変わり、原因不明の数値差になる(訂正 8 番の教訓)。
LEFT=$(run_sql "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
                 WHERE n.nspname='public' AND array_to_string(c.reloptions,',') LIKE '%parallel_workers%'")
echo "  残った parallel_workers 設定: ${LEFT:-?}   (0 であること)"
