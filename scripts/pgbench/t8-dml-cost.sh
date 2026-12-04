#!/usr/bin/env bash
# §T-8 後半: **インデックスはタダではない** — 照会の利得と引き換えにした書き込みコストを測る。
#
# §T-8 本編は複合インデックスが結合方式の判定を覆すところ(500,750 → 349,914 buffers)まで行った。
# その利得の請求書がこの実習だ。マッピングドキュメント §T-8 後半には手順だけが書かれ、数値が空いていた。
#
# ただし「インデックスを増やすと TPS が落ちる」という結論は半分しか正しくない。この実習はそれより正確なものを測る —
# **どのインデックスが落とすのか。**
#
#   PostgreSQL の HOT(Heap Only Tuple): UPDATE が**インデックスに含まれるカラムを一つも触らず**
#   同じページに新しいバージョンを置ければ、インデックスを更新しない。
#   pgbench の tpcb-like は pgbench_accounts の abalance だけを UPDATE する。したがって:
#     · (filler) インデックス   — 更新されないカラム。HOT を壊さない。
#     · (abalance) インデックス — 更新されるカラム。**HOT が壊れる。**
#   そして一度壊れると**その行のすべてのインデックス**が新しいエントリを受け取らなければならない。
#   → インデックスの個数ではなく「更新カラムを含んでいるか」が先だ。個数はその次の問題だ。
#
# 測るもの: TPS / HOT 比率 / トランザクションあたりの WAL バイト / インデックスサイズ。
#   WAL も一緒に測る理由: TPS の低下は結果であり、HOT が壊れて**インデックス更新が WAL に載ること**が
#   原因だ。原因指標が一緒に動くのを見てこそ因果を主張できる(§T-0)。
#
# 使い方:
#   ./t8-dml-cost.sh              # 全部 (scale=10 で約 20分 — 大半が VACUUM FULL だ)
#   ROUNDS=3 ./t8-dml-cost.sh     # ラウンド数(デフォルト 2)。ラウンドごとに条件を**交互に**回す
#   SECS=20   ./t8-dml-cost.sh    # 条件あたりの負荷時間(デフォルト 45秒 — 下の理由で短くしてはいけない)
#   CLIENTS=8 ./t8-dml-cost.sh
#   ONLY=2 ./t8-dml-cost.sh       # ②(fillfactor) 節のみ
#
#   ①は「どのインデックスが壊すか」、②は「HOT のもう一つの前提(空き領域)」、
#   ③は「そのコストがいつ TPS に現れるか」だ。③がこの実習の結論を決める。
#
# 前提条件: pgbench バイナリ。pgbench_lab DB がなければ作って -s 10 でロードする。
set -uo pipefail

ROUNDS="${ROUNDS:-2}"
# デフォルト 45秒 — 12秒ではこの実習が成り立たない。ページあたりの更新が 5回を超えないと
# FPI の比率が下がらず「FPI 除外」列が信号を含まない。実測(scale=10):
#   SECS=6  (ページあたり 0.88回): FPI除外 319 → 403 → 377 → 481 B  ← ②が③より大きい(話が逆)
#   SECS=45 (ページあたり 9.2回) : FPI除外 401 → 417 → 571 → 800 B  ← 単調増加、意図した形
SECS="${SECS:-45}"
CLIENTS="${CLIENTS:-8}"
JOBS="${JOBS:-4}"
SCALE="${SCALE:-10}"
ONLY="${ONLY:-123}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
export PGPASSWORD="${PGPASSWORD:-tuner}"
PGUSER_="${PGUSER:-tuner}"
DB=pgbench_lab

want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
# 二つの比率が「事実上同じか」 — 絶対差 2%p 以内なら同じとみなす。
# (HOT 比率は 0.1 と 0.2 のような小さい値も、68 と 70 のような大きい値も来るので相対比は合わない。)
near2() { [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ "$1" != "?" ] && [ "$2" != "?" ] && \
          awk -v a="$1" -v b="$2" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(d<=2)}'; }

# pgbench はコンテナ経路でも使える(postgres イメージに入っている) — 下の pg_precheck が見る。
# クライアントはホストにあることも、コンテナ内にだけあることもある。ないまま放っておくと
# psql 呼び出しが全部空値を返し、その空値が**別の診断に化ける** —
# 実際 "psql: command not found" の後に「lineitem にインデックスがありません」が出て、
# ユーザーが無事な DB に index を回し直した。だからここで分岐しておき、
# 下の pg_precheck が「クライアントなし」と「接続不可」と「インデックスなし」を区別して伝える。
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
    echo "  [中断] psql も docker もありません。どちらか一つ:"
    echo "         sudo apt install postgresql-client"
    echo "         docker compose -f docker/docker-compose.yml up -d postgres"
    exit 1
  fi
  # この時点で sql() はまだ定義前のことがある(スクリプトごとに順序が違う)。
  # 定義されているほうを選んで直接叩いてみる。
  local ok=""
  if declare -f PSQL >/dev/null 2>&1; then ok=$(PSQL -tAc "SELECT 1" 2>/dev/null)
  elif declare -f q >/dev/null 2>&1;    then ok=$(q "SELECT 1" 2>/dev/null); fi
  if ! printf %s "$ok" | grep -q 1; then
    echo "  [中断] PostgreSQL に接続できません (経路: $PG_VIA)。"
    [ "$PG_VIA" = docker ] && echo "         docker start $CONTAINER   # コンテナ名が違うなら CONTAINER=... で与える"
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

