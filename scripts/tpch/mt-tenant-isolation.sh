#!/usr/bin/env bash
# マルチテナンシー分離の訓練 (TPC-H 版) — **テナントキーがファクトテーブルにないとき**何が変わるか。
#
# tpcds 版(scripts/tpcds/mt-tenant-isolation.sh)と同じ問いを立てるが、出発点が違う。
#
#   tpcds: テナント(店舗)がファクトに**直接**ある — store_sales.ss_store_sk
#          → RLS ポリシーも、パーティションキーも、複合インデックスもすぐ使える。
#   tpch : テナント(国)がファクトから**2結合離れている**
#          → lineitem → orders(o_custkey) → customer(c_nationkey) → nation
#          → RLS ポリシーに使う列が**ない**。パーティションキーに使う列もない。
#
# そのため tpch 版の最初の問いは「どの戦略が良いか」ではなく
# **「分離を論じる前に何を先に支払わなければならないか」** である。答えは §T-9 のそれ —
# 非正規化だ。このスクリプトはその入場料を測り、支払った後に何が開けるかを見る。
#
#   N. 正規化のまま      分離: アプリケーションが毎回2結合を付ける (RLS 不可)
#   A. 非正規化           lineitem に l_nationkey を下ろす → ここから先は tpcds の A と同じ
#   B. 非正規化 + LIST パーティション
#   C. テナント別スキーマ (25個)
#
# 測るもの:
#   ① テナント範囲の参照   — 2結合がどれだけ高いか、非正規化がそれをどれだけ減らすか
#   ② 非正規化の入場料     — バックフィル時間・ストレージ増加 (§T-9 と同じ計算、別の目的)
#   ③ RLS の可能性         — 正規化状態では**構造的に不可能**であることを示す
#   ④ WHERE 漏れによる流出 — 戦略ごとに、条件を書き忘れた参照が何を返すか
#   ⑤ テナントの移動       — **tpch 固有。** 店舗は動かないが、顧客は国を移る。
#                          パーティションでは行がパーティションをまたぎ、旧テナントキーを知らないとプルーニングが効かない。
#   ⑥ テナント横断の集計   — 「全国の売上」が戦略ごとにどんな形になるか
#
# 使い方:
#   ./mt-tenant-isolation.sh            # 全部、各測定 4回の最小値
#   (SF=10 以上で ⑥ の N が共有メモリで死ぬ場合 — work_mem ではなく /dev/shm の問題だ。
#    スクリプトが原因と処方を出力し、並列を切ってでも値を残す。)
#   ./mt-tenant-isolation.sh 6
#   ONLY=125 ./mt-tenant-isolation.sh   # ①②⑤のみ
#   KEEP=1 ./mt-tenant-isolation.sh     # 実験オブジェクトを残しておく
#
# 前提条件: tpch schema → load → index (§0-4)。なければ ./scripts/restore-lab.sh
set -uo pipefail

REPEAT="${1:-4}"
ONLY="${ONLY:-123456}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"
export PGPASSWORD=tuner

if command -v psql >/dev/null 2>&1; then
  sql()  { psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q -tAc "$1"; }
  sqlv() { psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q -c "$1"; }
else
  sql()  { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -X -q -tAc "$1"; }
  sqlv() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpch -X -q -c "$1"; }
fi

if ! sql "SELECT 1 FROM lineitem LIMIT 1" >/dev/null 2>&1; then
  echo "  lineitem がありません。先に ./scripts/restore-lab.sh を実行してください。"; exit 1
fi

