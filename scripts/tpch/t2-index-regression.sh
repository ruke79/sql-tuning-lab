#!/usr/bin/env bash
# §T-2 / §T-4 拡張: **インデックスを作ったら遅くなった2つのクエリ**を解剖する。
#
# SF=10(lineitem 6,000万) で `index` コマンドの前後を比較したら、2つが逆転した:
#   q06  1,077ms → 2,477ms  (2.3倍悪化)
#   q13 11,489ms → 27,865ms (2.4倍悪化)
# 残りは同じか良くなった(q09 13倍、q05 1.8倍、q18 1.7倍改善)。
#
# 「インデックスを作れば速くなる」が崩れる仕方が**2つとも違う。** それがこの実習のテーマである。
#
#   ① q06 — 選択度が転換点の向こう側なのに、オプティマイザがインデックスを選んだ。
#            さらにビットマップが work_mem を超えて **lossy** に落ち、再検査が爆増した。
#            → 分岐が2つある: 「インデックスを使うな」 vs 「インデックスを正しく使わせろ」。
#              両者は別の処方なので、**両方測って**初めてどちらかがわかる。
#   ② q13 — インデックスが結合方式を Hash → Merge に差し替えた。
#            ソートをタダで得る代わりに orders の 99% を**インデックス順に**読む。
#            buffers が 30万 → 1,500万(48倍)。規模を大きくするほど悪くなる。
#   ③ なぜそこなのか — 選択度とアクセス量を直接計算して表と照合する。
#
# **この実習は規模がないと再現しない。** SF=0.5 では lossy ビットマップも 1,500万 buffers も
# 出ない。そこでスクリプトは時間だけでなく**判定に使った指標**(lossy ブロック数、
# 再検査行数、buffers、計画の形)も一緒に出力する — 自分の環境がどの区間かわかるように。
#
# 使い方:
#   ./t2-index-regression.sh              # 全部 (SF=0.5 で約1分、SF=10 は数分)
#   ONLY=1 ./t2-index-regression.sh       # q06 のみ
#   ROUNDS=5 ./t2-index-regression.sh     # 繰り返し回数(デフォルト 3、最小値を使う)
#   DROP=1 ./t2-index-regression.sh       # ②で idx_orders_custkey を実際に消してから作り直す
#                                         #   (SF=10 だと再作成に数十秒かかる)
#
# 前提条件: tpch のロード + **index コマンドまで**完了。インデックスがなければこの実習は成り立たない。
set -uo pipefail

ROUNDS="${ROUNDS:-3}"
ONLY="${ONLY:-123}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
export PGPASSWORD="${PGPASSWORD:-tuner}"
PGUSER_="${PGUSER:-tuner}"
DB=tpch

want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
# クライアントはホストにある場合も、コンテナ内にしかない場合もある。ないのを放置すると
# psql 呼び出しがすべて空値を返し、その空値が**別の診断にすり替わる** —
# 実際に "psql: command not found" の後に「lineitem にインデックスがありません」が出て、
# ユーザーが正常な DB に index を再実行した。そこでここで分岐させておき、
# 下の pg_precheck が「クライアントなし」「接続不可」「インデックスなし」を区別して伝える。
CONTAINER="${CONTAINER:-tuninglab-postgres}"
if command -v psql >/dev/null 2>&1; then
  PG_VIA=host
else
  PG_VIA=docker