# 準備段階用 — 失敗を握りつぶさない。黙って回らなかった準備段階は測定を丸ごと無意味にする。
qx() { local o; o=$(q "$1"); case "$o" in *ERROR*) echo "  [中断] 準備段階の失敗: $1"; echo "         $o"; exit 1;; esac; }
# postgres DB に接続する別ヘルパーもラッパーを通す必要がある — ここだけ直接呼ぶとクライアントが
# ない環境で黙って空値を返す。
if [ "$PG_VIA" = host ]; then
  qp() { psql -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" -d postgres -X -q -tAc "$1" 2>&1; }
else
  qp() { docker exec -i -e PGPASSWORD=tuner "$CONTAINER" psql -U "$PGUSER_" -d postgres -X -q -tAc "$1" 2>&1; }
fi

# 準備 — なければ作る。あれば触らない。
if [ "$(qp "SELECT count(*) FROM pg_database WHERE datname='$DB'")" != "1" ]; then
  echo "pgbench_lab を作る (-s $SCALE)"
  qp "CREATE DATABASE $DB OWNER $PGUSER_" >/dev/null
fi
NACC=$(q "SELECT count(*) FROM pgbench_accounts" 2>/dev/null)
case "$NACC" in ''|*[!0-9]*) NACC=0;; esac
if [ "$NACC" -lt 1000 ]; then
  echo "pgbench_accounts をロードする (-s $SCALE, 約 3秒)"
  PGBENCH -i -s "$SCALE" -q "$DB" 2>&1 | tail -1
  NACC=$(q "SELECT count(*) FROM pgbench_accounts")
fi

# ── 規模ガード ─────────────────────────────────────────────────────────
# **このスクリプトのコストはベンチマークではなく VACUUM FULL が決める。**
# measure() が毎回テーブルを丸ごと書き直す(fillfactor を適用するには再書き込みが必要だ)。
# 呼び出し回数は ① ROUNDS×4 + ② ROUNDS×3 + ③ ROUNDS×4×2 = ROUNDS×15 だ。
# ROUNDS=2 なら 30回。テーブルが大きければこれがそのまま時間になる。
#
# 再書き込み速度は機械によって 3倍ほど違う。二つの実測を持っている:
#   · 152MB(scale=10) / 2,457ms                        →  61 MB/s
#   · 約 30GB(scale=2000) / 167秒 (pg_stat_statements) → 180 MB/s
# だから一つの数字ではなく**範囲**で伝える。一つの値だけを出すと間違った数字を出すことになる。
#
# そして VACUUM FULL が measure() のすべてではない — scale=2000 の実行で 1回あたり約 8.5分のうち
# VACUUM FULL が 2.8分(約 40%)で、残りはインデックス構築・ベンチマーク・ANALYZE だ。
# 下の推定は VACUUM FULL の分だけを見積もるので**下限**として読むこと。
VF_FAST=180                                 # MB/s, 速い機械
VF_RATE=60                                  # MB/s, 遅い機械 (上限時間の計算用)
NPER=0
want 1 && NPER=$(( NPER + 4 ))      # ① 条件 4個
want 2 && NPER=$(( NPER + 3 ))      # ② fillfactor 3個
want 3 && NPER=$(( NPER + 8 ))      # ③ クライアント 4段階 × 条件 2個
NMEAS=$(( ROUNDS * NPER ))
TOTMB=$(q "SELECT round(pg_total_relation_size('pgbench_accounts')/1048576.0)" 2>/dev/null)
case "$TOTMB" in ''|*[!0-9]*) TOTMB=0;; esac
if [ "$TOTMB" -gt 0 ] && [ "${NMEAS:-0}" -gt 0 ]; then
  EST=$(( TOTMB * NMEAS / VF_RATE ))        # 秒 (遅い機械基準)
  ESTF=$(( TOTMB * NMEAS / VF_FAST ))       # 秒 (速い機械基準)
  if [ "$EST" -gt 1800 ] && [ "${FORCE:-0}" != "1" ]; then
    echo "  [中断] pgbench_accounts が ${TOTMB}MB ある(行 ${NACC})。"
    echo "         このスクリプトは measure() ごとに **VACUUM FULL** でテーブルを丸ごと書き直す。"
    echo "         今の設定(ROUNDS=$ROUNDS, ONLY=$ONLY)だと **${NMEAS}回** 書き直す。"
    echo "         書き直しだけで **約 $(( ESTF / 60 ))~$(( EST / 60 ))分** かかる(機械の書き込み速度 180~60MB/s の実測範囲)。"
    echo "         これは**下限**だ — 実測で VACUUM FULL は measure() 時間の約 40% で、"
    echo "         残りはインデックス構築・ベンチマーク(${SECS}秒×${NMEAS})・ANALYZE だ。"
    echo
    echo "         しかもこの規模では**測定そのものが崩れる。** 決め手になる値は"
    echo "         **ページあたりの更新回数 = tps × SECS ÷ ヒープページ数** だ。"
    echo "         ここではヒープだけで $(( TOTMB * 8 / 10 ))MB を超えるのでページが数百万枚あり、"
    echo "         ${SECS}秒の負荷ではページあたり 1回にまったく届かない。すると"
    echo "           · すべての変更がそのページの最初の変更になり WAL がほぼ全部 FPI になり"
    echo "             (「FPI 除外」列が大きな二数の差になり負数まで出る)"
    echo "           · ページに死んだタプルの空きができず HOT も 0% 付近まで落ちる"
    echo "         実測: scale=10 でページあたり 0.88回 → HOT 42.0% / FPI 比率 94.8%、"
    echo "               ページあたり 6.6回 → HOT 89.1% / FPI 比率 71.8%。"
    echo
    echo "         小さい規模で測ること — この実習が見せようとしているもの(HOT, fillfactor, WAL)は"
    echo "         規模ではなく**更新カラムとページの余裕**が決める:"
    echo "           dropdb pgbench_lab && SCALE=10 $0      # 100万行 (SECS デフォルト 45秒)"
    echo "         今の規模のまま強行するなら: FORCE=1 $0"
    exit 1
  fi