ms_of() { echo "$1" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+'; }
best_ms() {
  local pre="$1" Q="$2" b="" v
  sql "$pre EXPLAIN (ANALYZE) $Q" >/dev/null 2>&1
  for _ in $(seq "$REPEAT"); do
    v=$(ms_of "$(sql "$pre EXPLAIN (ANALYZE) $Q")")
    [ -z "$v" ] && continue
    [ -z "$b" ] && b="$v" || b=$(awk -v a="$b" -v c="$v" 'BEGIN{print (c+0<a+0)?c:a}')
  done
  echo "${b:-?}"
}
scan_of() { sql "$1 EXPLAIN (COSTS OFF) $2" | grep -oE '(Parallel )?(Seq Scan|Index Scan|Index Only Scan|Bitmap Heap Scan) (using [a-z0-9_]+ )?on [a-z0-9_.]+' | head -1; }
# **hit=0 なら PostgreSQL はその項目を丸ごと省略する。** そのため 'shared hit=' で拾うと
# top ノードの行を飛ばして、より深いノードの値を拾う — テーブルが shared_buffers より大きいと
# (SF=10 など) 常にそうなり、buffers 列が時間とまったく合わない小さな値で出力される。
# 最初の 'Buffers: shared' 行を捉え、2つの項目をそれぞれデフォルト 0 で読む。
# **時間と同じキャッシュ状態で測らなければならない。** best_ms はウォームアップ後の 4回最小値だが、
# bufs_of がウォームアップなしで1回だけ回ると(しかも printf の引数順で先に回ると) buffers は
# 最も冷えた実行になる — SF=10 で A・B・C がすべて hit=0 と出力されたのがその症状だ。
# 1回捨てて2回目を読み、2つの列の条件を揃える。
bufs_of() { sql "$1 EXPLAIN (ANALYZE, BUFFERS) $2" >/dev/null 2>&1
            sql "$1 EXPLAIN (ANALYZE, BUFFERS) $2" | awk '/Buffers: shared/{h=0;r=0; if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4); if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); printf "hit=%d read=%d", h, r; exit}'; }
joins_of() { sql "EXPLAIN (COSTS OFF) $1" | grep -cE 'Nested Loop|Hash Join|Merge Join'; }

# ── 交互測定 ────────────────────────────────────────────────────────
# 3つのことを一度に直す:
#  (1) **時間と buffers を同じ実行から**抜き出す。別々に回すとキャッシュ状態が変わり、
#      SF=10 で時間はウォームなのに buffers はコールド(hit=0)で出力されることが起きる。
#  (2) **ラウンドごとに戦略を交互にする**。固定順序で1回ずつ回すと前の戦略がキャッシュを追い出して
#      後の戦略が不利になり、その差を戦略のせいと読むことになる(§T-0 原則 6)。
#      実際にこの表で RLS が A より*速く*見えたことがある — 順序が作った値だった。
#  (3) **ばらつきも一緒に出力する。** 最小値だけだと「この差はノイズの範囲内か」を読む人が
#      判断できない。(最大−最小)/最小 を ±% で付け、その幅より小さい差は
#      主張しないようにする。
# 入力は "ラベル|事前SET|クエリ" の並び。結果は M_MS/M_BUF/M_DEV にラベルをキーとして入る。
declare -A M_MS M_BUF M_DEV
one_run() {   # "$1 pre" "$2 query" → "ms|hit|read"
  sql "$1 EXPLAIN (ANALYZE, BUFFERS) $2" | awk '
    /Buffers: shared/ && !seen { h=0; r=0;
      if (match($0,/hit=[0-9]+/))  h=substr($0,RSTART+4,RLENGTH-4);
      if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); seen=1 }
    /Execution Time:/ { t=$3 }
    END { printf "%s|%d|%d", t, h, r }'
}
measure_set() {
  local specs=("$@") sp lbl rest pre Q r out ms h rd
  local -A MAXV
  for sp in "${specs[@]}"; do lbl="${sp%%|*}"; M_MS[$lbl]=""; MAXV[$lbl]=""; done
  # ウォームアップ 1回 — 初回実行の計画キャッシュ・ヒントビットのコストを全戦略で等しく払い落とす。
  for sp in "${specs[@]}"; do rest="${sp#*|}"; pre="${rest%%|*}"; Q="${rest#*|}"
    sql "$pre EXPLAIN (ANALYZE, BUFFERS) $Q" >/dev/null 2>&1; done
  for r in $(seq "$REPEAT"); do
    for sp in "${specs[@]}"; do
      lbl="${sp%%|*}"; rest="${sp#*|}"; pre="${rest%%|*}"; Q="${rest#*|}"
      IFS='|' read -r ms h rd <<<"$(one_run "$pre" "$Q")"
      case "$ms" in ''|*[!0-9.]*) continue;; esac
      if [ -z "${M_MS[$lbl]}" ] || awk -v a="$ms" -v b="${M_MS[$lbl]}" 'BEGIN{exit !(a<b)}'; then
        M_MS[$lbl]="$ms"; M_BUF[$lbl]="hit=$h read=$rd"
      fi
      if [ -z "${MAXV[$lbl]}" ] || awk -v a="$ms" -v b="${MAXV[$lbl]}" 'BEGIN{exit !(a>b)}'; then
        MAXV[$lbl]="$ms"
      fi
    done
  done
  for sp in "${specs[@]}"; do lbl="${sp%%|*}"
    M_DEV[$lbl]=$(awk -v hi="${MAXV[$lbl]:-0}" -v lo="${M_MS[$lbl]:-0}" \
                  'BEGIN{ if(lo>0) printf "±%.0f%%", 100*(hi-lo)/lo; else printf "-" }')
  done
}