fi
if [ "$PG_VIA" = host ]; then
  q()  { psql -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" -d "$DB" -X -q -tAc "$1" 2>&1; }
  PGBENCH(){ pgbench -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" "$@"; }
else
  q()  { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" psql -U "$PGUSER_" -d "$DB" -X -q -tAc "$1" 2>&1; }
  PGBENCH(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" pgbench -U "$PGUSER_" "$@"; }
fi
# 診断を混ぜない — 原因ごとに別の文を出す。
pg_precheck() {
  if [ "$PG_VIA" = docker ] && ! command -v docker >/dev/null 2>&1; then
    echo "  [中断] psql も docker もありません。どちらかを用意:"
    echo "         sudo apt install postgresql-client"
    echo "         docker compose -f docker/docker-compose.yml up -d postgres"
    exit 1
  fi
  # この時点で sql() はまだ定義前かもしれない(スクリプトごとに順序が違う)。
  # 定義されている方を選んで直接叩いてみる。
  local ok=""
  if declare -f PSQL >/dev/null 2>&1; then ok=$(PSQL -tAc "SELECT 1" 2>/dev/null)
  elif declare -f q >/dev/null 2>&1;    then ok=$(q "SELECT 1" 2>/dev/null); fi
  if ! printf %s "$ok" | grep -q 1; then
    echo "  [中断] PostgreSQL に接続できません (経路: $PG_VIA)。"
    [ "$PG_VIA" = docker ] && echo "         docker start $CONTAINER   # コンテナ名が違うなら CONTAINER=... で渡す"
    echo "         ./scripts/restore-lab.sh --check"
    exit 1
  fi
}
# コンテナ経路では -f で渡すファイルが**コンテナ内に**なければならない。パスを置き換える。
pg_stage() {
  if [ "$PG_VIA" = host ]; then printf %s "$1"; return; fi
  docker cp "$1" "$CONTAINER:/tmp/$(basename "$1")" >/dev/null 2>&1
  printf %s "/tmp/$(basename "$1")"
}
pg_precheck


dispw() { local b k; b=$(printf %s "$1" | wc -c); k=$(printf %s "$1" | LC_ALL=C tr -dc '\200-\277' | wc -c)
          echo $(( b - k / 2 )); }
padr()  { local n; n=$(dispw "$1"); printf "%s" "$1"; while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; }
padl()  { local n; n=$(dispw "$1"); while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; printf "%s" "$1"; }

HERE="$(cd "$(dirname "$0")" && pwd)"
QDIR=""
for CAND in "$HERE/../../tpch/src/main/resources/queries" "./tpch/src/main/resources/queries"; do
  [ -d "$CAND" ] && QDIR="$CAND" && break
done
[ -z "$QDIR" ] && { echo "queries ディレクトリが見つかりません。"; exit 1; }
qfile() { grep -v '^\s*--' "$QDIR/$1.sql" | sed 's/;\s*$//' | tr '\n' ' '; }
Q06=$(qfile q06); Q13=$(qfile q13)

NLI=$(q "SELECT count(*) FROM lineitem")
case "$NLI" in ''|*[!0-9]*) echo "tpch を読めませんでした: $NLI"; exit 1;; esac
[ "$NLI" -lt 100000 ] && { echo "  [中断] lineitem が ${NLI}行しかありません。先にロードしてください。"; exit 1; }

# この実習は**インデックスがあって**初めて成り立つ。なければ「インデックスのせいで遅くなった」を測れない。
HAS_SD=$(q "SELECT count(*) FROM pg_indexes WHERE indexname='idx_lineitem_shipdate'")
HAS_CK=$(q "SELECT count(*) FROM pg_indexes WHERE indexname='idx_orders_custkey'")
if [ "${HAS_SD:-0}" = "0" ] || [ "${HAS_CK:-0}" = "0" ]; then
  echo "  [中断] インデックスがありません (shipdate=${HAS_SD:-0} / orders_custkey=${HAS_CK:-0})。"
  echo "         ./gradlew :tpch:bootRun --args=\"index --db=postgres\""
  exit 1
fi

# 測定: サーバーが報告した Execution Time の N回最小値。psql 呼び出しごとに新しい接続なので SET が漏れない。
plan() { q "$1 EXPLAIN (ANALYZE, BUFFERS, TIMING OFF) $2"; }
best() {
  local b="" t
  for _ in $(seq 1 "$ROUNDS"); do
    t=$(plan "$1" "$2" | grep -oE "Execution Time: [0-9.]+" | grep -oE "[0-9.]+")
    case "$t" in ''|*[!0-9.]*) continue;; esac
    [ -z "$b" ] && b="$t"
    awk -v a="$t" -v c="$b" 'BEGIN{exit !(a<c)}' && b="$t"
  done
  echo "${b:-?}"
}
# 計画から判定指標を抜き出す
node()   { echo "$1" | grep -oE "(Parallel )?(Bitmap Heap Scan|Seq Scan|Index Scan|Index Only Scan|Merge [A-Za-z]* ?Join|Hash [A-Za-z]* ?Join|Nested Loop)[^(]*" | head -1 | sed 's/ *$//'; }
lossy()  { echo "$1" | grep -oE "lossy=[0-9]+" | grep -oE "[0-9]+" | head -1; }
exactb() { echo "$1" | grep -oE "exact=[0-9]+" | grep -oE "[0-9]+" | head -1; }
recheck(){ echo "$1" | grep -oE "Rows Removed by Index Recheck: [0-9]+" | grep -oE "[0-9]+" | head -1; }
wrk()    { local w; w=$(echo "$1" | grep -oE "Workers Planned: [0-9]+" | grep -oE "[0-9]+" | head -1); echo "${w:-直列}"; }
bufs()   { echo "$1" | awk '/Buffers: shared/{h=0;r=0;
             if (match($0,/hit=[0-9]+/)) h=substr($0,RSTART+4,RLENGTH-4);
             if (match($0,/read=[0-9]+/)) r=substr($0,RSTART+5,RLENGTH-5);
             print h+r; exit}'; }

WM=$(q "SHOW work_mem")
echo "§T-2/T-4 拡張 — インデックスを作ったら遅くなった2つのクエリ"
echo "  lineitem ${NLI}行 / work_mem=$WM / ${ROUNDS}回の最小値"
echo

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① q06 — 転換点の向こう側なのにインデックスを選んだ、そしてビットマップが lossy に落ちた ──"
echo
SEL=$(q "SELECT round(100.0*count(*) FILTER (WHERE l_shipdate >= DATE '1994-01-01'
                                               AND l_shipdate <  DATE '1995-01-01')/count(*),2)
          FROM lineitem")
echo "  l_shipdate 1994年範囲の選択度: ${SEL}%   (これが転換点の内か外かが①のすべてだ)"
echo
printf "  %s%10s %12s %12s %12s %s\n" "$(padr 条件 30)" "$(padl 時間ms 10)" "$(padl buffers 12)" \
   "$(padl "lossy ブロック" 12)" "$(padl 再検査行 12)" "  スキャン方式"
printf "  %s\n" "---------------------------------------------------------------------------------------------------"
for c in "デフォルト (そのまま)|" \
         "enable_bitmapscan=off|SET enable_bitmapscan=off;" \
         "work_mem=1GB (lossy 除去を試す)|SET work_mem='1GB';" \
         "両方|SET enable_bitmapscan=off; SET work_mem='1GB';"; do
  L="${c%%|*}"; S="${c#*|}"
  P=$(plan "$S" "$Q06")
  printf "  %s%10s %12s %12s %12s  %s\n" "$(padr "$L" 30)" "$(best "$S" "$Q06")" \
    "$(bufs "$P")" "$(L=$(lossy "$P"); echo "${L:--}")" "$(R=$(recheck "$P"); echo "${R:--}")" "$(node "$P")"
done
echo
echo "  読み方 — **分岐が2つあり、処方が違う。**"
echo "   (ア) 'enable_bitmapscan=off' が一番速い → この選択度では**インデックスを使ってはいけない。**"
echo "       転換点の外なのにオプティマイザが選び間違えたのであり、手を入れるべきは random_page_cost か統計だ。"
echo "   (イ) 'work_mem=1GB' が一番速い → インデックス自体は正しいが、**ビットマップがメモリを超えた**のだ。"
echo "       lossy 列が 0 になり再検査行が消えたかを確認せよ — それが根拠だ。"
echo "   どちらも駄目なら3つ目の答えだ: このクエリは単にフルスキャンが正解で、インデックスは別のクエリ用だ。"
echo
echo "  lossy がなぜ起きるか — ビットマップは条件に合う**行位置(TID)**を集めておくが、それが work_mem を"
echo "  超えると PostgreSQL がページ単位に潰す(「このページのどこかにある」)。すると ヒープでそのページを"
echo "  丸ごと読んで**再検査**しなければならず、その分が 'Rows Removed by Index Recheck' だ。"
echo "  SF=10 の実測では exact=138,270 / lossy=123,836 でブロックの半分が潰れ、再検査が 429万行だった。"
echo "  **lossy 列が '-' で空なら、その規模ではビットマップがメモリに収まったということだ** —"
echo "  その場合①は純粋な転換点の問題であり、(イ)の分岐はそもそも存在しない。"
echo "  選択度は規模と無関係なので(SF=0.5 も SF=10 も約 15%)、**転換点の問題は小さい規模でも再現する。**"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② q13 — インデックスが結合方式を差し替えた ──"
echo
# **ハンドルが2つあり、互いに独立である。**
#   A. 計画を元に戻す        — インデックスが選んだ Merge/Index 経路を塞ぐ
#   B. 並列を得る            — q13 はインデックスがあってもなくても**直列**である(§T-6 拡張 ①)。
#                               高カーディナリティの GROUP BY で Gather を通る行が多く、コストが拒否する。
# A はアクセス量(buffers)を減らし、B は同じ仕事を分担する — だから**一緒にかけるとさらに下がる。**
printf "  %s%10s %14s %7s   %s\n" "$(padr 条件 34)" "$(padl 時間ms 10)" "$(padl buffers 14)" "$(padl ワーカー 7)" "計画の最上位の結合"
printf "  %s\n" "--------------------------------------------------------------------------------------------"
BASEB=""; BASEJ=""; BASET=""
declare -A T13
for c in "デフォルト (そのまま)|" \
         "A  enable_indexscan=off|SET enable_indexscan=off;" \
         "A' enable_mergejoin=off|SET enable_mergejoin=off;" \
         "B  parallel_tuple_cost=0.01|SET parallel_tuple_cost=0.01;" \
         "A+B 両方|SET enable_indexscan=off; SET parallel_tuple_cost=0.01;"; do
  LBL="${c%%|*}"; S="${c#*|}"
  P=$(plan "$S" "$Q13"); B=$(bufs "$P"); T=$(best "$S" "$Q13")
  J=$(echo "$P" | grep -oE "(Merge|Hash|Nested)[A-Za-z ]*Join" | head -1)
  [ -z "$BASEB" ] && { BASEB="$B"; BASEJ="$J"; BASET="$T"; }
  T13["$LBL"]="$T"
  printf "  %s%10s %14s %7s   %s\n" "$(padr "$LBL" 34)" "$T" "$B" "$(wrk "$P")" "${J:-?}"
done
echo
# 2つのハンドルが掛け算になるか(=独立か)を数字で確認する。合わせてもそれ以上下がらなければ独立ではない。
awk -v base="${BASET:-0}" -v a="${T13[A  enable_indexscan=off]:-0}" \
    -v b="${T13[B  parallel_tuple_cost=0.01]:-0}" -v ab="${T13[A+B 両方]:-0}" 'BEGIN{
  if (base>0 && a>0 && b>0 && ab>0) {
    printf "  倍率:  A 単独 %.2fx / B 単独 %.2fx / 掛け算なら %.2fx の予想  →  実際の A+B %.2fx\n",
           base/a, base/b, (base/a)*(base/b), base/ab
    if (base/ab > (base/a)*1.05 && base/ab > (base/b)*1.05)
      printf "  → **両方かけるとそれぞれよりさらに下がる。2つのハンドルは独立である。**\n"
    else
      printf "  → 合わせても片方分しか下がらない — この環境では片方のハンドルにやることがなかったという意味だ。\n  すぐ下の判定と合わせて読むこと。\n"
  }}'
