#!/usr/bin/env bash
# WAL flush: **クライアント 1 → 2 で遅延が跳ねる理由は fsync なのか。**
#
# 同時実行数スイープでこういう形が出た(scale=2000, 32 CPU):
#   clients   1    2    4    8   16   32   64
#   遅延ms  2.62 3.90 3.82 3.92 4.09 4.95 6.65
# 1→2 で 49% 跳ね、**2→16 はほぼ平らだ。** 競合が次第に激しくなる形ではなく
# **2 で一度コストを払い、その後は償却される**形である。典型的な候補は
# グループコミットだ — 一人ならコミットごとに自分の fsync を待つが、複数なら一回の fsync が
# 複数のコミットをまとめて運ぶ。
#
# 形が仮説と合うだけでは確定ではない。このスクリプトは二つの方法で切り分ける:
#   1) synchronous_commit on/off を**交互に測定**する。off ならコミットは fsync を待たない。
#      off で 1→2 のジャンプが消えれば fsync で正しい。
#   2) 測定中に**別セッションで pg_stat_activity をサンプリング**して wait_event を数える。
#      WALSync/WALWrite が実際に出るかを見る。(monitor のロック待ちの節が「実行中に
#      別セッションから照会しないと捕まらない」と書いておいたのがこれだ。)
#
# ⚠️ synchronous_commit=off は**クラッシュ時に最後の数百 ms のコミットを失う。**
#    データが壊れはしない(原子性は保たれる)。この実習はセッション単位でのみ変えるので
#    サーバー設定には触れず、再起動も元に戻すことも不要 — shared_buffers とは違う。
#
# 使い方:
#   ./t-wal-flush.sh                       # 1 2 4 8 16 32 64
#   CLIST="1 2 4" SECS=10 ./t-wal-flush.sh
#   ROUNDS=3 ./t-wal-flush.sh
set -uo pipefail

DB=pgbench_lab
CLIST="${CLIST:-1 2 4 8 16 32 64}"
SECS="${SECS:-15}"
WARM="${WARM:-5}"                 # 条件ごとに同じだけ与えるウォームアップ時間(秒)
ROUNDS="${ROUNDS:-2}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
export PGPASSWORD="${PGPASSWORD:-tuner}"
PGUSER_="${PGUSER:-tuner}"
CONTAINER="${CONTAINER:-tuninglab-postgres}"
SCRATCH="${TMPDIR:-/tmp}/t_wal.$$"
mkdir -p "$SCRATCH"