# tpcds 版の teardown のバグをそのまま踏襲しない — 文を別々に送る。
# 1つの -c にまとめると、後ろの失敗が前の DROP までロールバックさせ、後片付けが黙って行われない。
teardown() {
  sql "SET client_min_messages=warning; DROP TABLE IF EXISTS li_mt CASCADE" >/dev/null 2>&1
  sql "SET client_min_messages=warning; DROP TABLE IF EXISTS li_part CASCADE" >/dev/null 2>&1
  sql "DO \$\$ DECLARE s text; BEGIN
         FOR s IN SELECT nspname FROM pg_namespace WHERE nspname LIKE 'mt_n%' LOOP
           EXECUTE 'DROP SCHEMA '||quote_ident(s)||' CASCADE'; END LOOP; END \$\$" >/dev/null 2>&1
  sql "DO \$\$ BEGIN IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='mt_app_tpch') THEN
         EXECUTE 'DROP OWNED BY mt_app_tpch'; EXECUTE 'DROP ROLE mt_app_tpch'; END IF; END \$\$" >/dev/null 2>&1
}

NT=$(sql "SELECT count(*) FROM nation")
T_ME=3; T_OTHER=7
NLI=$(sql "SELECT count(*) FROM lineitem")

echo "マルチテナンシー分離の訓練 (TPC-H) — テナント ${NT}個(国)、lineitem ${NLI} 行、各測定 ${REPEAT}回の最小値"
echo "問い: \"国 ${T_ME} の顧客たちの売上合計\""
echo
echo "  ※ tpcds 版と違う出発点: lineitem には国の列が**ない。**"
echo "     経路は lineitem → orders(o_custkey) → customer(c_nationkey) で2結合だ。"
echo

# ══════════════════════════════════════════════════════════════════════
# 準備
# ══════════════════════════════════════════════════════════════════════
echo "── 準備 ──"
teardown
T0=$(date +%s)

# A. 非正規化 — テナントキー(l_nationkey)をファクトに下ろす。
#    o_custkey も一緒に下ろす: ⑤のテナント移動が「この顧客の行」を探す必要があるためである。
#    (元のキー l_orderkey・l_linenumber も維持 — ないと行を特定できない、§T-9 のあの教訓)
sql "CREATE TABLE li_mt AS
       SELECT l.l_orderkey, l.l_linenumber, l.l_partkey, l.l_suppkey, l.l_quantity,
              l.l_extendedprice, l.l_discount, l.l_shipdate,
              c.c_nationkey AS l_nationkey, o.o_custkey
       FROM lineitem l JOIN orders o ON l.l_orderkey = o.o_orderkey
                       JOIN customer c ON o.o_custkey = c.c_custkey;
     CREATE INDEX ON li_mt (l_nationkey, l_shipdate);
     CREATE INDEX ON li_mt (o_custkey);
     ANALYZE li_mt;" >/dev/null 2>&1
TA=$(date +%s)

# B. LIST パーティション
PARTS=""
for n in $(seq 0 $((NT-1))); do PARTS="$PARTS CREATE TABLE li_p_$n PARTITION OF li_part FOR VALUES IN ($n);"; done
sql "CREATE TABLE li_part (LIKE li_mt) PARTITION BY LIST (l_nationkey);
     $PARTS
     INSERT INTO li_part SELECT * FROM li_mt;
     CREATE INDEX ON li_part (l_shipdate);
     CREATE INDEX ON li_part (o_custkey);
     ANALYZE li_part;" >/dev/null 2>&1
TB=$(date +%s)

# C. テナント別スキーマ
SCH=""
for n in $(seq 0 $((NT-1))); do
  SCH="$SCH CREATE SCHEMA mt_n$n;
       CREATE TABLE mt_n$n.lineitem AS SELECT * FROM li_mt WHERE l_nationkey=$n;
       CREATE INDEX ON mt_n$n.lineitem (l_shipdate);
       ANALYZE mt_n$n.lineitem;"
done
sql "$SCH" >/dev/null 2>&1
TC=$(date +%s)

sql "CREATE ROLE mt_app_tpch NOLOGIN;
     GRANT USAGE ON SCHEMA public TO mt_app_tpch;
     GRANT SELECT ON li_mt, li_part, lineitem, orders, customer TO mt_app_tpch;
     ALTER TABLE li_mt ENABLE ROW LEVEL SECURITY;
     ALTER TABLE li_mt FORCE  ROW LEVEL SECURITY;
     CREATE POLICY tenant_only ON li_mt
       USING (l_nationkey = current_setting('app.nation', true)::int);" >/dev/null 2>&1