echo
# **まず再現したかを判定する。** デフォルト計画が Merge Join でなければこの節の罠にはかかっておらず、
# その状態で下の解説を結果のように読んではいけない。
case "$BASEJ" in
  Merge*) echo "  → **罠が再現した。** デフォルト計画が ${BASEJ} だ。上の表で enable_* を切った方が"
          echo "    速くて buffers も少ないなら、インデックスが選んだ経路が損だということだ。" ;;
  *)      echo "  ⚠️ **A 側の罠はこの規模では再現しなかった。** デフォルト計画が既に ${BASEJ:-?} だ —"
          echo "    プランナーが Merge/Index 経路をまったく選ばなかったので、**A が元に戻すものはない。**"
          echo "    A の倍率が 1 付近かむしろ損ならそういう意味であり、それは正常だ"
          echo "    (インデックススキャンを塞ぐと customer_pkey の Index Only Scan まで塞がれ、buffers が増える)。"
          echo "    **B は規模と無関係に効果を出す** — 直列の判定は選択度ではなくグループ数が決めるので。"
          echo "    A 側の数値は SF=10(lineitem 6,000万) の実測を参照する。この罠は行数に比例して"
          echo "    深くなるので、規模を大きくして初めて現れる — **小さい規模の「問題ないね」は結論ではない。**" ;;
