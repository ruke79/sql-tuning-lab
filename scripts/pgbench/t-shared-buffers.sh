#!/usr/bin/env bash
# サーバーチューニング: **shared_buffers を上げると本当に速くなるのか。**
#
# このラボで二度間違えた問いである。
#   · 一度は「SF=10 が遅いのは shared_buffers のせい」と仮説を立てたが、1GB → 48MB に
#     **減らしても 1.26倍**しか変わらず覆った(16倍を予想していた)。
#   · 一度は postgresql.conf を直して再起動したのに値が変わらなかった — ALTER SYSTEM が
#     書いた postgresql.auto.conf がそれを上書きするからである。
# そこでこのスクリプトは**設定が実際に効いたかをまず確認**し、二つのアクセスパターンを
# 別々に測る。答えがパターンごとに違うからだ:
#
#   A) ランダム点照会 (pgbench -b select-only)
#      同じブロックを再び取りに来るので、キャッシュがあれば得がある。**ここは効果が出るはず。**
#   B) 全体スキャン (SELECT sum(abalance))
#      PostgreSQL は大きな順次スキャンに**リングバッファ**(BAS_BULKREAD, 256KB)を使う — スキャンが
#      shared_buffers を丸ごと追い出せないようにする仕組みだ。だからバッファをいくら大きくしても
#      **ここは効果が出ないはず。** 「メモリを増やしたのになぜスキャンが速くならないのか」の答えである。
#
# そして三つ目の落とし穴: **OS ページキャッシュ**。shared_buffers は二次キャッシュだ。PostgreSQL が
# 取りこぼしても OS キャッシュが受け止めればディスクまで行かない。だから「バッファミスは増えたのに時間は
# 変わらない」がよくある — このスクリプトは**ミスの増加と時間の増加を別々に出して**それを切り分ける。
#
# 使い方:
#   ./t-shared-buffers.sh                 # テーブルサイズからスイープ値を自動で決める
#   SB_LIST="128MB 1GB 4GB" ./t-shared-buffers.sh
#   ROUNDS=3 SECS=15 ./t-shared-buffers.sh
#
# ⚠️ このスクリプトは**ALTER SYSTEM でサーバー設定を変えて再起動する。** 他人が使う
#    サーバーで回さないこと。終わったら(中断しても)元の値に戻して再度再起動する。
set -uo pipefail

DB=pgbench_lab
ROUNDS="${ROUNDS:-2}"
SECS="${SECS:-10}"
CLIENTS="${CLIENTS:-8}"
JOBS="${JOBS:-4}"
WARM="${WARM:-8}"                 # 条件ごとに同じだけ与えるウォームアップ時間(秒)
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
export PGPASSWORD="${PGPASSWORD:-tuner}"
PGUSER_="${PGUSER:-tuner}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"