sql "CREATE POLICY owner_all ON li_mt TO tuner USING (true);" >/dev/null 2>&1

[ "$(sql "SELECT count(*) FROM li_mt")" = "$NLI" ] || {
  echo "  [中断] li_mt がちゃんと作られなかった。teardown 後に再試行。"; exit 1; }

printf "  A 非正規化コピー       %3ds   %s\n" $((TA-T0)) "$(sql "SELECT pg_size_pretty(pg_total_relation_size('li_mt'))")"
printf "  B LIST パーティション %2d個    %3ds   %s\n" "$NT" $((TB-TA)) "$(sql "SELECT pg_size_pretty(sum(pg_total_relation_size(inhrelid))) FROM pg_inherits WHERE inhparent='li_part'::regclass")"
printf "  C スキーマ %2d個         %3ds   %s\n" "$NT" $((TC-TB)) "$(sql "SELECT pg_size_pretty(sum(pg_total_relation_size(c.oid))) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname LIKE 'mt_n%' AND c.relkind='r'")"
echo

QN="SELECT sum(l.l_extendedprice) FROM lineitem l
      JOIN orders o ON l.l_orderkey = o.o_orderkey
      JOIN customer c ON o.o_custkey = c.c_custkey
     WHERE c.c_nationkey = $T_ME"
QA="SELECT sum(l_extendedprice) FROM li_mt   WHERE l_nationkey = $T_ME"
QB="SELECT sum(l_extendedprice) FROM li_part WHERE l_nationkey = $T_ME"
QC="SELECT sum(l_extendedprice) FROM lineitem"
PRE_C="SET search_path = mt_n$T_ME;"
PRE_RLS="SET ROLE mt_app_tpch; SET app.nation = '$T_ME';"

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① テナント範囲の参照 — 2結合を支払うか、非正規化でなくすか ──"
C1=("N 正規化 (2結合)||$QN" "A 非正規化||$QA" "A + RLS|$PRE_RLS|$QA" "B パーティション||$QB" "C スキーマ|$PRE_C|$QC")
measure_set "${C1[@]}"
printf "  %-24s %6s %-38s %-18s %9s %8s\n" "戦略" "結合" "スキャン" "buffers" "min(ms)" "ばらつき"
printf "  %s\n" "------------------------------------------------------------------------------------------------------------"
for sp in "${C1[@]}"; do
  lbl="${sp%%|*}"; rest="${sp#*|}"; pre="${rest%%|*}"; Q="${rest#*|}"
  printf "  %-24s %6s %-38s %-18s %9s %8s\n" "$lbl" "$(joins_of "$Q")" "$(scan_of "$pre" "$Q")" \
    "${M_BUF[$lbl]}" "${M_MS[$lbl]}" "${M_DEV[$lbl]}"
done
echo
echo "  ※ ${REPEAT}ラウンドの**交互**測定だ(戦略を順番に回す)。buffers は最小時間が出た"
echo "     まさにその実行の値なので、2つの列の条件は同じだ。**ばらつきより小さい差は主張しないこと** —"
echo "     たとえば A と A+RLS の時間差がばらつきの範囲内なら、RLS のオーバーヘッドは buffers 列で語るべきだ"
echo "     (アクセス量が同じなら、ポリシーが追加のアクセスを生んでいないということだ)。"
echo
echo "  ※ **交互測定はタダではない。** 順序の偏りはなくしたが、代わりに戦略同士がキャッシュを追い出し合い"
echo "     同じ条件でも回ごとに揺れる — 特に N は元の 14GB を走査して他の戦略のキャッシュを"
echo "     丸ごと吹き飛ばす。ばらつきが大きく出たら、それは故障ではなく**その数値がもともとそれだけ"
echo "     不安定だという報告**だ。固定順序で測るとばらつきは小さく見えるが、それは順序が作った"
echo "     安定性なのでより悪い — **見えない偏りより見えるばらつきの方がましだ。**"
echo "     ばらつきが大きければ REPEAT を増やす: ./mt-tenant-isolation.sh 8"
echo
echo "  解釈: N の結合2つがテナント参照**1回ごとに**付く。これが tpcds 版にはなかったコストだ。"
echo "        tpcds では①に差が出なかったが(戦略に関係なく 2~3ms)、ここでは N だけがはっきり違う —"
echo "        テナントキーがファクトにないことは、まず参照経路の問題として現れる。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② 非正規化の入場料 — 分離を論じる前に払うべき値 ──"
printf "  バックフィル(CREATE TABLE AS + インデックス2個 + ANALYZE)   %ds\n" $((TA-T0))
sqlv "SELECT pg_size_pretty(pg_total_relation_size('lineitem')) AS 元_lineitem,
             pg_size_pretty(pg_total_relation_size('li_mt'))    AS 非正規化_コピー,
             pg_size_pretty(pg_total_relation_size('li_mt') + pg_total_relation_size('lineitem')) AS 合計;"
