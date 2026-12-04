#!/usr/bin/env bash
# マルチテナンシー分離トレーニング — 同じデータを三つの分離戦略で置き、**何が分かれるかを測る。**
#
# テナント = 店舗(ss_store_sk)。store_sales 200万行が 12 テナントに分かれる。
#
#   A. 共有テーブル + tenant_id カラム   (プールモデル)      分離: WHERE 句 / 任意で RLS
#   B. 共有テーブル + LIST パーティション (プールモデル変形) 分離: なし — パーティションは性能のための仕組みである
#   C. テナント別スキーマ                 (ブリッジモデル)   分離: search_path
#   (D. テナント別 DB/インスタンスはこのスクリプトの範囲外 — 同じインスタンス内では CPU を
#       分け合うしかないというのが⑥の結論であり、それが D が必要な理由である。)
#
# 測るもの:
#   ① テナント範囲の検索          — 三つの戦略 + RLS が同じ問いに出す計画と時間
#   ② RLS のオーバーヘッド        — ポリシー条件がインデックスを活かすか、どれだけ上乗せされるか
#   ③ WHERE 漏れによる流出        — 条件を書き忘れた検索が他人のテナントを見せるか
#   ④ テナント横断の集計          — 「全店舗合計」が戦略ごとにどれほど違う形になるか
#   ⑤ DDL のファンアウト          — インデックス一つの追加が何回の DDL になるか
#   ⑥ 騒がしい隣人                — 隣のテナントの負荷が自分の検索をどれだけ遅らせるか (物理配置 vs CPU を分けて)
#
# verify-lab の DB-13(RowLevelSecurityCase)は 4行の表で RLS の**正確性**を検証する。
# ここでは 200万行で**性能と運用コスト**を測る — 同じテーマの別の問いである。
#
# 使い方:
#   ./mt-tenant-isolation.sh            # すべて、各測定 4回の最小値
#   ./mt-tenant-isolation.sh 6          # 6回
#   ONLY=13 ./mt-tenant-isolation.sh    # ①③だけ
#   KEEP=1 ./mt-tenant-isolation.sh     # 実験オブジェクトを残しておく (psql で直接見るとき)
#
# 前提条件: tpcds schema → load → index (§0-4)。pgbench が PATH にないと⑥は動かない。
set -uo pipefail

REPEAT="${1:-4}"
ONLY="${ONLY:-123456}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

# work_mem — このスクリプトが開くセッションにだけ設定する(PGOPTIONS)。サーバーの既定値には触れない。
# 上限であって予約ではないので、溢れることがなければ上げても変わらない。t7 のコメント参照。
WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"
export PGPASSWORD=tuner          # pgbench も同じ資格情報を使う

# psql にはフォールバックがあったが、**pgbench は素の呼び出しだった。** docker 経路で pgbench が
# ホスト側パスの -f ファイルを見つけられず、静かに空の値を出した(同じ罠を t9-isolation-levels
# で先に踏んだ — 表がまるごと 0 で表示された)。両者を一緒に分岐させておく。
if command -v psql >/dev/null 2>&1; then
  PG_VIA=host
  sql()  { psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -X -q -tAc "$1"; }
  sqlv() { psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -X -q -c "$1"; }
  sqlf() { psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -X -q -f "$1"; }
  PGBENCH(){ pgbench -h "$PGHOST_" -p "$PGPORT_" -U tuner "$@"; }