esac
echo
if [ "${DROP:-0}" = "1" ]; then
  echo "  DROP=1 — idx_orders_custkey を実際に消して測り直す (元に戻すのに時間がかかる)"
  q "DROP INDEX idx_orders_custkey" >/dev/null
  P=$(plan "" "$Q13")
  printf "  %s%10s %14s   %s\n" "$(padr "インデックスを消すと" 30)" "$(best "" "$Q13")" "$(bufs "$P")" \
    "$(echo "$P" | grep -oE '(Merge|Hash|Nested)[A-Za-z ]*Join' | head -1)"
  echo "  インデックスを作り直す..."
  q "CREATE INDEX idx_orders_custkey ON orders(o_custkey)" >/dev/null
  q "ANALYZE orders" >/dev/null
  echo "  復旧完了 (idx_orders_custkey $(q "SELECT count(*) FROM pg_indexes WHERE indexname='idx_orders_custkey'")個)"
  echo
fi
NORD=$(q "SELECT count(*) FROM orders")
KEPT=$(q "SELECT round(100.0*count(*) FILTER (WHERE o_comment NOT LIKE '%special%requests%')/count(*),1) FROM orders")
echo "  なぜこうなるか — このクエリのフィルタは**ほとんど何も絞らない。**"
echo "    orders ${NORD}行のうち ${KEPT}% が通過する。つまり事実上のフルスキャンだ。"
echo "    ところがインデックスがあると、プランナーは「GROUP BY c_custkey に必要なソートをタダで得る」"
echo "    Merge Join 経路が見えるようになり、コストモデルがそちらを選ぶ。"
echo "    代償は**テーブルの 99% をインデックス順に読むこと**だ — ヒープアクセスがランダムになり"
echo "    同じブロックを何度も触る。buffers 列の倍率がその値だ。"
echo "    SF=10 実測: 30万 → **1,500万 buffers(48倍)**、I/O だけで 14.4秒。"
echo
echo "  そして **q13 はインデックスがあってもなくても直列だ**(上の表のワーカー列、デフォルト行)。§T-6 拡張 ①の"
echo "  あの問題だ — 高カーディナリティの GROUP BY で Gather を通る行が多く、コストモデルが並列を拒否する。"
echo "  だからハンドルが2つあり、**互いに独立**だ: A はアクセス量を減らし、B は同じ仕事を分担する。"
echo "  (B の値は環境ごとに違う。ここでは 0.05 では有効にならず 0.01 で有効になった —"
echo "   ワーカー列が「直列」のままなら、さらに下げる必要がある。グローバルではなく**セッション単位で**使うこと。)"
echo
echo "  → 規則: **全体を読むクエリにインデックス順アクセスを付けると負ける。**"
echo "    ソートをタダで得る利得よりランダムなヒープアクセスの損が大きく、その損は**行数に比例**する。"
echo "    だからこの罠は規模を大きくするほど深くなる(SF=0.5 では見えないことがある)。"
echo
echo "  ※ このインデックスは §T-8 でも障害だった — 狭い idx_orders_custkey が残っていると"
echo "    オプティマイザが複合インデックスを使わない。**同じインデックスが2度害をなした。**"
echo "    「このインデックスはどのクエリのためのものか」に答えられないなら、消す方が正しい。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ 残りのクエリはなぜ良くなったか — 対照群 ──"
echo
printf "  %s%12s %s\n" "$(padr クエリ 10)" "$(padl "フィルタ通過率" 12)" "  インデックスが効果を出す条件"
printf "  %s\n" "---------------------------------------------------------------------------"
printf "  %s%12s   %s\n" "$(padr q06 10)" \
  "$(q "SELECT round(100.0*count(*) FILTER (WHERE l_shipdate >= DATE '1994-01-01' AND l_shipdate < DATE '1995-01-01' AND l_discount BETWEEN 0.05 AND 0.07 AND l_quantity < 24)/count(*),3)||'%' FROM lineitem")" \
  "最終通過率は低いが、**インデックスが知っているのは日付だけ**だ(上の①の ${SEL:-?}%)"