echo "  (コピーが元より小さいのは、実習に必要な列だけを持ってきたからだ。運用では"
echo "   元のテーブルに列を**追加**するので、元がその分大きくなる — ALTER TABLE ADD COLUMN"
echo "   自体は即時だが、値を埋める UPDATE は全行の再書き込みなので、テーブルが一度2倍になる。)"
echo
echo "  そしてこの値は1回きりではない — **顧客が国を移るたびに伝播しなければならない**(⑤)。"
echo "  §T-9 が測ったのと同じ種類の代償であり、ここではそれが分離の前提条件だ。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ RLS の可能性 — 正規化状態では構造的に不可能だ ──"
echo "  lineitem にポリシーをかけるには、ポリシー式が参照する列が必要だ。あるか:"
# table_schema を条件に入れないと、C が作った mt_n*.lineitem 25個も一緒に拾われ、
# 「l_nationkey が 25回」という、この節の結論と正反対の出力が出る(実際にそうなった)。
# 元は public.lineitem の1つだけだ。
sql "SELECT '    public.lineitem の列のうち nation 関連: '||
            coalesce(nullif(string_agg(column_name, ', '),''), '**なし**')
     FROM information_schema.columns
     WHERE table_schema='public' AND table_name='lineitem' AND column_name LIKE '%nation%'"
echo
echo "  だからこういうポリシーは作れない — 実際に試してみる:"
ERR=$(sql "CREATE POLICY p_impossible ON lineitem USING (l_nationkey = 1)" 2>&1 | head -1)
echo "    CREATE POLICY ... USING (l_nationkey = 1)"
echo "    → ${ERR:-(予想に反して成功した — 確認が必要)}"
echo
echo "  結合を入れたポリシーは構文上可能だが(サブクエリ)、**すべての行ごとに**そのサブクエリが回る:"
sql "SET client_min_messages=warning;
     CREATE POLICY p_join ON lineitem USING (
       l_orderkey IN (SELECT o_orderkey FROM orders o JOIN customer c ON o.o_custkey=c.c_custkey
                      WHERE c.c_nationkey = current_setting('app.nation', true)::int))" >/dev/null 2>&1