if command -v psql >/dev/null 2>&1; then
  PG_VIA=host
  q()  { psql -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" -d "$DB" -X -q -tAc "$1" 2>&1; }
  qs() { psql -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" -d postgres -X -q -tAc "$1" 2>&1; }
  PGBENCH(){ pgbench -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" "$@"; }
else
  PG_VIA=docker
  q()  { docker exec -i -e PGPASSWORD=tuner "$CONTAINER" psql -U "$PGUSER_" -d "$DB" -X -q -tAc "$1" 2>&1; }
  qs() { docker exec -i -e PGPASSWORD=tuner "$CONTAINER" psql -U "$PGUSER_" -d postgres -X -q -tAc "$1" 2>&1; }
  PGBENCH(){ docker exec -i -e PGPASSWORD=tuner "$CONTAINER" pgbench -U "$PGUSER_" "$@"; }
fi

die() { echo "  [中断] $*"; exit 1; }

# ── 再起動 ────────────────────────────────────────────────────────────
# **再起動後は「上がったか」を必ず待つこと。** すぐ問い合わせるとまだ上がっておらず空値が返り、
# その空値が測定値に化ける(このラボが何度もやられた失敗だ)。
pg_restart() {
  if [ "$PG_VIA" = host ] && command -v pg_ctlcluster >/dev/null 2>&1; then
    pg_ctlcluster 16 main restart >/dev/null 2>&1
  elif command -v docker >/dev/null 2>&1; then
    docker restart "$CONTAINER" >/dev/null 2>&1
  else
    die "再起動の方法が見つからない — pg_ctlcluster も docker もない。"
  fi
  local i
  for i in $(seq 1 60); do
    [ "$(qs 'SELECT 1' 2>/dev/null)" = "1" ] && return 0
    sleep 1
  done
  die "再起動後 60秒以内に接続できなかった。"
}

# ALTER SYSTEM はトランザクションブロック内では動かない — -c 一つに単独で送る。
# そして**効いたかを確認する。** postgresql.conf を直しても auto.conf が勝つので、
# 「変えたつもりが変わっていない」状態で測定することが実際にあった。
set_sb() {
  local want="$1"
  qs "ALTER SYSTEM SET shared_buffers = '$want'" >/dev/null 2>&1
  pg_restart
  local got; got=$(qs "SHOW shared_buffers")
  # 8kB 単位の丸めのため '4GB' が '4GB' のまま出てこないことがある — バイトで比べる。
  local gb wb
  gb=$(qs "SELECT pg_size_bytes('$got')"); wb=$(qs "SELECT pg_size_bytes('$want')")
  if [ "${gb:-0}" != "${wb:-1}" ]; then
    echo "  [中断] shared_buffers を $want に変えたがサーバーは $got だ。"
    echo "         設定が効いていない。どこから来ているか見ること:"
    qs "SELECT name, setting, unit, source, sourcefile FROM pg_settings WHERE name='shared_buffers'" | sed 's/^/         /'
    exit 1
  fi
}

# ── 事前確認 ─────────────────────────────────────────────────────────
[ "$(qs 'SELECT 1')" = "1" ] || die "PostgreSQL に接続できない (経路: $PG_VIA)。"
NACC=$(q "SELECT count(*) FROM pgbench_accounts")
case "$NACC" in ''|*[!0-9]*) die "pgbench_accounts を読めなかった: $NACC
         ./gradlew :pgbench-lab:bootRun --args=\"init --scale=10\"";; esac
TOTMB=$(q "SELECT round(pg_total_relation_size('pgbench_accounts')/1048576.0)")
# リングバッファの判定は**ヒープ**サイズで行う(インデックス込みの total ではない)。スキャンが読むのはヒープだ。
HEAPB=$(q "SELECT relpages FROM pg_class WHERE relname='pgbench_accounts'")
case "$HEAPB" in ''|*[!0-9]*) HEAPB=0;; esac
HEAPMB=$(( HEAPB * 8 / 1024 ))
ORIG=$(qs "SHOW shared_buffers")
ORIG_SRC=$(qs "SELECT coalesce(sourcefile,'(デフォルト)') FROM pg_settings WHERE name='shared_buffers'")

# **元に戻すのは無条件に行う。** 中断してもサーバー設定を残すと、以後すべての実習の測定条件が変わる。
LAB_DONE=0
restore_sb() {
  [ "$LAB_DONE" = 1 ] && return 0
  echo
  echo "  [中断] shared_buffers を $ORIG に戻して再起動する..."
  qs "ALTER SYSTEM SET shared_buffers = '$ORIG'" >/dev/null 2>&1
  pg_restart
  echo "         現在: $(qs 'SHOW shared_buffers')"
}
trap restore_sb EXIT

# ── スイープ値を決める ────────────────────────────────────────────────
# テーブルサイズを基準に**ワーキングセットをまたぐように**取る。全部テーブルより大きいと何も見えない。
if [ -z "${SB_LIST:-}" ]; then
  SMALL=$(( TOTMB / 8 )); [ "$SMALL" -lt 16 ] && SMALL=16
  MID=$(( TOTMB / 2 ));   [ "$MID" -lt 32 ] && MID=32
  BIG=$(( TOTMB * 2 ));   [ "$BIG" -lt 64 ] && BIG=64
  # RAM の 1/4 を超えない — 超えると OS がスワップして別のものを測ることになる。
  RAMMB=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
  if [ "${RAMMB:-0}" -gt 0 ] && [ "$BIG" -gt $(( RAMMB / 4 )) ]; then
    BIG=$(( RAMMB / 4 ))
    echo "  ※ 上限を RAM の 1/4(${BIG}MB)に下げる — それ以上は OS キャッシュを奪って別のものを測ることになる。"
  fi
  SB_LIST="${SMALL}MB ${MID}MB ${BIG}MB"
fi

echo "§ shared_buffers は何を速くするのか"
echo "  pgbench_accounts ${NACC}行 / ${TOTMB}MB · クライアント ${CLIENTS} · 条件ごとにウォームアップ ${WARM}秒 + 測定 ${SECS}秒 × ${ROUNDS}ラウンド交互"
echo "  スイープ: $SB_LIST   (現在 $ORIG — 出所 $ORIG_SRC)"
echo
# 全部テーブルより大きいとこの実験は何も見えない。その場合はそう伝える。
MINMB=$(qs "SELECT round(pg_size_bytes('$(echo $SB_LIST | awk '{print $1}')')/1048576.0)")
if [ "${MINMB:-0}" -gt "$TOTMB" ]; then
  echo "  ⚠️ 最小のスイープ値(${MINMB}MB)でもテーブル(${TOTMB}MB)より大きい — **どの条件でも全部載る。**"
  echo "     これでは差が出ないのが当然で、それは shared_buffers についての答えではない。"
  echo "     SB_LIST をもっと小さくするか scale を上げること。"
  echo
fi

# ── 測定 ──────────────────────────────────────────────────────────────
# A) ランダム点照会。pgbench 内蔵 select-only = SELECT abalance ... WHERE aid = :aid.
#    DB 単位のブロック統計を条件ごとにリセットして「実際に多く読んだか」も合わせて見る。
meas_random() {
  PGBENCH -b select-only -c "$CLIENTS" -j "$JOBS" -T "$WARM" -n "$DB" >/dev/null 2>&1
  qs "SELECT pg_stat_reset_shared('bgwriter')" >/dev/null 2>&1
  q  "SELECT pg_stat_reset()" >/dev/null 2>&1
  local t; t=$(PGBENCH -b select-only -c "$CLIENTS" -j "$JOBS" -T "$SECS" -n "$DB" 2>&1 \
               | grep -oE "^tps = [0-9.]+" | grep -oE "[0-9.]+" | head -1)
  # blks_read = 実際に OS に要求したブロック。hit% = shared_buffers が防いだ割合。
  local s; s=$(q "SELECT coalesce(blks_read,0)||'|'||
                         coalesce(round(100.0*blks_hit/NULLIF(blks_hit+blks_read,0),2),0)
                    FROM pg_stat_database WHERE datname='$DB'")
  echo "${t:-0}|$s"
}

# B) 全体スキャンを**連続二回**。これがリングバッファを見る方法だ。
#    一回だけ測ると「キャッシュが空だったから読んだ」と「リングバッファがキャッシュさせなかった」を切り分けられない。
#    二回目でもまだ読むなら → 最初のスキャンが何も残せなかったということで、それがリングバッファだ。
#    (PostgreSQL はテーブルが shared_buffers の 1/4 より大きいと BAS_BULKREAD リング 256KB だけを使う。)
#
#    **再起動直後、A のウォームアップ前に呼ぶ。** A を先に回すと A がキャッシュを埋めてしまい
#    B が「冷えた状態のスキャン」を測れない — 最初はそう書いて read=0 だけを見てリングバッファが
#    見えなかった。
#
#    ⚠️ EXPLAIN の各ノードは**子を含む累積値**だ。ノードを全部足すと何倍にもなる —
#    並列 4ノードのプランで 16,589 ブロックが 66,356 と出た。**ルートノードだけ**を読む。
scan_once() {
  q "EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, COSTS OFF, FORMAT JSON)
     SELECT sum(abalance) FROM pgbench_accounts" > /tmp/t_sb_$$.json 2>&1
  python3 - "/tmp/t_sb_$$.json" <<'PY'
import json,sys,re
raw=open(sys.argv[1]).read()
m=re.search(r'\[.*\]', raw, re.S)
if not m: print("0|0|0"); sys.exit()
p=json.loads(m.group(0))[0]; n=p["Plan"]
# ルートだけを見る。子の合算は累積を重複して足すことになる。
print(f"{p.get('Execution Time',0):.0f}|{n.get('Shared Hit Blocks',0)}|{n.get('Shared Read Blocks',0)}")
PY
  rm -f /tmp/t_sb_$$.json
}

med(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|awk '{a[NR]=$1}END{if(NR)print a[int((NR+1)/2)]}'; }

declare -A R_TPS R_READ R_HIT S1_MS S1_READ S2_MS S2_READ
for sb in $SB_LIST; do R_TPS[$sb]=""; R_READ[$sb]=""; R_HIT[$sb]=""
  S1_MS[$sb]=""; S1_READ[$sb]=""; S2_MS[$sb]=""; S2_READ[$sb]=""; done

# ラウンドが外側 / 条件が内側 — ラウンドごとに条件を**交互に**回す。一つの条件をまとめて測ると
# 時間帯のドリフト(OS キャッシュが次第に温まること)が条件の差に化ける。
for r in $(seq 1 "$ROUNDS"); do
  for sb in $SB_LIST; do
    printf "  ラウンド %s · shared_buffers=%s ... " "$r" "$sb"
    set_sb "$sb"
    # B を**先に**測る — 再起動直後の冷えたキャッシュから。A を先に回すと A が埋めてしまい
    # 「リングバッファがキャッシュさせなかったか」が見えない。
    IFS='|' read -r m1 h1 r1 <<<"$(scan_once)"
    IFS='|' read -r m2 h2 r2 <<<"$(scan_once)"
    S1_MS[$sb]="${S1_MS[$sb]} $m1"; S1_READ[$sb]="${S1_READ[$sb]} $r1"
    S2_MS[$sb]="${S2_MS[$sb]} $m2"; S2_READ[$sb]="${S2_READ[$sb]} $r2"
    IFS='|' read -r t rd hp <<<"$(meas_random)"
    R_TPS[$sb]="${R_TPS[$sb]} ${t%%.*}"; R_READ[$sb]="${R_READ[$sb]} $rd"; R_HIT[$sb]="${R_HIT[$sb]} $hp"
    echo "完了 (スキャン ${m1}→${m2}ms, read ${r1}→${r2} / 点照会 ${t%%.*} tps)"
  done
done
echo

echo "── A) ランダム点照会 — キャッシュが効くパターン (${ROUNDS}ラウンドの中央値) ──"
printf "  %-16s %10s %14s %10s\n" "shared_buffers" "tps" "読んだブロック" "バッファヒット%"
printf "  %s\n" "----------------------------------------------------------"
for sb in $SB_LIST; do
  printf "  %-16s %10s %14s %9s%%\n" "$sb" "$(med "${R_TPS[$sb]}")" "$(med "${R_READ[$sb]}")" "$(med "${R_HIT[$sb]}")"
done
echo

echo "── B) 全体スキャンを連続二回 — 最初のスキャンがキャッシュを残すか (${ROUNDS}ラウンドの中央値) ──"
echo "   ヒープ ${HEAPB} ブロック。2回目の read が 0 に近ければキャッシュが残ったということで、"
echo "   1回目と同程度なら**何も残らなかった**ということだ — それがリングバッファだ。"
printf "  %-16s %9s %11s %9s %11s\n" "shared_buffers" "1回目ms" "1回目read" "2回目ms" "2回目read"
printf "  %s\n" "---------------------------------------------------------------"
for sb in $SB_LIST; do
  printf "  %-16s %9s %11s %9s %11s\n" "$sb" \
    "$(med "${S1_MS[$sb]}")" "$(med "${S1_READ[$sb]}")" "$(med "${S2_MS[$sb]}")" "$(med "${S2_READ[$sb]}")"
done
echo

# ── 解釈 — すべて上の表から作る ──────────────────────────────────────
FIRST=$(echo $SB_LIST | awk '{print $1}'); LAST=$(echo $SB_LIST | awk '{print $NF}')
AT1=$(med "${R_TPS[$FIRST]}"); ATN=$(med "${R_TPS[$LAST]}")
AR1=$(med "${R_READ[$FIRST]}"); ARN=$(med "${R_READ[$LAST]}")
rat(){ awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN{if(b+0==0)print "?";else printf "%.2f",a/b}'; }

echo "解釈:"
echo "  · A(点照会): ${FIRST} → ${LAST} で tps $AT1 → $ATN ($(rat "$ATN" "$AT1")倍)、"
echo "    読んだブロック $AR1 → $ARN ($(rat "$ARN" "$AR1")倍)。"
# **「ブロックが減った」と「速くなった」を tps の閾値で分けてはいけない。** 最初はそう書いて
# ブロックが 28万分の1 に減り tps が 1.2倍上がった実行を「ディスク I/O を減らした」と読んだ。
# 物理で考えるべきだ: 減ったブロック一つが実際に何 µs 節約したか。
#   節約した時間 = SECS - (小さい条件のクエリ数 ÷ 大きい条件の tps)
#   ブロックあたりのコスト = 節約した時間 ÷ 減ったブロック数
# RAM は ~0.1µs、NVMe は ~10µs、ディスクは ~100µs 以上。1µs 付近ならその読み込みは
# ディスクではなく**OS ページキャッシュ**から来たものだ。
PERBLK=$(awk -v t1="$AT1" -v tn="$ATN" -v r1="$AR1" -v rn="$ARN" -v s="$SECS" \
  'BEGIN{ db=r1-rn; if(db<=0||tn<=0){print "?";exit} saved=s-(t1*s/tn); printf "%.2f", saved*1000000/db }')
if awk -v a="$ARN" -v b="$AR1" 'BEGIN{exit !(b+0>0 && a+0 < b*0.5)}'; then
  echo "    減ったブロック一つが節約した時間: **${PERBLK}µs**"
  echo "    (節約した時間 ÷ 減ったブロック数。RAM は ~0.1µs、NVMe は ~10µs、ディスクは 100µs 以上。)"
  if awk -v p="$PERBLK" 'BEGIN{exit !(p!="?" && p+0 < 5)}'; then
    echo "    ★ **ブロックあたり ${PERBLK}µs ならディスクではない — OS ページキャッシュから来た読み込みだ。**"
    echo "      shared_buffers は**二次キャッシュ**だ。PostgreSQL が取りこぼしても OS が受け止めれば"
    echo "      ディスクまで行かない。だからヒット率が $(med "${R_HIT[$FIRST]}")% → $(med "${R_HIT[$LAST]}")% に上がっても"
    echo "      tps は $(rat "$ATN" "$AT1")倍しか上がらない。"
    echo "      **「ヒット率が上がった」と「速くなった」は別の話だ。** ヒット率を KPI にすると"
    echo "      何の得もないチューニングを成功と報告することになる。"
    echo "      本当の効果を見るにはワーキングセットが**OS キャッシュまで超える**必要がある(テーブル ${TOTMB}MB / RAM $(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo '?')MB)。"
  else
    echo "    ★ ブロックあたり ${PERBLK}µs — 実際のストレージまで行ったということだ。"
    echo "      この区間では shared_buffers が**本当に I/O を減らした。** 上げる価値がある。"
  fi
else
  echo "    ※ 読んだブロックがあまり減らなかった。最小値でもすでに全部載っていたか(テーブル ${TOTMB}MB)、"
  echo "      スイープ幅が狭いのだ。SB_LIST をもっと広げて見直すこと。"
fi
echo
# B は条件ごとに「2回目が読むか」で判定する。テーブルが shared_buffers の 1/4 より大きい条件でのみ
# リングバッファが働くので、その条件を**選んで**述べる。全部ひとまとめにすると結論がぼやける。
echo "  · B(全体スキャン、2回目もまだ読むか):"
RING_SEEN=0; FIT_SEEN=0
for sb in $SB_LIST; do
  sbmb=$(qs "SELECT round(pg_size_bytes('$sb')/1048576.0)")
  r1=$(med "${S1_READ[$sb]}"); r2=$(med "${S2_READ[$sb]}")
  quarter=$(( ${sbmb:-0} / 4 ))
  if [ "$HEAPMB" -gt "$quarter" ]; then
    if awk -v a="$r2" -v b="$r1" 'BEGIN{exit !(b+0>0 && a+0 > b*0.5)}'; then
      echo "    · $sb — テーブル(${HEAPMB}MB)がリング閾値(${quarter}MB)より大きく、**2回目も ${r2} ブロックを再び読む**"
      echo "      (1回目 ${r1})。最初のスキャンがキャッシュに何も残せなかった — リングバッファだ。"
      RING_SEEN=1
    else
      echo "    · $sb — リング閾値(${quarter}MB)は超えるが 2回目の読み込みが ${r1} → ${r2} に減った。"
      echo "      リングがあってもテーブルの一部は残る(リング外で読まれたブロック・OS キャッシュ効果)。"
    fi
  else
    echo "    · $sb — テーブル(${HEAPMB}MB)がリング閾値(${quarter}MB)より小さく**リングを使わない。** 2回目の読み込み ${r2}。"
    FIT_SEEN=1
  fi
done
if [ "$RING_SEEN" = 1 ]; then
  echo "    ★ PostgreSQL はテーブルが shared_buffers の 1/4 を超えると 256KB のリングだけを割り当てる —"
  echo "      大きなスキャンがキャッシュを丸ごと追い出せないようにする仕組みだ。"
  echo "      **だから大きなスキャンは shared_buffers では直せない。** 「メモリを増やしたのになぜバッチが"
  echo "      速くならないのか」の答えがここにある。手を入れるべきはバッファではなくスキャン量そのものだ。"
else
  echo "    ※ この実行ではリングバッファが働く条件がなかった — スイープ値がテーブルに比べて大きい。"
  echo "      リングを見るには shared_buffers がテーブルの 4倍より小さくなければならない(テーブル ${HEAPMB}MB 基準で ${HEAPMB}MB 未満)。"
fi
echo
echo "  → まとめ: shared_buffers は**ランダムな再アクセス**に効き、**大きな順次スキャン**には効かない。"
echo "    そして効く区間でも OS キャッシュが重なっているため、ヒット率ほど時間は減らない。"
echo "    上げる前に**どのパターンが遅いのかを**まず見ること — パターンがスキャンなら上げても無駄だ。"
echo

LAB_DONE=1
qs "ALTER SYSTEM SET shared_buffers = '$ORIG'" >/dev/null 2>&1
pg_restart
echo "後始末: shared_buffers を $ORIG に戻した — 現在 $(qs 'SHOW shared_buffers')"
echo "  ※ この値は postgresql.auto.conf に書き込まれる(ALTER SYSTEM なので)。postgresql.conf を"
echo "     直してもこのファイルが勝つ — 変えるには ALTER SYSTEM を使うかこの項目を消す必要がある:"
echo "       ALTER SYSTEM RESET shared_buffers;   -- ただし設定ファイルのデフォルト値(128MB)に戻る"