fi

# 実験用インデックスだけを消す(主キーは残す)。
clean_idx() {
  for i in $(q "SELECT indexname FROM pg_indexes
                 WHERE tablename='pgbench_accounts' AND indexname LIKE 'x_%'"); do
    q "DROP INDEX IF EXISTS $i" >/dev/null
  done
}
FF_ORIG=$(q "SELECT coalesce((SELECT option_value FROM pg_options_to_table(reloptions)
                               WHERE option_name='fillfactor'), '100')
              FROM pg_class WHERE relname='pgbench_accounts'")

cleanup() {
  clean_idx
  q "ALTER TABLE pgbench_accounts SET (fillfactor=${FF_ORIG:-100})" >/dev/null
  q "TRUNCATE pgbench_history" >/dev/null
}
trap cleanup EXIT

idx_size() { q "SELECT pg_size_pretty(coalesce(sum(pg_relation_size(indexrelid)),0))
                 FROM pg_stat_user_indexes WHERE relname='pgbench_accounts'"; }

# 一条件 1回の測定。
# 条件の間に VACUUM FULL を回して**前の条件が残した膨張を引き継がない** —
# そうしないと後に来る条件が不利になり、その差をインデックスのせいと取り違える(§T-0 原則 6)。
measure() {
  # VACUUM は**単独で送る必要がある。** 他の文と一つの -c にまとめると psql が暗黙のトランザクションで
  # 包むので "VACUUM cannot run inside a transaction block" で拒否される —
  # ところが >/dev/null で握りつぶすと黙って回らず、前の条件の膨張が後の条件にそのまま渡る。
  # (このスクリプトを最初に回したとき実際にそうなった。だから qx で失敗を表に出す。)
  qx "TRUNCATE pgbench_history"
  qx "VACUUM FULL pgbench_accounts"
  qx "ANALYZE pgbench_accounts"
  # **チェックポイントを固定する。** チェックポイント直後の各ページの最初の変更はフルページイメージ(FPI)を
  # WAL に丸ごと載せる(8KB)。チェックポイントが測定区間内にかかるかどうかで UPDATE あたりの WAL が
  # 6倍まで揺れる — 最初に測ったら ②が 3037B、測り直したら 432B が出て気づいた。
  # ここで一度回してすべての条件が同じ地点から出発するようにし、FPI を別に報告する。
  qx "CHECKPOINT"
  q "SELECT pg_stat_reset_single_table_counters('pgbench_accounts'::regclass)" >/dev/null
  q "SELECT pg_stat_reset_shared('wal')" >/dev/null
  local tps
  tps=$(PGBENCH -c "$CLIENTS" -j "$JOBS" -T "$SECS" "$DB" 2>&1 \
        | grep -oE "tps = [0-9.]+" | head -1 | grep -oE "[0-9.]+")
  # tps|HOT比率|UPDATEあたりの WAL 全体|そのうち FPI を除いたレコード分
  #
  # FPI(フルページイメージ)をなぜ除くのか — チェックポイント直後の各ページの最初の変更は 8KB を丸ごと
  # 載せる。上で CHECKPOINT を固定したので、その分がすべての条件に**同じだけ**大きく付き
  # (ここでは WAL の約 90%)、肝心のインデックス維持コストを覆い隠してしまう。
  # 除いて残るものが「この UPDATE が実際に記録した変更量」だ。
  #
  # **この引き算には限界がある。** wal_fpi は「枚数」でありバイトではない。PostgreSQL は
  # FPI を書くときページ中央の空き領域(hole)を除いて載せる。だから wal_fpi*8192 は
  # 実際の FPI バイトの**上限**で、常に少し過大評価だ。
  # 普段は無害だが、FPI 比率が 100% に近づくと「ほぼ同じ二数の差」になり
  # 過大評価分が信号より大きくなる — **実際に負数が出た**(全体 16084B / 除外 -338B)。
  # その条件は規模が大きく更新が散らばるときに来る: 毎回の UPDATE が新しいヒープページ + 新しいインデックス
  # リーフに触れて両方 FPI になるので、UPDATE あたり FPI 2枚(16384B)がそのまま WAL 全体になる。
  # だから FPI 比率も一緒に返し、下の表がそれを見て判断する。
  q "SELECT round(${tps:-0}::numeric,0) || '|' ||
            coalesce(round(100.0*t.n_tup_hot_upd/NULLIF(t.n_tup_upd,0),1)::text,'?') || '|' ||
            coalesce(round(w.wal_bytes / NULLIF(t.n_tup_upd,0))::text,'?') || '|' ||
            coalesce(round((w.wal_bytes - w.wal_fpi::bigint*8192) / NULLIF(t.n_tup_upd,0))::text,'?') || '|' ||
            coalesce(round(100.0*w.wal_fpi::bigint*8192 / NULLIF(w.wal_bytes,0),1)::text,'?')
       FROM pg_stat_user_tables t, pg_stat_wal w WHERE t.relname='pgbench_accounts'"
}

# ラベル幅合わせ — このコンテナはロケールが UTF-8 ではないので printf がバイトを数える。
dispw() { local b k; b=$(printf %s "$1" | wc -c); k=$(printf %s "$1" | LC_ALL=C tr -dc '\200-\277' | wc -c)
          echo $(( b - k / 2 )); }
padr()  { local n; n=$(dispw "$1"); printf "%s" "$1"; while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; }
padl()  { local n; n=$(dispw "$1"); while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; printf "%s" "$1"; }

# 複数ラウンドの最大 TPS(=干渉が最も少なかった回)と、その回の HOT/WAL を一緒に残す。
# 平均ではなく最大を使う理由は §T-0 と同じ — 遅いほうはノイズが混じったほうだ。
declare -A BEST_T BEST_H BEST_W BEST_F BEST_P

echo "§T-8 後半 — インデックスの書き込みコスト (HOT が壊れる地点)"
echo "  pgbench_accounts ${NACC}行 / クライアント ${CLIENTS} / 条件ごとに ${SECS}秒 × ${ROUNDS}ラウンド (交互)"
echo "  fillfactor=$FF_ORIG"
echo

# ══════════════════════════════════════════════════════════════════════
if want 1; then
# 条件定義: ラベル|インデックス DDL(複数なら ; で)
CONDS=(
 "① 基準 (主キーのみ)|"
 "② + (filler) — 更新されないカラム|CREATE INDEX x_f ON pgbench_accounts(filler)"
 "③ + (abalance) — 更新されるカラム|CREATE INDEX x_a ON pgbench_accounts(abalance)"
 "④ ドキュメントの3個すべて|CREATE INDEX x_a ON pgbench_accounts(abalance); CREATE INDEX x_ba ON pgbench_accounts(bid,abalance); CREATE INDEX x_f ON pgbench_accounts(filler)"
)
echo "── ① どのインデックスが TPS を落とすのか ──"
echo
for r in $(seq 1 "$ROUNDS"); do
  for c in "${CONDS[@]}"; do
    L="${c%%|*}"; DDL="${c#*|}"
    clean_idx
    [ -n "$DDL" ] && q "$DDL" >/dev/null
    R=$(measure); IFS='|' read -r T H W F P <<<"$R"
    prev="${BEST_T[$L]:-0}"
    if awk -v a="$T" -v b="$prev" 'BEGIN{exit !(a>b)}'; then
      BEST_T[$L]="$T"; BEST_H[$L]="$H"; BEST_W[$L]="$W"; BEST_F[$L]="$F"; BEST_P[$L]="$P"
    fi
    printf "."
  done
done
echo; echo
printf "  %s%10s %9s %13s %13s %8s %9s\n" "$(padr 条件 38)" "$(padl TPS 10)" "$(padl HOT比率 9)" "$(padl "UPDATEあたりWAL" 13)" "$(padl "FPI 除外" 13)" "$(padl "FPI比率" 8)" "$(padl インデックス 9)"
printf "  %s\n" "--------------------------------------------------------------------------------------------------"
BASE=""
for c in "${CONDS[@]}"; do
  L="${c%%|*}"; DDL="${c#*|}"
  clean_idx; [ -n "$DDL" ] && q "$DDL" >/dev/null
  SZ=$(idx_size)
  [ -z "$BASE" ] && BASE="${BEST_T[$L]}"
  REL=$(awk -v a="${BEST_T[$L]:-0}" -v b="$BASE" 'BEGIN{ if(b>0) printf "%.2fx", a/b }')
  printf "  %s%10s %8s%% %11s B %11s B %7s%% %9s  %s\n" "$(padr "$L" 38)" \
     "${BEST_T[$L]:-?}" "${BEST_H[$L]:-?}" "${BEST_W[$L]:-?}" "${BEST_F[$L]:-?}" "${BEST_P[$L]:-?}" "$SZ" "$REL"
done
clean_idx
echo
L1="① 基準 (主キーのみ)"; L2="② + (filler) — 更新されないカラム"
L3="③ + (abalance) — 更新されるカラム"; L4="④ ドキュメントの3個すべて"
H1="${BEST_H[$L1]:-?}"; H2="${BEST_H[$L2]:-?}"; H3="${BEST_H[$L3]:-?}"
P1="${BEST_P[$L1]:-0}"; F1="${BEST_F[$L1]:-0}"; F2="${BEST_F[$L2]:-0}"
echo "  読み方 —"
# 「基準線ですでに HOT でなかった分(約 1/3)」と決め打ちしていた。それは小さい scale の値で、
# 2億行では基準線の HOT が 0.1% だった — 1/3 ではなくほぼ全部がすでに HOT でなかった。
# 基準線の HOT を測って伝える。
NONHOT=$(awk -v h="$H1" 'BEGIN{ if(h=="?") print "?"; else printf "%.0f", 100-h }')
echo "   · 基準線(①)の HOT は **${H1}%** だ — つまり UPDATE の ${NONHOT}% がすでに HOT ではない。"
echo "     この値が下の二項目の前提だ(②で fillfactor によってこれを動かす)。"
if [ "$H2" = "$H1" ] || near2 "$H2" "$H1"; then
  echo "   · ②はインデックスを一つ増やしたのに**HOT 比率が動かない**(${H1}% → ${H2}%)。"
  echo "     UPDATE が filler に触れず HOT を壊さないからだ。"
  echo "     「インデックスの個数」だけでは説明できない。"
else
  echo "   · ②で HOT が ${H1}% → ${H2}% に動いた — filler は更新カラムではないのにそうなら"
  echo "     インデックスのせいではなくページの余裕が変わったのだ(②節を見ること)。"
fi
echo "     ただしタダではない — すでに HOT でなかった ${NONHOT}% の UPDATE については、このインデックスも"
echo "     更新対象だ。**壊すことと上乗せされることは違う。**"
echo "   · ③はインデックス数が②と同じなのに HOT が **${H3}% に崩れる。** abalance が更新カラムだからだ。"
echo "   · ④は③に二つを上乗せしたものだ。一度 HOT が壊れると**その行のすべてのインデックス**が"
echo "     新しいエントリを受け取るので、②ではわずかだった (filler) の分がここでは丸ごと付く。"
# **FPI 比率が 100% に近いと「FPI 除外」列は信号を含められない。**
# wal_fpi は枚数でありバイトではない。PostgreSQL は FPI でページの空き領域を除いて載せる
# ため wal_fpi*8192 は上限だ。ほぼ同じ二数を引くとその過大評価分だけが残り、実際に
# 負数が出た。そのときは列を信号とは言わない。
# **FPI 比率と HOT 比率を同時に決める変数は規模ではなく「ページあたりの更新回数」だ。**
# 同じページを何度も叩くと (a) 最初の変更だけが FPI なので FPI 比率が下がり、
# (b) ページ内に死んだタプルの空きができて HOT が生き返る。
# 実測(scale=10, ヒープ 23,256 ページ, 基準条件):
#   SECS=6  → ページあたり 0.88回 : HOT 42.0% / FPI 比率 94.8% / FPI除外 316B
#   SECS=45 → ページあたり 6.6回  : HOT 89.1% / FPI 比率 71.8% / FPI除外 401B
# scale=2000・SECS=12 はページあたり 0.004回で、そこでは HOT 0.1% / FPI 比率 100%(負数)が出た。
# だからこの値を出し、低ければ SECS を上げろと伝える — 規模を減らすのと同じ効果だ。
RELP=$(q "SELECT relpages FROM pg_class WHERE relname='pgbench_accounts'")
case "$RELP" in ''|*[!0-9]*) RELP=0;; esac
UPP=$(awk -v t="${BEST_T[$L1]:-0}" -v s="$SECS" -v p="$RELP" \
      'BEGIN{ if(p>0) printf "%.2f", t*s/p; else printf "?" }')