printf "  %s%12s   %s\n" "$(padr q13 10)" \
  "$(q "SELECT round(100.0*count(*) FILTER (WHERE o_comment NOT LIKE '%special%requests%')/count(*),1)||'%' FROM orders")" \
  "ほぼ全部通過 — インデックスが絞るものがない"
printf "  %s%12s   %s\n" "$(padr q09 10)" \
  "$(q "SELECT round(100.0*count(*) FILTER (WHERE p_name LIKE '%green%')/count(*),1)||'%' FROM part")" \
  "part を大きく減らし lineitem を**少なく突く** → 13倍改善"
echo
echo "  → 3つを並べると、規則が1つにまとまる。"
echo "    **インデックスが効果を出す条件は「フィルタが選択的か」ではなく"
echo "      「インデックスがその選択性を知っているか」だ。**"
echo "    q06 の最終通過率はとても低いが、discount/quantity はインデックスにない —"
echo "    インデックスは日付しか知らず、日付だけでは ${SEL:-?}% なので転換点の外だ。"
echo "    q09 は逆だ: 絞る条件が part 側にあり、それを使ってから lineitem を突くのでインデックスが生きる。"
echo
fi

echo "まとめ: 「インデックスを作れば速くなる」が崩れる仕方は2つだった。"
echo "  ① 選択度が転換点の外なのに選んだ (+ ビットマップが lossy に落ちて再検査が爆増)"
echo "  ② 全体を読むクエリにインデックス順アクセスが付き、buffers が桁違いに増えた"
echo "  EXPLAIN で見る箇所: Heap Blocks の lossy= / Rows Removed by Index Recheck / Buffers の合計。"
echo "  このスクリプトはサーバー設定を変えない (セッションの SET だけを使う)。"