sql "ALTER TABLE lineitem ENABLE ROW LEVEL SECURITY" >/dev/null 2>&1
JP=$(sql "SET ROLE mt_app_tpch; SET app.nation='$T_ME';
          EXPLAIN (COSTS OFF) SELECT count(*) FROM lineitem" 2>&1 | grep -cE 'Hash Join|Nested Loop|SubPlan|Seq Scan on orders')
echo "    ポリシーが計画に押し込んだ結合・サブプランのノード: ${JP}個"
sql "SET client_min_messages=warning; ALTER TABLE lineitem DISABLE ROW LEVEL SECURITY;
     DROP POLICY IF EXISTS p_join ON lineitem" >/dev/null 2>&1
echo
echo "  → RLS は「テナントキーがその行にある」ことを前提とする。なければポリシーが結合を背負い、"
echo "     その結合は**そのテーブルを読むすべてのクエリ**に付く。非正規化が先である理由だ。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 4; then
echo "── ④ WHERE 漏れによる流出 ──"
MINE=$(sql "SELECT count(*) FROM li_mt WHERE l_nationkey=$T_ME")
L_N=$(sql "SELECT count(*) FROM lineitem")
L_A=$(sql "SELECT count(*) FROM li_mt")
L_R=$(sql "$PRE_RLS SELECT count(*) FROM li_mt")
L_B=$(sql "SELECT count(*) FROM li_part")
L_C=$(sql "$PRE_C SELECT count(*) FROM lineitem")
printf "  自テナント %s 行 / 全体 %s 行\n\n" "$MINE" "$NLI"
printf "  %-24s %12s   %s\n" "戦略" "返った行数" "判定"
printf "  %s\n" "---------------------------------------------------------"
jd() { [ "$1" = "$MINE" ] && echo "分離済み" || echo "**流出**"; }
printf "  %-24s %12s   %s\n" "N 正規化"   "$L_N" "$(jd "$L_N")"
printf "  %-24s %12s   %s\n" "A 非正規化" "$L_A" "$(jd "$L_A")"
printf "  %-24s %12s   %s\n" "A + RLS"    "$L_R" "$(jd "$L_R")"
printf "  %-24s %12s   %s\n" "B パーティション"   "$L_B" "$(jd "$L_B")"
printf "  %-24s %12s   %s\n" "C スキーマ"   "$L_C" "$(jd "$L_C")"
echo
echo "  tpcds 版と同じ結論だ — パーティションは分離ではなく、分離を与えるのは RLS とスキーマだけだ。"
echo "  ただし tpch ではその RLS を使うために、②の非正規化を先に支払う必要があった。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 5; then
echo "── ⑤ テナントの移動 — tpcds にはなかった問題 ──"
echo "  店舗は別の店舗にならないが、**顧客は国を移る。** するとその顧客の過去の"
echo "  売上行がすべて別のテナントに再分類されなければならない。戦略ごとにその作業が違う形になる。"
echo
CUST=$(sql "SELECT o_custkey FROM orders GROUP BY 1 ORDER BY count(*) DESC LIMIT 1")
CN=$(sql "SELECT l_nationkey FROM li_mt WHERE o_custkey=$CUST LIMIT 1")
CROWS=$(sql "SELECT count(*) FROM li_mt WHERE o_custkey=$CUST")
echo "  対象: 顧客 $CUST (国 $CN → $T_OTHER)、移すべき lineitem ${CROWS} 行"
echo
# 壁時計で測ってはいけない — psql の接続オーバーヘッドが約 30ms なので、1ms 程度の差が丸ごと埋もれる。
# (最初にそうやって測って4つの戦略が 42~47ms ですべて同じに見え、差がないと書くところだった。)
# EXPLAIN (ANALYZE) の Execution Time はサーバーが実際に使った時間である。
mv_ms() {  # $1 = UPDATE 文 → サーバー実行時間の最小値(ms)
  local b="" v
  sql "BEGIN; EXPLAIN (ANALYZE) $1; ROLLBACK;" >/dev/null 2>&1
  for _ in $(seq "$REPEAT"); do
    v=$(sql "BEGIN; EXPLAIN (ANALYZE) $1; ROLLBACK;" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+')
    [ -z "$v" ] && continue
    [ -z "$b" ] && b="$v" || b=$(awk -v a="$b" -v c="$v" 'BEGIN{print (c+0<a+0)?c:a}')
  done; echo "${b:-?}"
}
nparts() { sql "EXPLAIN (COSTS OFF) $1" | grep -c 'Update on li_p_'; }
U_N="UPDATE customer SET c_nationkey=$T_OTHER WHERE c_custkey=$CUST"
U_A="UPDATE li_mt   SET l_nationkey=$T_OTHER WHERE o_custkey=$CUST"
U_B0="UPDATE li_part SET l_nationkey=$T_OTHER WHERE o_custkey=$CUST"
U_B1="UPDATE li_part SET l_nationkey=$T_OTHER WHERE l_nationkey=$CN AND o_custkey=$CUST"

printf "  %-40s %10s %s\n" "戦略" "サーバー(ms)" "触るパーティション"
printf "  %s\n" "----------------------------------------------------------------------"
printf "  %-40s %10s %s\n"   "N 正規化 — customer 1行を直せば終わり" "$(mv_ms "$U_N")" "-"
printf "  %-40s %10s %s\n"   "A 非正規化 — その顧客のファクト行すべて" "$(mv_ms "$U_A")" "-"
printf "  %-40s %10s %s個\n" "B パーティション — 旧国を知らない"     "$(mv_ms "$U_B0")" "$(nparts "$U_B0")"
printf "  %-40s %10s %s個\n" "B パーティション — 旧国を知っている"   "$(mv_ms "$U_B1")" "$(nparts "$U_B1")"
echo
echo "  行は実際にパーティションをまたぐか:"
sql "BEGIN; $U_B1;
     SELECT '    li_p_$T_OTHER に到着した行: '||count(*) FROM li_p_$T_OTHER WHERE o_custkey=$CUST;
     ROLLBACK;"
echo
# プルーニングがどれだけ重要かは**インデックスがあるかどうかにかかっている。** 上の表は o_custkey インデックスが
# ある状態だ(プルーニングできなくてもパーティションごとにインデックスで探すので安い)。なければ 25回のフルスキャンになる。
echo "  ところで上の2つの B 行の差が小さいなら、それは o_custkey インデックスのおかげだ。消して測り直してみる:"
sql "SET client_min_messages=warning; DROP INDEX IF EXISTS li_part_o_custkey_idx" >/dev/null 2>&1
printf "    インデックスなし・旧国を知らない   %10s ms   (%s個のパーティション、%s)\n" \
  "$(mv_ms "$U_B0")" "$(nparts "$U_B0")" \
  "$(sql "EXPLAIN (COSTS OFF) $U_B0" | grep -oE 'Seq Scan|Index Scan' | sort -u | tr '\n' ' ')"
printf "    インデックスなし・旧国を知っている %10s ms   (%s個のパーティション)\n" "$(mv_ms "$U_B1")" "$(nparts "$U_B1")"
sql "CREATE INDEX ON li_part (o_custkey); ANALYZE li_part;" >/dev/null 2>&1
echo
echo "  解釈 — ここが tpch 版の核心だ。"
echo "   · **N が圧倒的に安い。** 正規化モデルではテナント移動が customer 1行の UPDATE で終わる。"
echo "     ①で2結合の代償を払ったその正規化が、⑤ではまさにその理由で1桁倍の得になる。"
echo "     tpcds にはこの軸がそもそもなかった — 店舗は別の店舗にならないからだ。"
echo "   · A・B は §T-9 の伝播問題をそのまま受け継ぐ。非正規化で買った参照速度の請求書だ。"
echo "   · B ではその UPDATE が**行をパーティションの外へ移す**(内部的には DELETE+INSERT)。"
echo "   · プルーニングがどれだけ重要かは**インデックスがあるかどうかにかかっている。** インデックスがあればプルーニング"
echo "     できなくてもパーティションごとに安く探せて差は小さく、なければパーティション数だけフルスキャンになり大きく開く。"
echo "     §T-3 の「NL が崩れる条件はフィルタの幅ではなく内側のインデックスの不在」と同じ構造だ。"
echo "   · そしてテナント移動は普通「この顧客を移せ」で始まり、**旧国を知らないまま**始まる。"
echo "     プルーニングを受けるには、アプリケーションが旧テナントを覚えて条件に載せなければならない —"
echo "     スキーマの選択がアプリケーションに宿題を押し付けた格好だ。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 6; then
echo "── ⑥ テナント横断の集計 — 「全国の売上」 ──"
XN="SELECT c.c_nationkey, sum(l.l_extendedprice) FROM lineitem l
      JOIN orders o ON l.l_orderkey=o.o_orderkey JOIN customer c ON o.o_custkey=c.c_custkey
     GROUP BY 1 ORDER BY 2 DESC"
XA="SELECT l_nationkey, sum(l_extendedprice) FROM li_mt   GROUP BY 1 ORDER BY 2 DESC"
XB="SELECT l_nationkey, sum(l_extendedprice) FROM li_part GROUP BY 1 ORDER BY 2 DESC"
XC=""; for n in $(seq 0 $((NT-1))); do
  [ -n "$XC" ] && XC="$XC UNION ALL "
  XC="$XC SELECT $n AS l_nationkey, sum(l_extendedprice) FROM mt_n$n.lineitem"
done
XC="SELECT * FROM ($XC) u ORDER BY 2 DESC"
# N はこのスクリプトで最も重いクエリだ(6千万行 × 2結合)。大きな規模ではここで
# サーバーが死ぬことがあるので、測る前に**1回回してエラーを先に確認する** —
# 失敗を飲み込むと表に '?' だけが残り、原因がわからない。
XN_ERR=$(sql "EXPLAIN (ANALYZE) $XN" 2>&1 | grep -m1 "ERROR" || true)
XN_PRE=""; XN_TAG=""
if [ -n "$XN_ERR" ]; then
  echo "  [N 測定失敗] $XN_ERR"
  case "$XN_ERR" in
    *"shared memory segment"*|*"No space left on device"*)
      echo "    原因: 並列ハッシュが使う**動的共有メモリ(DSA)**のセグメントを /dev/shm に確保できない。"
      echo "          DSA は 1MB から始めて**倍々に増やしながら**(…64→128→256MB)確保するので、"
      echo "          要求サイズは work_mem ではなく**総割り当て量**が決める。"
      echo "          → **work_mem を下げても同じサイズを要求する**(512MB に下げても同じことを確認)。"
      echo "    **ホストの df -h /dev/shm を見てはいけない。** コンテナ内は別だ —"
      echo "    ホストに 62GB 空いているのに 256MB を確保できなかったなら、それは PostgreSQL が"
      echo "    その /dev/shm を見ていないという**証拠**だ。"
      echo "    確認:  docker exec ${CONTAINER} df -h /dev/shm     # コンテナ内の値"
      echo "           (ホストインストール版なら) df -h /dev/shm"
      echo "    処方:  docker/docker-compose.yml の shm_size を増やす (このリポジトリは 8g)"
      echo "           その後 docker compose up -d --force-recreate postgres"
      echo "           ホストインストール版なら  sudo mount -o remount,size=8G /dev/shm"
      echo "           最後の手段  ALTER SYSTEM SET dynamic_shared_memory_type='mmap'; の後に再起動"
      echo "             — セグメントを /dev/shm の代わりに \$PGDATA に置く(遅いが容量の制約がない)"
      echo "    ※ A・B・C は同じ規模で問題なく回った — 単一テーブルなので並列ハッシュを使わない。"
      echo "       **データや計画の問題ではなく環境の限界だ。**" ;;
  esac
  # それでも数字は残す — 並列を切れば DSA は不要だ。条件が違うので**表に明示**する。
  XN_PRE="SET max_parallel_workers_per_gather=0;"
  if [ -z "$(sql "$XN_PRE EXPLAIN (ANALYZE) $XN" 2>&1 | grep -m1 'ERROR' || true)" ]; then
    XN_TAG=" (直列強制)"
    echo "    → 並列を切って測った値を、下の表に「(直列強制)」と明示して載せる。"
    echo "       **他の行と直接比較してはいけない** — あの行だけワーカーなしで回ったものだ。"
  else
    XN_PRE=""; echo "    → 並列を切っても失敗した。N はこの環境では測れない。"
  fi
  echo
fi
C6=("N 正規化 (2結合)|$XN_PRE|$XN" "A 非正規化||$XA" "B パーティション||$XB" "C スキーマ||$XC")
measure_set "${C6[@]}"
printf "  %-22s %10s %8s %-20s %s\n" "戦略" "min(ms)" "ばらつき" "buffers" "クエリ長"
printf "  %s\n" "---------------------------------------------------------------------------------"
printf "  %-22s %10s %8s %-20s %s字%s\n" "N 正規化 (2結合)" "${M_MS[N 正規化 (2結合)]}" "${M_DEV[N 正規化 (2結合)]}" "${M_BUF[N 正規化 (2結合)]}" "${#XN}" "$XN_TAG"
printf "  %-22s %10s %8s %-20s %s字\n" "A 非正規化" "${M_MS[A 非正規化]}" "${M_DEV[A 非正規化]}" "${M_BUF[A 非正規化]}" "${#XA}"
printf "  %-22s %10s %8s %-20s %s字\n" "B パーティション"   "${M_MS[B パーティション]}"   "${M_DEV[B パーティション]}"   "${M_BUF[B パーティション]}"   "${#XB}"
printf "  %-22s %10s %8s %-20s %s字 (UNION ALL ×%s)\n" "C スキーマ" "${M_MS[C スキーマ]}" "${M_DEV[C スキーマ]}" "${M_BUF[C スキーマ]}" "${#XC}" "$NT"
echo
echo "  ※ ここも ${REPEAT}ラウンドの交互測定だ。**A と B の buffers がほぼ同じなのに時間が分かれるなら**"
echo "     それは I/O ではなく、パーティションを 25個開いて Append でまとめるオーバーヘッドだ — アクセス量を統制した"
echo "     状態での比較なので、そう読める。"
echo
echo "  解釈: 横断集計は tpcds と同じ方向だ — C のクエリがテナント数だけ伸びる。"
echo "        ただし tpch ではテナントが ${NT}個なのでその負担がより大きく(文字数 ${#XC})、国が1つ"
echo "        増えるたびにこのクエリを直さなければならない。漏らすと黙って誤った合計が出る。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — 残しておく: li_mt / li_part / スキーマ mt_n* / ロール mt_app_tpch"
else
  teardown
  LEFT=$(sql "SELECT count(*) FROM pg_class WHERE relname LIKE 'li\_%'")
  POL=$(sql "SELECT count(*) FROM pg_policies WHERE tablename='lineitem'")
  RLS=$(sql "SELECT count(*) FROM pg_class WHERE relname='lineitem' AND relrowsecurity")
  echo "  実験オブジェクトを消した (lineitem の元データには触れていない)。"
  echo "  残った li_* ${LEFT}個 / lineitem ポリシー ${POL}個 / lineitem RLS 有効 ${RLS}個  (すべて 0 でなければならない)"
fi