echo "   · **ページあたりの更新 ${UPP}回** (基準 ${BEST_T[$L1]:-?} tps × ${SECS}秒 ÷ ヒープ ${RELP} ページ)。"
echo "     この値が HOT 比率と FPI 比率を**両方とも**決める — 同じページを何度も叩いてこそ"
echo "     (a) 最初の変更だけが FPI になり (b) ページ内に空きができて HOT が生きる。"
# 5回を超えなければ必要な SECS を逆算して出す。「もっと長く回せ」より数字を出すほうがよい。
if awk -v u="$UPP" 'BEGIN{exit !(u!="?" && u+0<5)}'; then
  NEED=$(awk -v t="${BEST_T[$L1]:-0}" -v p="$RELP" 'BEGIN{ if(t>0) printf "%d", (5*p/t)+1; else printf "?" }')
  echo "     ⚠️ **5回に届かない。** この規模で 5回を超えるには **SECS=${NEED}** 以上が必要だ:"
  echo "       SECS=${NEED} $0"
  echo "     短く測ると①の表が条件の差ではなく「ページに初めて触れるコスト」を測ることになる。"
fi
if awk -v p="$P1" 'BEGIN{exit !(p+0>=95)}'; then
  echo "   · ⚠️ **「FPI 除外」列を信じるな — WAL の ${P1}% が FPI だ。**"
  echo "     wal_fpi は枚数でありバイトではなく、PostgreSQL は FPI でページの空き領域を"
  echo "     除いて載せる。だから wal_fpi×8192 は**上限**で、常に少し過大評価だ。"
  echo "     FPI がほぼ全部なら引き算が「ほぼ同じ二数の差」になり、その誤差だけが残る"
  echo "     (基準線 ${F1}B — 負数ならそれが証拠だ)。この実行では**HOT 比率だけ**を見ること。"
  echo "     → 直し方: **SECS を増やせ**(ページあたりの更新を 5回以上に)。規模を減らしても同じだ。"
