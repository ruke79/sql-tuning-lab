#!/usr/bin/env bash
# §T-7 実習 (TPC-DS 版) — 複雑な SQL の三つの罠を**実際に踏んでみる。**
#
# Dan Tow 7章が扱うのは「遅いクエリ」ではなく**間違ったクエリ**である。
# 三つとも構文エラーはなく、三つとも何の警告もなく静かに異なる答えを返すか、無駄をする。
#
#   ① 外部結合のフィルタ位置 : ON → WHERE に移すと LEFT JOIN が INNER JOIN になる
#   ② NOT IN の NULL の罠      : NULL 1件が答えをすべて消す + Anti Join を使えない
#   ③ UNION vs UNION ALL       : 重複がないのに重複除去をさせる
#
# tpch 版(§T-7 ドキュメントの SQL)との違い: スタースキーマではファクトが大きくディメンションが小さいので、
# ②の計画差(hashed SubPlan vs Anti Join)がはるかに大きく開く。
#
# 使い方:
#   ./t7-complex-sql.sh          # 既定 3回測定
#   ./t7-complex-sql.sh 5
#   ONLY=2 ./t7-complex-sql.sh      # ②だけ実行 (節同士は独立している)
#   ONLY=13 ./t7-complex-sql.sh 1   # ①③だけ、反復 1回
#   WORK_MEM=512MB ./t7-complex-sql.sh   # work_mem を低めに設定 (既定 4096MB)
#   DIAG=1 ./t7-complex-sql.sh           # 規模診断のみ (測定なしで work_mem の適正値を確認)
#
# 並列で回して速くしたくなるかもしれないが — してはならない。節を同時に実行すると
# 互いに CPU・バッファを奪い合い、**測定値そのものが汚染される**(§T-0 原則 ⑥ 系)。
# 速くしたいなら並列ではなく、ONLY で範囲を絞るか REPEAT を下げる。
#
# 前提条件: tpcds schema → load → index (§0-4)
set -uo pipefail

REPEAT="${1:-3}"
ONLY="${ONLY:-123}"        # 例: ONLY=2 ./t7-complex-sql.sh  → ②だけ実行
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }

# work_mem — ②の NOT IN ハッシュと③の HashAggregate がディスクに溢れないようにする。
# サーバーの既定値を変える代わりに、**このスクリプトが開くセッションにだけ**設定する(PGOPTIONS)。
# 他の実習の測定条件に触れないためである。
#
# 注意 1: work_mem はセッションごとではなく、**演算ノードごと、そして並列ワーカーごと**に付く。
# ソート・ハッシュノードが複数ある計画をワーカー 4つで回すと、この値の数倍を確保しうる。
# ファクトが大きく RAM の少ない機器では低めに設定する必要がある:  WORK_MEM=512MB ./t7-complex-sql.sh
#
# 注意 2: **200万行では**上げても何も起きない。③の HashAggregate が
# 64MB でも 4GB でも同じく Batches: 1 / Memory Usage: 28689kB で終わるからである。
# しかしそれはこの規模に限った話で、**少し大きくなるだけで急激に重要になる。**
#
# work_mem を下げていき、溢れる地点を実測した(200万行、同じ③のクエリ):
#   64MB → Batches: 1   Memory Usage: 28689kB              347 ms
#   32MB → Batches: 1   Memory Usage: 26641kB              321 ms
#   16MB → Batches: 1   Memory Usage: 25617kB              322 ms
#    8MB → Batches: 5   Memory Usage: 20529kB  Disk 7072kB 511 ms   ← 溢れ始める
#    4MB → HashAggregate を諦めて Sort+Unique(external merge)に計画が変わる  375 ms
#
# つまり③はファクト 200万行あたり約 28.7MB を使う。既定値 64MB を超える地点は約 457万行である。
#
# 注意 3: **しかし本当に危険なのは③ではなく②である。** ③の溢れは 2倍ほど遅くなる程度だが、
# ②は work_mem が足りないと**計画そのものが崩れる。**
#   work_mem ≥ 32MB → `hashed SubPlan`  : ハッシュを一度作って終わり    (2M行で約 1秒)
#   work_mem ≤ 30MB → `SubPlan`         : **外側の行ごとに再実行**  (2M行で 180秒超)
# ディスクに流すのではなく再実行なので、コストが掛け算で跳ね上がる。実測の分岐点は
# サブクエリの**推定行数**基準で約**17バイト/行**である(2,000,091行で 30MB 不足 / 32MB 十分)。
#
#   必要な work_mem ≈ ファクトの推定行数 × 17B
#     200万行    →   32MB   (既定 64MB で十分)
#     2,880万行  →  490MB   ← 既定 64MB では 7.6倍不足 → SubPlan に崩壊
#     2.88億行   →  4.9GB   ← **4096MB でも足りない。6GB 以上に設定すること**
#
# 実際に 2,880万行でこのスクリプトが数時間かかっていたものが、4GB に上げると数分で終わった。
# 上の表がその理由である — 4GB が 490MB の要求を超えて hashed SubPlan を取り戻したのである。
# 規模を変えたなら、まず `DIAG=1 ./t7-complex-sql.sh` で確認すること。
WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"

PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

if command -v psql >/dev/null 2>&1; then
  sql() { PGPASSWORD=tuner psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpcds -X -q -tAc "$1"; }
else
  sql() { docker exec -e PGPASSWORD=tuner -e PGOPTIONS="$PGOPTIONS" "$CONTAINER" psql -U tuner -d tpcds -X -q -tAc "$1"; }
fi

if ! sql "SELECT 1 FROM store_sales LIMIT 1" >/dev/null 2>&1; then
  echo "  store_sales がありません。§0-4 の tpcds 準備コマンドを先に実行してください。"
  exit 1
fi

ms_of() { echo "$1" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+'; }

# best_ms は実行時間と**結果行数を一緒に**得る。
# 行数を別途 SELECT count(*) で測ると同じスキャンをもう一度回すことになるが、
# EXPLAIN (ANALYZE) の最上位ノードの actual rows が既にその値である。
# (③ではこの重複が full scan 4回だった — 測定と無関係な純粋な無駄だった。)
#
# 注意: グローバル変数に入れて返してはならない。呼び出し側が $(best_ms ...) なので**サブシェル**で
# 実行され、代入が親に残らない(実際にそう作ったら行数が空欄で出た)。
# そこで「時間|行数」の 1行で返し、呼び出し側で切り分ける。
best_ms2() {
  local Q="$1" b="" v out rows
  sql "EXPLAIN (ANALYZE) $Q" >/dev/null 2>&1          # ウォームアップ
  for _ in $(seq "$REPEAT"); do
    out=$(sql "EXPLAIN (ANALYZE) $Q")
    v=$(ms_of "$out")
    [ -z "$b" ] && b="$v" || b=$(awk -v a="$b" -v c="$v" 'BEGIN{print (c+0<a+0)?c:a}')
  done
  # 最上位ノードの actual rows = 結果行数
  rows=$(echo "$out" | grep -oE 'rows=[0-9]+ loops=' | head -1 | grep -oE '[0-9]+')
  echo "${b}|${rows}"
}
best_ms() { best_ms2 "$1" | cut -d'|' -f1; }
node_of() { sql "EXPLAIN (COSTS OFF) $1" | grep -oE '(Parallel )?(Hash|Nested Loop|Merge) (Right |Left |Anti |Right Anti )?(Join|Anti Join)?' | head -1; }

echo "§T-7 複雑な SQL の罠 — TPC-DS"

# ── 規模診断モード (DIAG=1) ───────────────────────────────────────────
# 「今溢れているか、10倍にしたら溢れるか」に**推定ではなく実測で**答える。
#
# なぜ必要か: work_mem をいくらに設定すべきかはファクトの行数だけでは決められない。
# ③が走査するのはファクト全体ではなく**店舗 2つの分**であり、その比率がデータ生成器によって
# 異なるからである — このプロジェクトの生成器は store を 12個に固定するが(2つ = 約 17%)、
# 公式 dsdgen はスケールとともに store も増やす(SF10 = 102個 → 2つ = 約 2%)。
# 同じファクト行数でもハッシュサイズが 8倍以上違う。だから測ってみる必要がある。
if [ "${DIAG:-0}" = "1" ]; then
  NST=$(sql "SELECT count(*) FROM store")
  NSS=$(sql "SELECT count(*) FROM store_sales")
  N12=$(sql "SELECT count(*) FROM store_sales WHERE ss_store_sk IN (1,2)")
  PCT=$(sql "SELECT round(100.0*$N12/$NSS,2)")
  echo "── 規模診断 ──"
  printf "  store_sales %s 行 / store %s 個\n" "$NSS" "$NST"
  printf "  ③ が走査する 2つの店舗 = %s 行 (%s%%)\n" "$N12" "$PCT"
  printf "  現在の work_mem = %s\n\n" "$(sql "SHOW work_mem")"

  # 三つの節の重いクエリをそれぞれ一度ずつ回し、**どこが溢れるか**を突き止める。
  # 'temp read=/written=' はノードの種類を問わないディスク溢れの指標である
  # (HashAggregate は Disk Usage も一緒に出すが、hashed SubPlan は出さない)。
  NI_DIAG="SELECT count(*) FROM customer c
           WHERE c.c_customer_sk NOT IN (SELECT ss_customer_sk FROM store_sales)"

  # ── 最も重要な点検: ②が hashed SubPlan を得たか ──────────────
  # これは「ディスクに流れた」(遅くなる)とは**次元の異なる問題**である。
  # work_mem が足りないと PostgreSQL は hashed SubPlan を**完全に諦め**、
  # 普通の SubPlan に落ちる = 外側の行ごとにサブクエリを再実行する。
  # ハッシュをディスクに流すのではなく**再実行**なので、コストが掛け算で跳ね上がる。
  # 200万行でも 1秒 → 180秒超だった。ファクトが大きくなると時間単位になる。
  SP=$(sql "EXPLAIN $NI_DIAG" | grep -oE '(hashed SubPlan|SubPlan)' | head -1)
  echo "  ② NOT IN のサブプランの形: ${SP:-?}"
  if [ "$SP" = "hashed SubPlan" ]; then
    echo "    ✓ ハッシュで一度に処理する (正常)"
  else
    echo "    ✗ **普通の SubPlan である — 外側の行ごとに再実行する。**"
    echo "      work_mem が足りず hashed を諦めたのである。上げれば即座に解決する。"
  fi
  # 必要量 = サブクエリの**推定行数** × 約 17バイト (2,000,091行で 30MB 不足 / 32MB 十分を実測)
  ERows=$(sql "EXPLAIN SELECT ss_customer_sk FROM store_sales" | grep -oE 'rows=[0-9]+' | head -1 | grep -oE '[0-9]+')
  sql "SELECT '    必要な work_mem ≈ '||pg_size_pretty((${ERows:-0}::bigint*17))||
              '  (推定行数 '||${ERows:-0}||' × 17B)   10倍の規模なら ≈ '||
              pg_size_pretty((${ERows:-0}::bigint*170))"
  echo

  echo "  節ごとのディスク溢れ点検 (temp = work_mem を超えてディスクに流した量):"
  diag_one() {  # $1 = ラベル, $2 = クエリ
    local o t s
    o=$(sql "EXPLAIN (ANALYZE, BUFFERS) $2")
    t=$(echo "$o" | grep -oE 'temp read=[0-9]+ written=[0-9]+' | head -1)
    s=$(echo "$o" | grep -oE 'Execution Time: [0-9.]+' | grep -oE '[0-9.]+')
    printf "    %-26s %10s ms   %s\n" "$1" "$s" "${t:-temp なし (溢れていない)}"
  }
  diag_one "① 外部結合" \
    "SELECT count(*) FROM customer c LEFT JOIN store_sales s
       ON c.c_customer_sk = s.ss_customer_sk AND s.ss_net_profit > 0"
  diag_one "② NOT IN" \
    "SELECT count(*) FROM customer c
      WHERE c.c_customer_sk NOT IN (SELECT ss_customer_sk FROM store_sales)"
  diag_one "③ UNION (互いに素)" \
    "SELECT ss_item_sk, ss_ticket_number FROM store_sales WHERE ss_store_sk=1
     UNION SELECT ss_item_sk, ss_ticket_number FROM store_sales WHERE ss_store_sk=2"
  echo

  DQ="SELECT ss_item_sk, ss_ticket_number FROM store_sales WHERE ss_store_sk=1
      UNION SELECT ss_item_sk, ss_ticket_number FROM store_sales WHERE ss_store_sk=2"
  DOUT=$(sql "EXPLAIN (ANALYZE) $DQ")
  ST=$(echo "$DOUT" | grep -oE 'Batches: [0-9]+  Memory Usage: [0-9]+kB( +Disk Usage: [0-9]+kB)?' | head -1)
  KB=$(echo "$ST" | grep -oE 'Memory Usage: [0-9]+' | grep -oE '[0-9]+')
  BAT=$(echo "$ST" | grep -oE 'Batches: [0-9]+' | grep -oE '[0-9]+')
  echo "  ③ の重複除去ノードの詳細:"
  echo "    ${ST:-(HashAggregate ではなく Sort+Unique で計画が立った — 既に溢れたという意味)}"
  if [ -n "$KB" ]; then
    # このノードが実際に処理した行あたりのコストだけで外挿する。ファクトの行数ではなく
    # **このノードを通過した行数**を基準にしてこそ、store 数の変化に騙されない。
    echo
    echo "  10倍の規模の予測 (store 数がそのままの場合):"
    sql "SELECT '    必要メモリ ≈ '||pg_size_pretty(($KB*10)::bigint*1024)||
                '   → 現在の work_mem で '||
                CASE WHEN ($KB*10)::bigint*1024 < pg_size_bytes(current_setting('work_mem'))
                     THEN '十分' ELSE '不足 (上げる必要がある)' END"
    echo "    ※ store 数も一緒に増えると(公式 dsdgen)、この値はその分小さくなる。"
    echo "       スケールを変えた後は DIAG=1 で測り直すのが正確である。"
    [ "${BAT:-1}" -gt 1 ] && echo "    ※ 今すでに Batches>1 である — 現在の規模で既に溢れている。"
  fi
  echo
  echo "  (測定はスキップする。本実習は DIAG なしで実行すること)"
  exit 0
fi

# ── 規模の警告 ────────────────────────────────────────────────────────
# ②の NOT IN は ss_customer_sk 全量でハッシュを作る。それがこの実習の要点だが
# (だから遅いというのが結論である)、ファクトが大きくなると work_mem を超えてディスクに流れ、
# 実行時間が行数より急激に増える。測る前に規模を知らせる。
NROWS=$(sql "SELECT count(*) FROM store_sales" | tr -d ' ')
WMEM=$(sql "SHOW work_mem" | tr -d ' ')
printf "store_sales %s 行 / work_mem %s (このセッションのみ) / 条件ごとに %s回測定\n" "$NROWS" "$WMEM" "$REPEAT"
# 文字列で比較してはならない — SHOW は '4GB' に正規化して返すので '4096MB' と一致しない。
# バイトに換算して比較する。
if [ "$(sql "SELECT pg_size_bytes(current_setting('work_mem')) = pg_size_bytes('$WORK_MEM')")" != "t" ]; then
  printf "  [警告] work_mem が要求した %s に設定されていない(実際 %s)。PGOPTIONS がサーバーに渡ったか確認すること。\n" \
         "$WORK_MEM" "$WMEM"
fi
if [ "${NROWS:-0}" -gt 20000000 ]; then
  cat <<WARN

  [規模の警告] store_sales が 2千万行を超えている。
  ②の NOT IN は ss_customer_sk **全量**でハッシュを作る — この実習の要点が
  「NOT IN は Anti Join にならないので遅い」なので、そのコストを実際に払う必要がある。
  ただしハッシュが work_mem(${WMEM}) を超えるとディスクに流れ、**行数より急激に**遅くなる。
  このスクリプトは②を $((REPEAT + 1))回(ウォームアップ 1 + 測定 ${REPEAT})回す。

  work_mem はこのスクリプトが既に ${WMEM} に設定してある(PGOPTIONS、このセッションのみ)。
  それでも溢れるなら EXPLAIN に 'Batches: N(N>1)' や 'Disk' が出る — そのときさらに上げる。

  推奨:
    ./t7-complex-sql.sh 1                 # 反復を 1回に (合計 2回実行)
    ONLY=2 ./t7-complex-sql.sh 1          # 遅い節だけ別に
    WORK_MEM=512MB ./t7-complex-sql.sh    # RAM が足りない機器なら下げる
  ③の UNION も二つの店舗の行をすべて集めて重複除去するので、同じ性質を持つ。
  ①と NULL 注入の実験は規模とほぼ無関係である(下記参照)。

WARN
fi
echo

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① 外部結合のフィルタ位置: ON 句 vs WHERE 句 ──"
echo "   \"売上があれば利益が出たものだけ、なければないまま\" を意味する問いである。"
echo

A="SELECT count(*) FROM customer c
     LEFT JOIN store_sales s ON c.c_customer_sk = s.ss_customer_sk AND s.ss_net_profit > 0"
B="SELECT count(*) FROM customer c
     LEFT JOIN store_sales s ON c.c_customer_sk = s.ss_customer_sk
    WHERE s.ss_net_profit > 0"

RA=$(sql "$A"); RB=$(sql "$B")
printf "  (a) フィルタが ON 句   結果 %10s 行   計画: %s\n" "$RA" "$(node_of "$A")"
printf "  (b) フィルタが WHERE   結果 %10s 行   計画: %s\n" "$RB" "$(node_of "$B")"
LOST=$(awk -v a="$RA" -v b="$RB" 'BEGIN{print a-b}')
echo
echo "  差 ${LOST} 行 — これだけの顧客が結果から静かに消えた。"
echo "  誰が消えたかを直接見る:"
sql "SELECT '  · 売上自体がない顧客: '||count(*) FROM customer c
     WHERE NOT EXISTS (SELECT 1 FROM store_sales s WHERE s.ss_customer_sk=c.c_customer_sk)"
sql "SELECT '  · 売上はあるがすべて利益 <= 0 の顧客: '||count(*) FROM customer c
     WHERE EXISTS (SELECT 1 FROM store_sales s WHERE s.ss_customer_sk=c.c_customer_sk)
       AND NOT EXISTS (SELECT 1 FROM store_sales s WHERE s.ss_customer_sk=c.c_customer_sk AND s.ss_net_profit>0)"
echo
echo "  核心は時間ではなく**計画ノードの名前**である:"
echo "    (a) Hash Right Join  ← 外部結合が保たれている"
echo "    (b) Hash Join        ← 内部結合に変質した"
echo "  WHERE 句の s.ss_net_profit > 0 は NULL で埋められた行をすべて脱落させる。"
echo "  オプティマイザはそれを知っていて、外部結合そのものを内部結合に戻す(join strength reduction)。"
echo "  → エラーも警告もない。行数を数えてみなければ永遠に気づかない。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② NOT IN vs NOT EXISTS ──"
echo

NI="SELECT count(*) FROM customer c WHERE c.c_customer_sk NOT IN (SELECT ss_customer_sk FROM store_sales)"
NE="SELECT count(*) FROM customer c WHERE NOT EXISTS (SELECT 1 FROM store_sales s WHERE s.ss_customer_sk = c.c_customer_sk)"

PNI=$(sql "EXPLAIN (COSTS OFF) $NI" | grep -oE '(hashed SubPlan|Anti Join|SubPlan)' | head -1)
PNE=$(sql "EXPLAIN (COSTS OFF) $NE" | grep -oE '(Nested Loop Anti Join|Hash Anti Join|Merge Anti Join)' | head -1)
TNI=$(best_ms "$NI"); TNE=$(best_ms "$NE")
printf "  %-14s %-26s %10s ms\n" "NOT IN"     "${PNI:-?}" "$TNI"
printf "  %-14s %-26s %10s ms\n" "NOT EXISTS" "${PNE:-?}" "$TNE"
printf "  → %sx の差\n" "$(awk -v a="$TNE" -v b="$TNI" 'BEGIN{printf "%.1f", b/a}')"
echo
echo "  NOT IN は Anti Join に変換できない。理由は性能ではなく**意味論**である:"
echo "  サブクエリに NULL が 1件でもあれば、NOT IN は全体を UNKNOWN にしなければならない。"
echo "  オプティマイザはカラムが nullable である以上その可能性を排除できず、安全な(遅い)道を選ぶ。"
echo
echo "  本当にそうか、NULL を 1件入れてみる:"
# DISTINCT で抜き出す。NOT IN はサブクエリを**集合**として見るので重複を消しても答えは同じで
# (三つの結果が全量コピーと一致することを確認した)、サイズはファクトの行数ではなく
# 顧客数で抑えられる — 200万行で 70MB → 2.5MB、2億行なら 7GB を使わずに済む。
sql "SET client_min_messages=warning;
     DROP TABLE IF EXISTS ss_probe;
     CREATE TABLE ss_probe AS SELECT DISTINCT ss_customer_sk FROM store_sales;" >/dev/null 2>&1
NPROBE=$(sql "SELECT count(*) FROM ss_probe")
N0=$(sql "SELECT count(*) FROM customer c WHERE c.c_customer_sk NOT IN (SELECT ss_customer_sk FROM ss_probe)")
sql "INSERT INTO ss_probe VALUES (NULL)" >/dev/null 2>&1
N1=$(sql "SELECT count(*) FROM customer c WHERE c.c_customer_sk NOT IN (SELECT ss_customer_sk FROM ss_probe)")
N2=$(sql "SELECT count(*) FROM customer c WHERE NOT EXISTS (SELECT 1 FROM ss_probe p WHERE p.ss_customer_sk = c.c_customer_sk)")
sql "SET client_min_messages=warning; DROP TABLE IF EXISTS ss_probe;" >/dev/null 2>&1
printf "    NULL 0件  NOT IN     → %s 行\n" "$N0"
printf "    NULL 1件  NOT IN     → %s 行   ← %s個の値のうちたった 1件の NULL が答えを消した\n" "$N1" "$NPROBE"
printf "    NULL 1件  NOT EXISTS → %s 行   ← 影響なし\n" "$N2"
echo
echo "  → NOT IN は遅いことが問題なのではなく、**間違いうること**が問題である。"
echo "     遅いのはそのリスクを引き受けるために払う代償にすぎない。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ UNION vs UNION ALL ──"
echo
echo "   (ア) 二つが重なる場合 — 答えが違うので置き換えてはならない"
O1="SELECT ss_customer_sk FROM store_sales WHERE ss_store_sk=1"
O2="SELECT ss_customer_sk FROM store_sales WHERE ss_store_sk=2"
R=$(best_ms2 "$O1 UNION $O2");     TUO=${R%|*}; UO=${R#*|}
R=$(best_ms2 "$O1 UNION ALL $O2"); TAO=${R%|*}; AO=${R#*|}
printf "     UNION     %10s 行  %9s ms\n" "$UO" "$TUO"
printf "     UNION ALL %10s 行  %9s ms   ← 行数が違う\n" "$AO" "$TAO"
echo
echo "   (イ) 二つが重ならない場合 — 答えは同じなのに重複除去だけをする"
D1="SELECT ss_item_sk, ss_ticket_number FROM store_sales WHERE ss_store_sk=1"
D2="SELECT ss_item_sk, ss_ticket_number FROM store_sales WHERE ss_store_sk=2"
R=$(best_ms2 "$D1 UNION $D2");     TUD=${R%|*}; UD=${R#*|}
R=$(best_ms2 "$D1 UNION ALL $D2"); TAD=${R%|*}; AD=${R#*|}
printf "     UNION     %10s 行  %9s ms   (%s)\n" "$UD" "$TUD" "$(sql "EXPLAIN (COSTS OFF) $D1 UNION $D2" | head -1 | sed 's/^ *//')"
printf "     UNION ALL %10s 行  %9s ms   (%s)\n" "$AD" "$TAD" "$(sql "EXPLAIN (COSTS OFF) $D1 UNION ALL $D2" | head -1 | sed 's/^ *//')"
if [ "$UD" = "$AD" ]; then
  printf "     → 行数は同一。重複除去は純粋な無駄であり、その値が %sx である。\n" \
         "$(awk -v a="$TAD" -v b="$TUD" 'BEGIN{printf "%.2f", b/a}')"
fi
echo
echo "  解釈:"
echo "    UNION → UNION ALL は**無条件に行う置換ではない。** (ア)では答えが変わる。"
echo "    使える条件は「分岐同士が互いに素であることを人が知っているとき」だけであり、"
echo "    オプティマイザはそれを知る方法がないので、(イ)でも律儀に HashAggregate を回す。"
echo "    Millsap 12章の 6.5時間 → 10.9秒の事例がまさに(イ)の類型である —"
echo "    分岐が互いに素であることを開発者だけが知っており、DB は毎回全体をソートしていた。"
echo
fi
echo "後片付け: このスクリプトは一時テーブル(ss_probe)を作り、自ら削除する。残るものはない。"