if command -v psql >/dev/null 2>&1; then
  PG_VIA=host
  q() { psql -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" -d "$DB" -X -q -tAc "$1" 2>&1; }
  # PGOPTIONS は呼び出し側が export して渡す — libpq が読んでセッション設定として適用する。
  PGBENCH() { pgbench -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" "$@"; }
else
  PG_VIA=docker
  q() { docker exec -i -e PGPASSWORD=tuner "$CONTAINER" psql -U "$PGUSER_" -d "$DB" -X -q -tAc "$1" 2>&1; }
  PGBENCH() { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" \
                pgbench -U "$PGUSER_" "$@"; }
fi

die() { echo "  [中断] $*"; exit 1; }

[ "$(q 'SELECT 1')" = "1" ] || die "PostgreSQL に接続できない (経路: $PG_VIA)。"
NB=$(q "SELECT count(*) FROM pgbench_branches")
case "$NB" in ''|*[!0-9]*) die "pgbench_branches を読めなかった: $NB
         ./gradlew :pgbench-lab:bootRun --args=\"init --scale=10\"";; esac
# pgbench は scale を pgbench_branches の行数から**自分で**読む — Java ランナーの
# --scale 食い違いの落とし穴はここにはない。
SRV_SC=$(q "SHOW synchronous_commit")
echo "§ WAL flush — 1→2 の遅延ジャンプは fsync なのか"
echo "  pgbench_lab scale=${NB} · 条件ごとにウォームアップ ${WARM}秒 + 測定 ${SECS}秒 × ${ROUNDS}ラウンド交互 · サーバーデフォルト synchronous_commit=${SRV_SC}"
echo "  クライアント: $CLIST"
echo

# ── wait_event サンプラー ─────────────────────────────────────────────────
# 測定中に別セッションで 100ms ごとに記録する。これが「何を待ったか」の唯一の直接証拠だ。
SAMPLER=""
start_sampler() {
  : > "$1"
  (
    while :; do
      q "SELECT coalesce(wait_event_type||'.'||wait_event,'(実行中)')
           FROM pg_stat_activity
          WHERE datname='$DB' AND state='active' AND pid <> pg_backend_pid()" >> "$1" 2>/dev/null
      sleep 0.1
    done
  ) & SAMPLER=$!
}
# **自分で起動した PID だけを kill する。** pkill -f で捕まえようとして自分のシェルを殺したことがある。
stop_sampler() { [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null; SAMPLER=""; }
cleanup() { stop_sampler; rm -rf "$SCRATCH"; }
trap cleanup EXIT

# 一条件 1回 → "tps|平均遅延ms|上位待機"
measure() {  # $1=clients $2=on|off
  # **一つの local 文の中で、いま宣言した変数を参照してはいけない** — set -u が unbound として捕まえる。
  # しかもその死は $(measure ...) サブシェル内で起きるので**下の fail-loud ガードまで一緒に
  # 死ぬ。** だから呼び出し側にも空値チェックを置いた(二重防御)。
  local c="$1"
  local sc="$2"
  local f="$SCRATCH/w.$c.$sc"
  export PGOPTIONS="-c synchronous_commit=$sc"
  # **ウォームアップ。** ないと最初に測る条件が冷えたキャッシュを一人でかぶる —
  # 実際 clients=1/on で待機イベントの 83% が IO.DataFileRead と出た(WAL ではなく)。
  # その値で fsync を論じると見当違いのものを測ることになる。
  PGBENCH -b tpcb-like -c "$c" -j "$(( c > 8 ? 8 : c ))" -T "$WARM" -n "$DB" >/dev/null 2>&1
  start_sampler "$f"
  local out; out=$(PGBENCH -b tpcb-like -c "$c" -j "$(( c > 8 ? 8 : c ))" -T "$SECS" -n "$DB" 2>&1)
  stop_sampler
  unset PGOPTIONS
  local tps lat
  tps=$(printf %s "$out" | grep -oE "^tps = [0-9.]+" | grep -oE "[0-9.]+" | head -1)
  lat=$(printf %s "$out" | grep -oE "^latency average = [0-9.]+" | grep -oE "[0-9.]+" | head -1)
  # **空値を 0 として出して先に進まない。** なぜ空になったかを見せる。
  if [ -z "$tps" ]; then
    echo "  [中断] pgbench が結果を出さなかった (clients=$c, synchronous_commit=$sc)。"
    printf %s "$out" | sed 's/^/         /' | head -8
    exit 1
  fi
  # 待機イベント。**'(実行中)' を除いて数えること** — そうしないと上位が全部 (実行中) になって
  # 「何を待ったか」が見えない。最初そう書いて待機イベント列が役に立たなかった。
  # 実際に待った割合(待機%)とその中の最上位イベントを合わせて出す。
  local top ntot nwait
  ntot=$(grep -vc '^$' "$f" 2>/dev/null); ntot=${ntot:-0}
  nwait=$(grep -v '^$' "$f" 2>/dev/null | grep -vc '^(実行中)$'); nwait=${nwait:-0}
  if [ "$nwait" -gt 0 ]; then
    top=$(grep -v '^$' "$f" | grep -v '^(実行中)$' | sort | uniq -c | sort -rn | head -1 \
          | awk -v n="$ntot" '{printf "%s %d%%", $2, (n>0)? $1*100/n : 0}')
    top="$top (待機 $(awk -v a="$nwait" -v b="$ntot" 'BEGIN{printf "%d%%",(b>0)?a*100/b:0}'))"
  else
    top="待機 0% (全部実行中)"
  fi
  echo "${tps}|${lat}|${top:-(サンプルなし)}"
}

# **測定が空値を返したらそこで止まる。** 最初このチェックは measure() の中にしかなかったが、
# set -u で関数がサブシェル内で死ぬとガードも一緒に死に、0 で埋めた表と結論が出力された。
# 空値を測定値として読むのが、このラボで最も頻繁に起きた事故だ。
need() {
  if [ -z "${1:-}" ] || [ -z "${2:-}" ]; then
    echo
    echo "  [中断] 測定が値を返さなかった ($3)。"
    echo "         スクリプトか pgbench が失敗したのであって、'0' という結果ではない。"
    echo "         上に出たエラーを見ること。表を出して先に進むと、ない結論を作ることになる。"
    exit 1
  fi
}

med() { echo "$1" | tr ' ' '\n' | grep -v '^$' | sort -g \
        | awk '{a[NR]=$1} END{if(NR) printf "%.2f", a[int((NR+1)/2)]}'; }

declare -A T_ON T_OFF L_ON L_OFF W_ON W_OFF
for c in $CLIST; do T_ON[$c]=""; T_OFF[$c]=""; L_ON[$c]=""; L_OFF[$c]=""; done

# ラウンドが外側、on/off が最も内側 — 同じクライアント数で**隣り合わせて**交互に回す。
# 一つの設定をまとめて測ると時間帯のドリフトが設定の差に化ける。
for r in $(seq 1 "$ROUNDS"); do
  for c in $CLIST; do
    printf "  ラウンド %s · clients=%-3s " "$r" "$c"
    IFS='|' read -r t l w <<<"$(measure "$c" on)"
    need "$t" "$l" "clients=$c synchronous_commit=on"
    T_ON[$c]="${T_ON[$c]} $t"; L_ON[$c]="${L_ON[$c]} $l"; W_ON[$c]="$w"
    IFS='|' read -r t2 l2 w2 <<<"$(measure "$c" off)"
    need "$t2" "$l2" "clients=$c synchronous_commit=off"
    T_OFF[$c]="${T_OFF[$c]} $t2"; L_OFF[$c]="${L_OFF[$c]} $l2"; W_OFF[$c]="$w2"
    echo "on ${l}ms / off ${l2}ms"
  done
done
echo

printf "  %-9s %11s %11s %8s %11s %11s %8s\n" \
  "clients" "on tps" "on 遅延ms" "on 倍率" "off tps" "off 遅延ms" "off 倍率"
printf "  %s\n" "--------------------------------------------------------------------------------"
FIRST=$(echo $CLIST | awk '{print $1}')
BON=$(med "${L_ON[$FIRST]}"); BOFF=$(med "${L_OFF[$FIRST]}")
for c in $CLIST; do
  lo=$(med "${L_ON[$c]}"); lf=$(med "${L_OFF[$c]}")
  printf "  %-9s %11s %11s %7sx %11s %11s %7sx\n" "$c" \
    "$(med "${T_ON[$c]}")" "$lo" "$(awk -v a="$lo" -v b="$BON" 'BEGIN{printf "%.2f", (b>0)?a/b:0}')" \
    "$(med "${T_OFF[$c]}")" "$lf" "$(awk -v a="$lf" -v b="$BOFF" 'BEGIN{printf "%.2f", (b>0)?a/b:0}')"
done
echo
echo "  測定中に最も多く記録された待機イベント (100ms 間隔サンプリング):"
for c in $CLIST; do
  printf "    clients=%-3s on: %-28s off: %s\n" "$c" "${W_ON[$c]:-?}" "${W_OFF[$c]:-?}"
done
echo

# ── 解釈 — すべて上の表から作る ──────────────────────────────────────
SECOND=$(echo $CLIST | awk '{print $2}')
if [ -z "${SECOND:-}" ]; then
  echo "解釈: クライアント値が一つだけなので 1→2 のジャンプを見られない。CLIST に二つ以上を与えること。"
  exit 0
fi
J_ON=$(awk -v a="$(med "${L_ON[$SECOND]}")" -v b="$BON" 'BEGIN{printf "%.2f", (b>0)?a/b:0}')
J_OFF=$(awk -v a="$(med "${L_OFF[$SECOND]}")" -v b="$BOFF" 'BEGIN{printf "%.2f", (b>0)?a/b:0}')

echo "解釈:"
# **まず fsync が高いかを見る。** 同じクライアント数での off/on スループット比がその答えだ。
# ジャンプの有無で先に分けてはいけない — ジャンプがない理由は二つあり、正反対だ。
LAST=$(echo $CLIST | awk '{print $NF}')
R1=$(awk -v a="$(med "${T_OFF[$FIRST]}")" -v b="$(med "${T_ON[$FIRST]}")" 'BEGIN{printf "%.2f",(b>0)?a/b:0}')
RN=$(awk -v a="$(med "${T_OFF[$LAST]}")"  -v b="$(med "${T_ON[$LAST]}")"  'BEGIN{printf "%.2f",(b>0)?a/b:0}')
# WAL が最上位だった区間を先に絞り込む — 下の二つの段落がどちらもこれを使う。
WALC=""; LOCKC=""
for c in $CLIST; do
  printf %s "${W_ON[$c]:-}"  | grep -qE "WALSync|WALWrite" && WALC="$WALC $c"
  # **^Lock. でアンカーすること。** アンカーなしで Lock\\. で捕まえると LWLock.WALWrite にも当たる —
  # LWLock は軽量ロック(内部構造の保護)で Lock は重量ロック(行・テーブル)なので全く別の話だ。
  # 実際 clients=8 の LWLock.WALWrite を「行ロックにボトルネックが移った」と読んだ。
  { printf %s "${W_ON[$c]:-}" | grep -qE "^Lock\\." || \
    printf %s "${W_OFF[$c]:-}" | grep -qE "^Lock\\."; } && LOCKC="$LOCKC $c"
done
echo "  · fsync は高いか — off/on スループット比: clients=${FIRST} で **${R1}倍**、clients=${LAST} で **${RN}倍**。"
# **償却の判定はスループット比ではなく WAL 待機の占有率で行う。**
# 最初は比で判定して「償却されていない」と書いたが、同じ出力の待機占有率は
# 51% → 29% → 20% と明らかに減っていた — 二つの文が互いに矛盾した。
# 比が縮まらないのは償却がないからではなく、on が WAL の天井に達する間に
# off は拡張し続けて差が維持されるからだ。二つは別の話である。
# **WAL が最上位でない条件の数字を「WAL 占有率」と呼んではいけない。**
# 最初は最上位イベントの数字を無条件に取り出して、clients=8 の Lock.transactionid 25% を
# 「WAL 占有率が 25% に減った」と書いた。別のものの占有率である。
pct() { printf %s "${1:-}" | grep -oE '[0-9]+%' | head -1 | tr -d '%'; }
WF=$(echo $WALC | awk '{print $1}'); WL=$(echo $WALC | awk '{print $NF}')
SH1=""; SHN=""
if [ -n "${WF:-}" ] && [ "$WF" != "$WL" ]; then
  SH1=$(pct "${W_ON[$WF]:-}"); SHN=$(pct "${W_ON[$WL]:-}")
fi
if awk -v r="$R1" 'BEGIN{exit !(r+0<=1.2)}'; then
  echo "    ★ 最も低い同時実行数でも差がない — **この機械の fsync は安い**(書き込みキャッシュ・NVMe)。"
  echo "      ここでは synchronous_commit で得るものがない。"
else
  echo "    ★ **fsync は高い。** 最も低い同時実行数ですでに ${R1}倍の差がある。"
  if [ -n "${SH1:-}" ] && [ -n "${SHN:-}" ] && [ "$SHN" -lt "$SH1" ]; then
    echo "      そして WAL 待機占有率が clients=${WF} の ${SH1}% から clients=${WL} の ${SHN}% に"
    echo "      **減る — グループコミットが働いている。** 複数がコミットすると一回の flush が複数のコミットを"
    echo "      まとめて運ぶので、コミット一つが負う fsync コストが同時実行で償却される。"
  fi
  if awk -v a="$RN" -v b="$R1" 'BEGIN{exit !(a+0 >= b*0.9)}'; then
    echo "      ところが**スループットの差は縮まらない**(${R1}倍 → ${RN}倍)。償却がないからではなく、"
    echo "      on が WAL flush 速度という天井に達する間に off は拡張し続けるからだ —"
    echo "      上の表の on tps がどこで平らになるかを見ること。その値がこの機械のコミット上限だ。"
  else
    echo "      スループットの差も ${R1}倍 → ${RN}倍に縮まる — 償却が差まで狭めている。"
  fi
fi
echo
echo "  · ${FIRST}→${SECOND} の遅延変化 — on: ${BON} → $(med "${L_ON[$SECOND]}") ms (**${J_ON}倍**)、"
echo "    off: ${BOFF} → $(med "${L_OFF[$SECOND]}") ms (**${J_OFF}倍**)"
if awk -v j="$J_ON" 'BEGIN{exit !(j+0>1.2)}'; then
  # **倍率同士を比べてはいけない。** J_OFF < J_ON*0.6 と書いたら、J_ON=1.61 / J_OFF=1.03
  # (= off は事実上跳ねていない)の実行を「off も跳ねる、fsync ではない」と読んだ。
  # ジャンプが少しでもあれば J_OFF >= 1 なので、その式は 1.03 < 0.966 を要求する —
  # **事実上絶対に入らない分岐だった。** 1 を超える**超過分**を比べなければならない。
  EXC=$(awk -v a="$J_OFF" -v b="$J_ON" 'BEGIN{printf "%.0f", (b>1)? (a-1)*100/(b-1) : 100}')
  if [ "${EXC:-100}" -lt 40 ]; then
    echo "    ★ **on でだけ跳ねる — そのジャンプは fsync だ。** off の上昇幅は on の ${EXC}% にすぎない。"
    echo "      二つになると互いの flush を待つために遅延が付き、その後は償却されてそれ以上増えない。"
  else
    echo "    ★ **off にしてもジャンプが残る。** fsync ではない — コミットを待たなくても直列化される"
    echo "      箇所があるということで、候補は WAL 挿入ロックか同じ行/ページの競合だ。"
    echo "      下の待機イベントで LWLock 系が出るかを見ること。"
  fi
else
  echo "    ※ この実行では on で遅延が**跳ねなかった**(むしろ減ったなら 1 クライアントが"
  echo "      fsync を一人で負っていたということだ)。上の off/on 比がその解釈を分ける —"
  echo "      **「ジャンプがない」を「fsync が安い」と読むな。** 二つは別の話だ。"
fi
echo
# 待機イベントは推論ではなく直接証拠だ。WAL 系が on 側にだけあればそれが答えだ。
# **待機イベントを読んで結論を作る。** これを出力しておいて解釈に使わなければただの飾りだ。
# 上の off/on 比は「どれだけ損か」を、この列は「何を待ったか」を語る。
#
# **全区間を見渡すこと。** 最初は clients=$LAST 一つだけを見たが、WAL の証拠はむしろ
# **低い同時実行数で鮮明だ** — 一人であるほど fsync を償却できないからだ。
# 高い同時実行数では行ロックに押されて回ごとに最上位が入れ替わる(実測: c=8 で一度は
# IO.WALSync 19%、次の実行は Lock.transactionid 23%)。LAST だけを見るとその回に
# どれが上がってきたかで結論が揺れる。
echo "  · 待機イベントが語ること —"
for c in $CLIST; do
  printf "    clients=%-3s on: %-30s off: %s\n" "$c" "${W_ON[$c]:-?}" "${W_OFF[$c]:-?}"
done
if [ -n "$WALC" ]; then
  echo "    ★ **clients=${WALC# } で on 側の最上位待機が WAL flush だ — 推論ではなく観測である。**"
  # off 側にも WAL 系が出る実行がある(LWLock.WALInsert)。「ない」と断定せず確認する。
  WOFFC=""
  for c in $CLIST; do
    printf %s "${W_OFF[$c]:-}" | grep -qE "WALSync|WALWrite|WALInsert" && WOFFC="$WOFFC $c"
  done
  if [ -z "$WOFFC" ]; then
    echo "      off 側には出ない。上のスループット差の原因が fsync であることがここで確定する。"
  else
    echo "      off 側にも clients=${WOFFC# } で WAL 系が出るが**種類が違う** —"
    echo "      on は flush(WALSync/WALWrite) を、off は主に**挿入(WALInsert)** を待つ。"
    echo "      コミットがディスクを待たなくても WAL バッファに書く処理自体は残るからだ —"
    echo "      **fsync を切って得られる上限がそこで決まる。**"
  fi
  if [ -n "$LOCKC" ]; then
    echo "    ★ ところが clients=${LOCKC# } では Lock 系が上がってくる — **ボトルネックが移った**のだ。"
    echo "      fsync は同時実行数が上がると償却されるが、行ロックは逆に悪化する。だから"
    echo "      **高い同時実行数では WAL の証拠がむしろぼやける** — 低い側を見てこそ鮮明だ。"
    echo "      synchronous_commit を切って得られる上限も、その次のボトルネックが決める。"
  fi
elif printf %s "${W_ON[$FIRST]:-}" | grep -q "DataFileRead"; then
  echo "    ※ 最上位が IO.DataFileRead だ — **まだキャッシュが十分に温まっていない。** この測定は WAL ではなく"
  echo "      読み込みを測っている。WARM を増やして測り直すこと(現在 ${WARM}秒)。"
else
  echo "    ※ どの条件でも WAL 系が最上位に捕まらなかった。上の解釈はスループット差に基づく"
  echo "      推論であって観測ではない — ROUNDS か SECS を増やしてサンプルをもっと集めること。"
fi
echo
echo "  ⚠️ synchronous_commit=off はタダではない — クラッシュ時に**最後の数百 ms のコミットが消える。**"
echo "     データが壊れはしない(原子性は保たれる)。「コミットしたと応答したのに消えてもよいか」を"
echo "     業務で判断すべき設定であって、性能だけを見て有効にするものではない。"
echo
echo "後始末: セッション単位でのみ変えたのでサーバー設定はそのまま — 現在 $(q 'SHOW synchronous_commit')"