elif awk -v p="$P1" 'BEGIN{exit !(p+0>=85)}'; then
  echo "   · ※ FPI 比率が ${P1}% と高い。「FPI 除外」(基準線 ${F1}B)が WAL 全体の $(awk -v f="$F1" -v w="${BEST_W[$L1]:-1}" 'BEGIN{printf "%.0f%%", f*100/w}') にすぎず"
  echo "     条件間の差をノイズと切り分けにくい。**SECS を増やして見直すこと** —"
  echo "     実測で SECS 6→45(ページあたり 0.88→6.6回)で FPI 比率が 94.8%→71.8% に下がった。"
else
  echo "   · **FPI 除外列がこの実習の信号だ**(FPI 比率 ${P1}%)。WAL 全体はチェックポイント直後の"
  echo "     フルページイメージが相当部分を占めて条件の差を覆い隠す。除くとインデックス"
  echo "     維持コストが見えてくる — 基準 ${F1}B 対 ② ${F2}B。"
  echo "     (TPS の低下は結果であり、インデックス更新が WAL に載ることが原因だ — 原因指標が先に動く。)"
fi
echo
echo "  → §T-8 本編の結論をこう磨く: **インデックスをこれ以上作るなではなく、"
echo "     更新されるカラムをインデックスに入れるときだけ書き込みコストを別に計算せよ。**"
echo "     §T-8 の複合インデックス (l_orderkey, l_shipdate) は両方とも事実上不変なので、この請求書はない。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② HOT の前提 — 同じページに空きがなければならない ──"
echo
echo "  HOT には「インデックスカラムに触れない」以外にもう一つ条件がある: **新しいバージョンが同じページに**"
echo "  入らなければならない。空きがなければ別のページに行き、そうなるとインデックスを直す必要がある。"
echo "  pgbench が作るテーブルは fillfactor=100 だ — 空きを残さない。"
echo
printf "  %s%10s %10s %14s\n" "$(padr 条件 40)" "$(padl TPS 10)" "$(padl HOT比率 10)" "$(padl "UPDATEあたりWAL" 14)"
printf "  %s\n" "-----------------------------------------------------------------------"
for ff in 100 90 70; do
  clean_idx
  q "ALTER TABLE pgbench_accounts SET (fillfactor=$ff)" >/dev/null
  BT=0; BH="?"; BW="?"
  for r in $(seq 1 "$ROUNDS"); do
    R=$(measure); IFS='|' read -r T H W F P <<<"$R"
    awk -v a="$T" -v b="$BT" 'BEGIN{exit !(a>b)}' && { BT="$T"; BH="$H"; BW="$W"; }
  done
  printf "  %s%10s %9s%% %11s B\n" "$(padr "fillfactor=$ff (インデックスなし)" 40)" "$BT" "$BH" "$BW"
  [ "$ff" = 100 ] && FF100_H="$BH"