else
  PG_VIA=docker
  sql()  { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -X -q -tAc "$1"; }
  sqlv() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -X -q -c "$1"; }
  sqlf() { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -X -q < "$1"; }
  PGBENCH(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" pgbench -U tuner "$@"; }
fi
# -f で渡すファイルはコンテナ内になければならない。
pg_stage() {
  if [ "$PG_VIA" = host ]; then printf %s "$1"; return; fi
  docker cp "$1" "$CONTAINER:/tmp/$(basename "$1")" >/dev/null 2>&1
  printf %s "/tmp/$(basename "$1")"
}

if ! sql "SELECT 1 FROM store_sales LIMIT 1" >/dev/null 2>&1; then
  echo "  store_sales がありません。§0-4 の tpcds 準備コマンドを先に実行してください。"; exit 1
fi

ms_of() { echo "$1" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+'; }
# 反復の最小値。$1 = セッション準備 SQL(SET など、空でもよい), $2 = クエリ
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
# **hit=0 だと PostgreSQL はその項目自体を省略する。** そのため 'shared hit=' で拾うと
# top ノードの行を飛ばして、より深いノードの値を拾ってしまう — テーブルが shared_buffers より大きいと
# (SF=10 など)常にそうなり、buffers 列が時間とまったく合わない小さな値で表示される。
# 最初の 'Buffers: shared' 行を捕まえ、二つの項目をそれぞれ既定値 0 で読む。
# **時間と同じキャッシュ状態で測らなければならない。** best_ms はウォームアップ後 4回の最小値だが、
# bufs_of がウォームアップなしで一度だけ回ると(しかも printf の引数順で先に回ると)buffers は
# 最も冷えた実行になる — SF=10 で A・B・C がすべて hit=0 で表示されたのがその症状である。
# 一度捨てて二度目を読み、二つの列の条件を揃える。
bufs_of() { sql "$1 EXPLAIN (ANALYZE, BUFFERS) $2" >/dev/null 2>&1
            sql "$1 EXPLAIN (ANALYZE, BUFFERS) $2" | awk '/Buffers: shared/{h=0;r=0; if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4); if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); printf "hit=%d read=%d", h, r; exit}'; }

TENANTS=$(sql "SELECT string_agg(s_store_sk::text, ' ' ORDER BY s_store_sk) FROM store")
NT=$(echo "$TENANTS" | wc -w)
T_ME=3; T_OTHER=7          # 自分のテナント / 隣のテナント
D1=$(sql "SELECT min(d_date_sk) FROM date_dim WHERE d_year=1999 AND d_moy=6")
D2=$(sql "SELECT max(d_date_sk) FROM date_dim WHERE d_year=1999 AND d_moy=6")

echo "マルチテナンシー分離トレーニング — テナント ${NT}個(店舗)、store_sales $(sql "SELECT count(*) FROM store_sales") 行、各測定 ${REPEAT}回の最小値"
echo "問い: \"テナント ${T_ME} の 1999年6月の売上\"  (ss_sold_date_sk ${D1}~${D2})"
echo

# ══════════════════════════════════════════════════════════════════════
# 準備 — 三つの戦略を同じデータ・同じインデックス方針で作る
# ══════════════════════════════════════════════════════════════════════
echo "── 準備: 三つの戦略のコピーを作る (各 200万行) ──"
T0=$(date +%s)
# 後片付け — 文を**別々に**送る。一つの -c にまとめると一つのトランザクションになり、DROP ROLE が
# 「権限が残っている」で失敗した瞬間、前の DROP TABLE まですべてロールバックされる。
# 実際にそう作ったら後片付けが一度も行われていなかった — 二回目の実行が一回目の実行の
# テーブルをそのまま再利用し、⑤が「インデックスが既にある」で 41ms で終わることで発覚した。
# ロールの権限は DROP OWNED BY で先に剥がしておかないと DROP ROLE が通らない。
teardown() {
  sql "SET client_min_messages=warning; DROP TABLE IF EXISTS mt_shared CASCADE" >/dev/null 2>&1
  sql "SET client_min_messages=warning; DROP TABLE IF EXISTS mt_part CASCADE" >/dev/null 2>&1
  sql "DO \$\$ DECLARE s text; BEGIN
         FOR s IN SELECT nspname FROM pg_namespace WHERE nspname LIKE 'mt_t%' LOOP
           EXECUTE 'DROP SCHEMA '||quote_ident(s)||' CASCADE'; END LOOP; END \$\$" >/dev/null 2>&1
  sql "DO \$\$ BEGIN IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='mt_app') THEN
         EXECUTE 'DROP OWNED BY mt_app'; EXECUTE 'DROP ROLE mt_app'; END IF; END \$\$" >/dev/null 2>&1
}
teardown

# A. 共有テーブル。テナント先頭の複合インデックス — プールモデルで「事実上必須」とされるそのインデックス
sql "CREATE TABLE mt_shared AS SELECT ss_store_sk AS tenant_id, ss_sold_date_sk, ss_item_sk, ss_ticket_number,
       ss_customer_sk, ss_quantity, ss_ext_sales_price, ss_net_profit FROM store_sales;
     CREATE INDEX ON mt_shared (tenant_id, ss_sold_date_sk);
     ANALYZE mt_shared;" >/dev/null 2>&1
TA=$(date +%s)

# B. LIST パーティション。パーティションローカルインデックスは日付だけ — テナントはプルーニングが代わりに担う
PARTS=""
for t in $TENANTS; do PARTS="$PARTS CREATE TABLE mt_part_$t PARTITION OF mt_part FOR VALUES IN ($t);"; done
sql "CREATE TABLE mt_part (LIKE mt_shared) PARTITION BY LIST (tenant_id);
     $PARTS
     INSERT INTO mt_part SELECT * FROM mt_shared;
     CREATE INDEX ON mt_part (ss_sold_date_sk);
     ANALYZE mt_part;" >/dev/null 2>&1
TB=$(date +%s)

# C. テナント別スキーマ。各スキーマに同名のテーブル — アプリケーションは search_path だけを変える
SCH=""
for t in $TENANTS; do
  SCH="$SCH CREATE SCHEMA mt_t$t;
       CREATE TABLE mt_t$t.store_sales AS SELECT * FROM mt_shared WHERE tenant_id=$t;
       CREATE INDEX ON mt_t$t.store_sales (ss_sold_date_sk);
       ANALYZE mt_t$t.store_sales;"
done
sql "$SCH" >/dev/null 2>&1
TC=$(date +%s)

# RLS 用の一般ロール。スーパーユーザー・所有者は RLS を迂回するので、SET ROLE で降りて測る。
sql "CREATE ROLE mt_app NOLOGIN;
     GRANT USAGE ON SCHEMA public TO mt_app;
     GRANT SELECT ON mt_shared, mt_part TO mt_app;
     ALTER TABLE mt_shared ENABLE ROW LEVEL SECURITY;
     ALTER TABLE mt_shared FORCE  ROW LEVEL SECURITY;
     CREATE POLICY tenant_only ON mt_shared
       USING (tenant_id = current_setting('app.tenant', true)::int);" >/dev/null 2>&1
# 所有者(tuner)がポリシーなしで検索すると FORCE のせいで 0行になる → 所有者用の素通しポリシー
sql "CREATE POLICY owner_all ON mt_shared TO tuner USING (true);" >/dev/null 2>&1

[ "$(sql "SELECT count(*) FROM mt_shared")" = "$(sql "SELECT count(*) FROM store_sales")" ] || { echo "  [中断] mt_shared が正しく作られなかった (前回実行の残骸?)。teardown 後に再試行:"; echo "         KEEP=0 ONLY= ./mt-tenant-isolation.sh"; exit 1; }
printf "  A 共有テーブル+インデックス   %3ds   %s\n" $((TA-T0)) "$(sql "SELECT pg_size_pretty(pg_total_relation_size('mt_shared'))")"
printf "  B LIST パーティション %2d個     %3ds   %s\n" "$NT" $((TB-TA)) "$(sql "SELECT pg_size_pretty(sum(pg_total_relation_size(inhrelid))) FROM pg_inherits WHERE inhparent='mt_part'::regclass")"
printf "  C スキーマ %2d個          %3ds   %s\n" "$NT" $((TC-TB)) "$(sql "SELECT pg_size_pretty(sum(pg_total_relation_size(c.oid))) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname LIKE 'mt_t%' AND c.relkind='r'")"
echo

QA="SELECT sum(ss_ext_sales_price) FROM mt_shared WHERE tenant_id=$T_ME AND ss_sold_date_sk BETWEEN $D1 AND $D2"
QB="SELECT sum(ss_ext_sales_price) FROM mt_part   WHERE tenant_id=$T_ME AND ss_sold_date_sk BETWEEN $D1 AND $D2"
QC="SELECT sum(ss_ext_sales_price) FROM store_sales WHERE ss_sold_date_sk BETWEEN $D1 AND $D2"
PRE_C="SET search_path = mt_t$T_ME;"
PRE_RLS="SET ROLE mt_app; SET app.tenant = '$T_ME';"

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① テナント範囲の検索 — 同じ問い、四つの経路 ──"
printf "  %-26s %-58s %-18s %s\n" "戦略" "スキャン" "buffers" "min(ms)"
printf "  %s\n" "----------------------------------------------------------------------------------------------------------------"
printf "  %-26s %-58s %-18s %s\n" "A 共有+複合インデックス"     "$(scan_of '' "$QA")"        "$(bufs_of '' "$QA")"        "$(best_ms '' "$QA")"
printf "  %-26s %-58s %-18s %s\n" "A + RLS (mt_app)"      "$(scan_of "$PRE_RLS" "$QA")" "$(bufs_of "$PRE_RLS" "$QA")" "$(best_ms "$PRE_RLS" "$QA")"
printf "  %-26s %-58s %-18s %s\n" "B パーティション(プルーニング)"      "$(scan_of '' "$QB")"        "$(bufs_of '' "$QB")"        "$(best_ms '' "$QB")"
printf "  %-26s %-58s %-18s %s\n" "C スキーマ(search_path)" "$(scan_of "$PRE_C" "$QC")"  "$(bufs_of "$PRE_C" "$QC")"  "$(best_ms "$PRE_C" "$QC")"
echo
echo "  B が実際にパーティションを一つだけ開いたか:"
sql "EXPLAIN (COSTS OFF) $QB" | grep -E 'mt_part_|Subplans Removed|Append' | sed 's/^ */    /' | head -4
echo
echo "  解釈: 三つの戦略とも結局「日付インデックスでこのテナントの 6月の範囲」を読む。"
echo "        A は複合インデックスの先頭カラムが、B はプルーニングが、C はスキーマがテナントを選び出す。"
echo "        B・C の buffers が少し少ないのは、インデックスがテナントの分だけを収めていて小さいからである(A は 12倍大きいインデックスを使う)。"
echo "        ここで差が大きくないなら、**分離戦略は単一テナント検索の性能で選ぶものではない** — 下の③~⑥が分かれ目である。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② RLS のオーバーヘッド — ポリシーがインデックスを殺さないか ──"
# ポリシー条件 tenant_id = current_setting(...)::int は定数に畳まれず、実行時に評価される。
# それでもインデックスの先頭カラムとの等号なので、Index Cond に入るのが正常である。入るかを見る。
sql "$PRE_RLS EXPLAIN (COSTS OFF) $QA" | grep -E 'Index Cond|Filter' | sed 's/^ */    /' | head -3
A0=$(best_ms '' "$QA"); A1=$(best_ms "$PRE_RLS" "$QA")
printf "  RLS なし %s ms → RLS 適用 %s ms  (%sx)\n" "$A0" "$A1" "$(awk -v a="$A0" -v b="$A1" 'BEGIN{printf "%.2f", b/a}')"
echo
echo "  もっと重要なこと — **ポリシーは条件を書き忘れたクエリにも付く。** それが RLS の存在理由である:"
QA_NO="SELECT count(*) FROM mt_shared WHERE ss_sold_date_sk BETWEEN $D1 AND $D2"
sql "$PRE_RLS EXPLAIN (COSTS OFF) $QA_NO" | grep -E 'Index Cond|Filter|Scan' | sed 's/^ */    /' | head -3
echo "    ↑ tenant_id を書いていないのにポリシーが tenant_id 条件を入れ、そのため複合インデックスを使う。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ WHERE 漏れによる流出 — テナント条件を書き忘れた検索は何行を返すか ──"
MINE=$(sql "SELECT count(*) FROM mt_shared WHERE tenant_id=$T_ME")
ALL=$(sql "SELECT count(*) FROM mt_shared")
L_A=$(sql "SELECT count(*) FROM mt_shared")
L_R=$(sql "$PRE_RLS SELECT count(*) FROM mt_shared")
L_B=$(sql "SELECT count(*) FROM mt_part")
L_C=$(sql "$PRE_C SELECT count(*) FROM store_sales")
printf "  自分のテナント %s 行 / 全体 %s 行\n\n" "$MINE" "$ALL"
printf "  %-26s %12s   %s\n" "戦略" "返った行数" "判定"
printf "  %s\n" "-----------------------------------------------------------"
jd() { [ "$1" = "$MINE" ] && echo "分離されている" || echo "**流出 — 全テナント露出**"; }
printf "  %-26s %12s   %s\n" "A 共有テーブル"          "$L_A" "$(jd "$L_A")"
printf "  %-26s %12s   %s\n" "A + RLS"               "$L_R" "$(jd "$L_R")"
printf "  %-26s %12s   %s\n" "B パーティション"               "$L_B" "$(jd "$L_B")"
printf "  %-26s %12s   %s\n" "C スキーマ(search_path)"  "$L_C" "$(jd "$L_C")"
echo
echo "  解釈: **パーティションは分離ではない。** プルーニングは条件があるときだけ起き、条件がなければ"
echo "        全パーティションを走査する — 性能のための仕組みであってセキュリティの仕組みではない。"
echo "        分離をもたらすのは RLS(ポリシーが強制的に付く)とスキーマ(他テナントのテーブルが名前空間にない)だけである。"
echo "        ただし C も 'mt_t7.store_sales' のようにスキーマを明示すれば破られる — 権限(GRANT)まで分けて完成する。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 4; then
echo "── ④ テナント横断の集計 — 「全店舗の 6月売上上位」は戦略ごとに別のクエリになる ──"
XA="SELECT tenant_id, sum(ss_ext_sales_price) FROM mt_shared WHERE ss_sold_date_sk BETWEEN $D1 AND $D2 GROUP BY 1 ORDER BY 2 DESC"
XB="SELECT tenant_id, sum(ss_ext_sales_price) FROM mt_part   WHERE ss_sold_date_sk BETWEEN $D1 AND $D2 GROUP BY 1 ORDER BY 2 DESC"
XC=""; for t in $TENANTS; do
  [ -n "$XC" ] && XC="$XC UNION ALL "
  XC="$XC SELECT $t AS tenant_id, sum(ss_ext_sales_price) FROM mt_t$t.store_sales WHERE ss_sold_date_sk BETWEEN $D1 AND $D2"
done
XC="SELECT * FROM ($XC) u ORDER BY 2 DESC"
printf "  %-22s %8s %-16s %-36s %s\n" "戦略" "min(ms)" "buffers" "スキャン" "クエリ長"
printf "  %s\n" "----------------------------------------------------------------------------------------------------"
printf "  %-22s %8s %-16s %-36s %s文字\n" "A 共有テーブル"  "$(best_ms '' "$XA")" "$(bufs_of '' "$XA")" "$(scan_of '' "$XA" | cut -c1-36)" "${#XA}"
printf "  %-22s %8s %-16s %-36s %s文字\n" "B パーティション"       "$(best_ms '' "$XB")" "$(bufs_of '' "$XB")" "$(scan_of '' "$XB" | cut -c1-36)" "${#XB}"
printf "  %-22s %8s %-16s %-36s %s文字 (UNION ALL ×%s)\n" "C スキーマ" "$(best_ms '' "$XC")" "$(bufs_of '' "$XC")" "$(scan_of '' "$XC" | cut -c1-36)" "${#XC}" "$NT"
echo
echo "  A が一番遅い理由 — (tenant_id, 日付) の複合インデックスは**日付だけの条件では使えない**"
echo "  (先頭カラムが抜けると PostgreSQL 16 はインデックスをスキップしながら読むことができない)。だからフルスキャンになる。"
echo "  A に日付インデックスを**もう一つ**与えるとどうなるか:"
sql "CREATE INDEX mt_shared_date ON mt_shared (ss_sold_date_sk); ANALYZE mt_shared;" >/dev/null 2>&1
printf "    A + 日付インデックス        %8s %-16s %s\n" "$(best_ms '' "$XA")" "$(bufs_of '' "$XA")" "$(scan_of '' "$XA" | cut -c1-36)"
echo
echo "  その代償 — 戦略別の**インデックス総量** (同じ二つの問いをどちらも速くするのに要する量):"
printf "    A (複合 + 日付)   %s\n" "$(sql "SELECT pg_size_pretty(pg_indexes_size('mt_shared'))")"
printf "    B (パーティションローカル)   %s\n" "$(sql "SELECT pg_size_pretty(sum(pg_indexes_size(inhrelid))) FROM pg_inherits WHERE inhparent='mt_part'::regclass")"
printf "    C (スキーマ別)      %s\n" "$(sql "SELECT pg_size_pretty(sum(pg_indexes_size(c.oid))) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname LIKE 'mt_t%' AND c.relkind='r'")"
sql "DROP INDEX mt_shared_date" >/dev/null 2>&1
echo
echo "  解釈: プールモデルの「テナント先頭の複合インデックス」は単一テナント検索のためのものであり、テナントを"
echo "        横断する問いには**ないのと同じである。** 両方の問いに応えるにはインデックスが二つ必要になる。"
echo "        B・C は日付インデックス一つで両方の問いに応える — テナント軸は物理配置が代わりに担うからである。"
echo "        その代わり C はテナントが増えるたびにクエリが長くなり、新しいテナントを入れ忘れると静かに間違った答えが出る。"
echo "        「テナントを横断する問いをどれだけ頻繁に、誰が使うか」が C を選ぶかどうかを決める第一の基準である。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 5; then
echo "── ⑤ DDL のファンアウト — インデックスを一つ足すのに DDL 何回、何秒か ──"
t0=$(date +%s%N); sql "CREATE INDEX mt_shared_cust ON mt_shared (tenant_id, ss_customer_sk)" >/dev/null 2>&1; tA=$(( ($(date +%s%N)-t0)/1000000 ))
t0=$(date +%s%N); sql "CREATE INDEX mt_part_cust ON mt_part (ss_customer_sk)" >/dev/null 2>&1;             tB=$(( ($(date +%s%N)-t0)/1000000 ))
t0=$(date +%s%N); n=0
for t in $TENANTS; do sql "CREATE INDEX ON mt_t$t.store_sales (ss_customer_sk)" >/dev/null 2>&1; n=$((n+1)); done
tC=$(( ($(date +%s%N)-t0)/1000000 ))
printf "  %-22s %6s個 DDL  %7s ms\n" "A 共有テーブル" 1 "$tA"
printf "  %-22s %6s個 DDL  %7s ms   (パーティション %s個に自動伝播)\n" "B パーティション" 1 "$tB" "$NT"
printf "  %-22s %6s個 DDL  %7s ms   (接続 %s回を含む)\n" "C スキーマ" "$n" "$tC" "$n"
echo
echo "  解釈: 時間より**回数**を見るべきである。C はテナント数だけ繰り返す必要があり、一つでも"
echo "        漏れるとそのテナントだけが遅いまま残り、「断続的な」性能問題として現れる。"
echo "        B は親に一度作ればパーティションに自動伝播する — C の運用負担なしに C の物理分離が得られる。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 6; then
if ! command -v pgbench >/dev/null 2>&1; then
  echo "── ⑥ 騒がしい隣人 — pgbench がないのでスキップする ──"; echo
else
echo "── ⑥ 騒がしい隣人 — 隣のテナントの負荷が自分の検索をどれだけ遅らせるか (測定 8秒ずつ) ──"
SD="${TMPDIR:-/tmp}/mt-tenant-$$"; mkdir -p "$SD"
# 被害者: 自分のテナントの狭い検索(1か月)、1セッション。  隣人: 2セッションが休みなく回す。
cat > "$SD/v_a.sql" <<EOF
SELECT sum(ss_ext_sales_price) FROM mt_shared WHERE tenant_id=$T_ME AND ss_sold_date_sk BETWEEN $D1 AND $D2;
EOF
cat > "$SD/v_b.sql" <<EOF
SELECT sum(ss_ext_sales_price) FROM mt_part WHERE tenant_id=$T_ME AND ss_sold_date_sk BETWEEN $D1 AND $D2;
EOF
cat > "$SD/v_c.sql" <<EOF
SET search_path = mt_t$T_ME;
SELECT sum(ss_ext_sales_price) FROM store_sales WHERE ss_sold_date_sk BETWEEN $D1 AND $D2;
EOF
# ⑥-1 隣人: 自テナントの**全体**を集計する — 論理的には同じ仕事、物理的には戦略ごとに違う仕事
cat > "$SD/n_a.sql" <<EOF
SELECT count(*), sum(ss_net_profit) FROM mt_shared WHERE tenant_id=$T_OTHER;
EOF
cat > "$SD/n_b.sql" <<EOF
SELECT count(*), sum(ss_net_profit) FROM mt_part WHERE tenant_id=$T_OTHER;
EOF
cat > "$SD/n_c.sql" <<EOF
SET search_path = mt_t$T_OTHER;
SELECT count(*), sum(ss_net_profit) FROM store_sales;
EOF
# ⑥-2 隣人: テナントデータにまったく触れない純粋な CPU 負荷 — 戦略に関係なく**同じ**負荷。
# i*i で書いたら int4 を溢れて pgbench が静かに死に(exit 2)、「隣人同時」列が隣人なしで
# 測定され「減少なし」という偽の結果が一度出た。bigint に上げる。
# セッション数は CPU 数と同じに — コアが余ると競合が起きず何も見えない。
NCPU=$(nproc 2>/dev/null || echo 4)
cat > "$SD/n_cpu.sql" <<EOF
SELECT sum(i::bigint * i) FROM generate_series(1, 2000000) i;
EOF
bench() {  # $1 = スクリプト, $2 = clients → "tps lat_avg"
  PGBENCH -n -c "$2" -T 8 -f "$(pg_stage "$1")" tpcds 2>/dev/null \
    | awk '/^tps/{t=$3} /latency average/{l=$4} END{printf "%s %s", t, l}'
}
noisy() {  # $1 = ラベル, $2 = 被害者スクリプト, $3 = 隣人スクリプト, $4 = 隣人セッション数
  local t1 l1 t2 l2
  read -r t1 l1 <<<"$(bench "$2" 1)"
  # 空の値をそのまま表に入れない — なぜ空なのか分からない 0 が一番悪い。
  [ -n "$t1" ] || { echo "    [中断] pgbench が結果を出さなかった ($2, 経路 $PG_VIA)。"; return 1; }
  ( PGBENCH -n -c "$4" -T 9 -f "$(pg_stage "$3")" tpcds >/dev/null 2>&1
    [ $? -ne 0 ] && echo "    [警告] 隣人の pgbench が異常終了した — 「隣人同時」列を信じないこと" ) &
  sleep 0.5
  read -r t2 l2 <<<"$(bench "$2" 1)"
  wait
  printf "  %-14s %8.0f / %-6s %8.0f / %-6s %sx\n" "$1" "$t1" "$l1" "$t2" "$l2" "$(awk -v a="$t1" -v b="$t2" 'BEGIN{printf "%.2f", a/b}')"
}

echo "  ⑥-1 隣人が**自テナント全体を集計**するとき (論理的には同じ仕事)"
echo "      まずその隣人の検索自体が戦略ごとにどれだけ重いか — ページ数と**プロセス数**:"
nb() {  # $1 = クエリ → "buffers / ワーカー数 / スキャン"
  local o; o=$(sql "EXPLAIN (ANALYZE, BUFFERS) $1")
  printf "%-22s ワーカー %s個   %s" "$(echo "$o" | awk '/Buffers: shared/{h=0;r=0; if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4); if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5); printf "hit=%d read=%d", h, r; exit}')" \
    "$(w=$(echo "$o" | grep -oE 'Workers Launched: [0-9]+' | grep -oE '[0-9]+' | head -1); echo "${w:-0}")" \
    "$(echo "$o" | grep -oE '(Parallel )?(Seq Scan|Bitmap Heap Scan|Index Scan) on [a-z_0-9.]+' | head -1)"
}
printf "        %-4s %s\n" "A" "$(nb "SELECT count(*), sum(ss_net_profit) FROM mt_shared WHERE tenant_id=$T_OTHER")"
printf "        %-4s %s\n" "B" "$(nb "SELECT count(*), sum(ss_net_profit) FROM mt_part WHERE tenant_id=$T_OTHER")"
printf "        %-4s %s\n" "C" "$(nb "SELECT count(*), sum(ss_net_profit) FROM mt_t$T_OTHER.store_sales")"
printf "        A でテナント %s の行がまたがっているヒープページ: %s\n" "$T_OTHER" \
  "$(sql "SELECT count(DISTINCT (ctid::text::point)[0])||' / '||(SELECT relpages FROM pg_class WHERE relname='mt_shared') FROM mt_shared WHERE tenant_id=$T_OTHER")"
echo
printf "  %-14s %-17s %-17s %s\n" "戦略" "単独 (tps/ms)" "隣人同時 (tps/ms)" "被害者のスループット減少"
printf "  %s\n" "------------------------------------------------------------------------"
noisy "A 共有"   "$SD/v_a.sql" "$SD/n_a.sql" 2
noisy "B パーティション" "$SD/v_b.sql" "$SD/n_b.sql" 2
noisy "C スキーマ" "$SD/v_c.sql" "$SD/n_c.sql" 2
echo
echo "  ⑥-2 隣人が**純粋な CPU 負荷**(テナントデータに触れない)を ${NCPU}セッション(=CPU 数)で回すとき — 戦略に関係なく同じ負荷"
printf "  %-14s %-17s %-17s %s\n" "戦略" "単独 (tps/ms)" "隣人同時 (tps/ms)" "被害者のスループット減少"
printf "  %s\n" "------------------------------------------------------------------------"
noisy "A 共有"   "$SD/v_a.sql" "$SD/n_cpu.sql" "$NCPU"
noisy "C スキーマ" "$SD/v_c.sql" "$SD/n_cpu.sql" "$NCPU"
rm -rf "$SD"
echo
echo "  解釈: 二つの表を一緒に読む必要がある。"
echo "   · ⑥-2 — 隣人が CPU を使い切ると A も C も遅くなる。両者の減少幅の差は実行間のばらつきの範囲内である"
echo "     (二回測って一回は A が、一回は C が大きかった)。同じインスタンス内ではどの戦略も CPU を"
echo "     分け合うことを防げない — 分離は名前空間の分離であって、リソースの分離ではない。"
echo "     リソースの分離はインスタンスを分けて(D)初めて得られる。"
echo "   · ⑥-1 — 同じ「自テナント全体の集計」なのに、被害者が受ける影響の程度が戦略ごとに違う。上の表の"
echo "     ページ数とワーカー数が理由である:"
echo "       A: そのテナントの行がヒープ全体に散らばっていて、**10倍のページ**を複数のワーカーが走査する。"
echo "       B: ページは C と同じだが**並列計画**を得てワーカーを起動する — プロセスがもう一つ CPU を使う。"
echo "          (同じサイズの C は直列である。パーティションの性質ではなく、コストモデルが閾値付近で分かれたのであり、"
echo "           どちらが並列を得るかは機器・設定次第の値である — この結果を規則として持ち出さないこと。)"
echo "       C: ページも少なくワーカーもいない。だから被害者はほとんど感じない。"
echo "   → 騒がしい隣人の大きさは「隣人が何をするか」ではなく、**隣人がページ何枚をプロセスいくつで"
echo "     触るか**で決まる。プールモデル(A)の本当の問題は CPU ではなく散らばりである — テナント単位の"
echo "     バッチが多いなら tenant_id で CLUSTER するか B に移る(§T-2 のクラスタリング実験と同じ原理)。"
echo
fi
fi

# ══════════════════════════════════════════════════════════════════════
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — 実験オブジェクトを残しておく: mt_shared / mt_part / スキーマ mt_t* / ロール mt_app"
  echo "  削除するには: psql -d tpcds -c 'DROP TABLE mt_shared, mt_part CASCADE;' の後スキーマ・ロールを削除"
else
  teardown
  LEFT=$(sql "SELECT count(*) FROM pg_class WHERE relname LIKE 'mt\\_%'")
  echo "  実験オブジェクトをすべて削除した (store_sales の元データには触れていない)。残りの mt_* オブジェクト: ${LEFT}個"
fi