done
q "ALTER TABLE pgbench_accounts SET (fillfactor=${FF_ORIG:-100})" >/dev/null
echo
echo "  fillfactor を下げるとテーブルが大きくなる代わりに HOT が生き返る — **空間を払って書き込みを買う。**"
echo "  そしてこの軸は①と違って**飽和がある。** 100→90 で HOT が上がりきれば、70 までさらに下げても"
echo "  残る利得はない。空間を倍払っても買えるものがないということだ。"
echo
# 「①の HOT が ~68% だった / 1/3 がすでに HOT でなかった」と決め打ちしていた。
# 2億行の実行では基準線の HOT が 0.1% だった — 1/3 ではなくほぼ全部だ。
# ①が回っていればその値を、回っていなければ②の fillfactor=100 の行を使う。
BH100="${BEST_H[① 基準 (主キーのみ)]:-${FF100_H:-?}}"
echo "  この節は①の基準線も説明する — ①の HOT が 100% でないのは"
echo "  pgbench のデフォルト fillfactor=100 のせいだ(この実行の基準線 HOT: ${BH100}%)。"
echo "  だから②の (filler) インデックスは完全にタダではなかった:"
echo "  **すでに HOT でなかった UPDATE はそのインデックスも更新しなければならない。**"
echo "  その分は規模によって大きく変わる — 行が多く更新が散らばるほど 100% に近づく。"
echo "  **fillfactor を先に直せば②のコストも一緒に消える** — 二つの軸は独立ではない。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ そのコストはいつ TPS に現れるのか ──"
echo
echo "  インデックスが HOT を壊し WAL を増やすことは①で見た。そのコストが **TPS には**"
echo "  どれだけ映るかがこの節の主題だ。ボトルネックが別の場所にあれば全体指標が局所的な変化を"
echo "  飲み込む(Millsap 8章)。負荷を上げてボトルネックを移せば現れるかを見る。"
echo
DDL3="CREATE INDEX x_a ON pgbench_accounts(abalance); CREATE INDEX x_ba ON pgbench_accounts(bid,abalance); CREATE INDEX x_f ON pgbench_accounts(filler)"
printf "  %s%12s %12s %10s %14s\n" "$(padr "同時クライアント" 18)" "$(padl 基準 12)" "$(padl インデックス3個 12)" "$(padl 倍率 10)" "$(padl "基準のばらつき" 14)"
printf "  %s\n" "-------------------------------------------------------------------------"
CLIST3="${CLIST3:-8 16 32 64}"
declare -A RAT3 DEV3
C1=""
for c in $CLIST3; do
  CLIENTS="$c"; A=0; B=0; Amin=""; AH=""; AW=""; BH=""; BW=""
  # ラウンドごとに二つの条件を**交互に**回す。一つの条件をまとめて測ると時間帯のドリフトが混じる。
  # そして基準条件のラウンド間の**ばらつき**も一緒に残す — 条件の差がその幅の中なら
  # 「差がある」と言えないからだ。倍率だけを出すとノイズを発見と読むことになる。
  #
  # TPS 以外に HOT・WAL も受け取っておく。以前は measure() の最初の欄だけを使い残りを捨てたうえで、
  # 下の結論で "HOT は 68->0、WAL は +75" を**決め打ち**して語っていた。それは別の
  # 機械・別の回の数字で、この実行の表とずれていても知る術がなかった。
  for r in $(seq 1 "$ROUNDS"); do
    clean_idx;                       x=$(measure); IFS='|' read -r xt xh xw xf xp <<<"$x"
    if awk -v a="$xt" -v b="$A" 'BEGIN{exit !(a>b)}'; then A="$xt"; AH="$xh"; AW="$xw"; fi
    { [ -z "$Amin" ] || awk -v a="$xt" -v b="$Amin" 'BEGIN{exit !(a<b)}'; } && Amin="$xt"
    clean_idx; q "$DDL3" >/dev/null;  y=$(measure); IFS='|' read -r yt yh yw yf yp <<<"$y"
    if awk -v a="$yt" -v b="$B" 'BEGIN{exit !(a>b)}'; then B="$yt"; BH="$yh"; BW="$yw"; fi
  done
  RAT3[$c]=$(awk -v a="$A" -v b="$B" 'BEGIN{ if(a>0) printf "%.2f", b/a; else printf "0" }')
  DEV3[$c]=$(awk -v hi="$A" -v lo="${Amin:-0}" 'BEGIN{ if(lo>0) printf "%.0f", 100*(hi-lo)/hi; else printf "0" }')
  # 最初の段階の HOT・WAL を残す — ③だけ回しても(ONLY=3) この節の中で照合できなければならない。
  if [ -z "$C1" ]; then C1="$c"; C1AH="$AH"; C1AW="$AW"; C1BH="$BH"; C1BW="$BW"; fi
  printf "  %s%12s %12s %10s %14s\n" "$(padr "clients=$c" 18)" "$A" "$B" \
    "${RAT3[$c]}x" "±${DEV3[$c]}%"
done
clean_idx
echo
echo "  CPU $(nproc 2>/dev/null || echo '?') 個の機械だ。**倍率を右側のばらつきと並べて読むこと** —"
echo "  差がばらつきの中なら「差がある」とは言えない。"
echo
# ── 以下はすべて上の表から取り出す。 ──
# 以前は「4回回した結果 … 0.89~0.93 … ±1% → ±10% … HOT は 68%→0%」をそのまま
# 決め打ちしていた。別の機械・別の回の話で、この実行の表とずれていても誰も気づかない。
if [ "${ROUNDS:-1}" -lt 2 ]; then
  echo "  [注意] ROUNDS=$ROUNDS なので「基準のばらつき」列は全部 ±0% だ — 最大と最小が**同じ一つの値**だからだ。"
  echo "  測定が安定しているという意味**ではなく**ノイズの幅が分からないという意味だ。下の判定はその分だけ暫定的だ。"
  echo "  幅まで見るには ROUNDS=3 以上で測り直すこと。"
  echo
fi
LOC=""; LOR=""; HIR=""; MONO=1; PREV=""
for c in $CLIST3; do
  r="${RAT3[$c]}"
  if [ -z "$LOR" ] || awk -v a="$r" -v b="$LOR" 'BEGIN{exit !(a<b)}'; then LOR="$r"; LOC="$c"; fi
  if [ -z "$HIR" ] || awk -v a="$r" -v b="$HIR" 'BEGIN{exit !(a>b)}'; then HIR="$r"; fi
  if [ -n "$PREV" ] && awk -v a="$r" -v b="$PREV" 'BEGIN{exit !(a>b+0.02)}'; then MONO=0; fi
  PREV="$r"
done
DROP=$(awk -v r="${LOR:-1}" 'BEGIN{printf "%.0f", (1-r)*100}')
DEVL="${DEV3[${LOC:-0}]:-0}"
# 最低倍率一つで結論を出すと、跳ねた一点が発見になる。中央値も一緒に取り出しておく。
MEDR=$(for c in $CLIST3; do echo "${RAT3[$c]}"; done | sort -n | awk '
  {a[NR]=$1}
  END{ if(NR==0)      printf "1"
       else if(NR%2)  printf "%.2f", a[(NR+1)/2]
       else           printf "%.2f", (a[NR/2]+a[NR/2+1])/2 }')
MDROP=$(awk -v r="${MEDR:-1}" 'BEGIN{printf "%.0f", (1-r)*100}')
SPREAD=$(awk -v h="${HIR:-1}" -v l="${LOR:-1}" 'BEGIN{printf "%.0f", (h-l)*100}')
echo "  この実行での倍率の幅は ${LOR}x(clients=$LOC) ~ ${HIR}x、中央値 ${MEDR}x だ。"
# 判定の順序が重要だ。まず「ノイズの幅の中か」を見て、その後でやっと傾向を語る。
# 順序を逆にしたら「単調に下がった — 負荷を上げたら現れた」のすぐ下に
# 「差があるとは言えない」が付く自己矛盾の段落が出た。
# そして**単調なだけでは足りない** — 1.00 → 0.99 も単調だ。幅も一緒に見る。
INNOISE=0
if [ "${ROUNDS:-1}" -ge 2 ] && [ "${DEVL:-0}" -gt 0 ] && [ "${DROP:-0}" -le "${DEVL:-0}" ]; then INNOISE=1; fi
if [ "$INNOISE" = "1" ]; then
  echo "  最大の低下 ${DROP}%(clients=$LOC) でさえその地点の基準ばらつき ±${DEVL}% の中だ —"
  echo "  **「差がある」とは言えない。** 傾向を語る段階ではない。"
  REPR="$MDROP"; REPW="中央値基準"
elif [ "$MONO" = "1" ] && [ "${SPREAD:-0}" -ge 5 ]; then
  echo "  クライアントが増えるほど倍率が単調に下がり、幅も ${SPREAD}%p ある —"
  echo "  負荷を上げたらコストが TPS 側に現れた。"
  REPR="$DROP"; REPW="最悪の地点(clients=$LOC)基準"
elif [ "$MONO" = "1" ]; then
  echo "  順序は単調だが幅が ${SPREAD}%p しかない — **クライアントを変えても倍率が"
  echo "  意味のあるほど動かなかった。** 単調という言葉を傾向と読んではいけない。"
  REPR="$MDROP"; REPW="中央値基準"
else
  echo "  クライアント順に下がってはいない — **傾向とは読めない。** 倍率の上下は"
  echo "  インデックスではなくスケジューリング・キャッシュの状態を見ているのかもしれない。"
  REPR="$MDROP"; REPW="中央値基準"
  if awk -v m="${MEDR:-1}" -v l="${LOR:-1}" 'BEGIN{exit !(m-l>0.1)}'; then
    echo "  clients=$LOC の一点だけが ${LOR}x に跳ねる — **一点を傾向とは読まない。**"
    if [ "${ROUNDS:-1}" -lt 2 ]; then
      echo "  ROUNDS=$ROUNDS なので、その一回がノイズかを見分ける方法がこの実行にはない。"
    fi
  fi
fi
echo
# 同じ条件で HOT・WAL はどれだけ動いたか — TPS と並べてこそ「飲み込む」と言える。
HOTD=$(awk -v a="${C1AH:-0}" -v b="${C1BH:-0}" 'BEGIN{printf "%.0f", a-b}')
WALD=$(awk -v a="${C1AW:-0}" -v b="${C1BW:-0}" 'BEGIN{ if(a>0) printf "%+.0f", (b-a)*100/a; else printf "?" }')
TL=$(awk -v r="${RAT3[${C1:-0}]:-1}" 'BEGIN{printf "%.0f", (1-r)*100}')
echo "  → clients=$C1 で何がどれだけ動いたか:"
echo "     HOT 比率 ${C1AH:-?}% → ${C1BH:-?}%  ·  UPDATE あたり WAL ${C1AW:-?}B → ${C1BW:-?}B (${WALD}%)  ·  TPS は ${TL}% 低下。"
# HOT が動かなければ「飲み込む」も「映った」も言えない — 比較する局所的な変化がない。
# 更新カラム(abalance)を含むインデックスを三つも載せて HOT がそのままなら前提が崩れている。
if [ "${HOTD:-0}" -le 2 ]; then
  echo "     ところが HOT が ${C1AH:-?}% → ${C1BH:-?}% と**ほとんど動かなかった。**"
  echo "     abalance を含むインデックスを載せたのに HOT がそのままなら、この節の前提が成り立っていない —"
  echo "     比較する局所的な変化がないので「飲み込む」も「映った」も言えない。"
  echo "     ①・②も一緒に回して(ONLY=123) ページあたりの更新回数と fillfactor からまず確認すること。"
elif [ "${REPR:-0}" -lt "$(( HOTD / 3 ))" ]; then
  echo "     HOT は ${HOTD}%p 崩れたのに TPS は ${REPW} ${REPR}% だ。"
  echo "     **全体指標が局所的な変化を飲み込んだのだ(Millsap 8章)。** 「TPS は落ちませんでしたよ」は"
  echo "     測定ではなく**指標の選び間違い**だ。"
else
  echo "     この実行では TPS にも ${REPW} ${REPR}% が映った — clients=$C1 では ${TL}% だった。"
  echo "     **それでも TPS が先に動いたわけではない。** 先に・より大きく動いたのは HOT(${HOTD}%p)と"
  echo "     WAL(${WALD}%)で、TPS はボトルネックを移した後でやっと付いてきた。"
fi
echo "     インデックスの請求書は HOT 比率と WAL に記される。そこを見なければならない。"
echo
fi

echo "まとめ: インデックスの書き込みコストは**個数ではなく更新カラムを含むか**から始まる。"
echo "  EXPLAIN には出ない — pg_stat_user_tables の n_tup_hot_upd / n_tup_upd で見る。"
echo
echo "  実験インデックスを消した。残った x_* インデックス: $(q "SELECT count(*) FROM pg_indexes
       WHERE tablename='pgbench_accounts' AND indexname LIKE 'x\\_%'")  (0 であるべき)"
echo "  fillfactor = $(q "SELECT coalesce((SELECT option_value FROM pg_options_to_table(reloptions)
       WHERE option_name='fillfactor'),'100') FROM pg_class WHERE relname='pgbench_accounts'")  (元は $FF_ORIG)"
