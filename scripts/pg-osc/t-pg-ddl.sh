#!/usr/bin/env bash
# §X-3(本の範囲外) 無停止スキーマ変更 — PostgreSQL 版 — INT→BIGINT、ネイティブ vs 手動 expand-contract。
#
# MySQL 版(scripts/mysql-osc)と同じ問いを PostgreSQL で改めて問う。ところが
# PostgreSQL は MySQL と答えが違う:
#
#   - ADD COLUMN(デフォルト値付き)は PG 11+ で**既に無停止**である(デフォルト値をカタログにだけ
#     保存する、テーブル再書き込みなし) — ツール不要という結論が MySQL の
#     ALGORITHM=INSTANT よりもさらに早く(PG 11、2018)来た。
#   - カラム型の変更(INT→BIGINT)は**ほとんどの場合テーブル全体の再書き込み**を要求し、
#     ACCESS EXCLUSIVE ロック(読み取りも止める、MySQL の COPY より強い)をそれが終わる
#     まで取る — この環境で直接確認する。
#   - **PostgreSQL には gh-ost のような既製のオンライン DDL ツールが無い。** 実務で使う
#     標準的な解決策は「新カラム追加(shadow) → トリガーで二重書き込み → バッチでバックフィル →
#     アトミックなカラム入れ替え(RENAME)」を**自分で作る**ことである(GitLab・Shopify などが
#     公開して使っているパターン)。③がそれを実装してバッチサイズ別に測る — gh-ost の
#     チャンクスイープと同じ問いを、ツールだけ手作りにした版である。
#   - replica lag スロットルも同様に**自分で作る** — gh-ost は
#     --throttle-control-replicas でタダで提供するが、PostgreSQL ではバックフィル
#     ループの中に pg_stat_replication の計測を自分で差し込まなければならない。④がそれを
#     行う。
#
# 使い方:
#   ./setup-topology.sh を先に実行してトポロジーを準備しておく。
#   ./t-pg-ddl.sh                  # すべて
#   ONLY=3 ./t-pg-ddl.sh           # 手動バックフィルのバッチスイープのみ
#   BATCHES="100 1000 10000" ./t-pg-ddl.sh
#
# 中断してもコンテナは消さない(_exp-trap.inc)。完全に片付けるなら ./teardown.sh。
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

ONLY="${ONLY:-1234}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
BATCHES="${BATCHES:-100 1000 10000}"
LOADERS="${LOADERS:-4}"
THROTTLE_TIMEOUT="${THROTTLE_TIMEOUT:-450}"
PROBEDIR="${PROBEDIR:-/tmp/pg-osc-scratch/probe}"; mkdir -p "$PROBEDIR"

PG_NET="${PG_NET:-pg-osc-net}"
NUP=$(docker ps --filter "name=^pg-" --format '{{.Names}}' 2>/dev/null | grep -c '^pg-' || true)
if [ "${NUP:-0}" -lt 3 ]; then
  echo "  [中断] トポロジーが無い — 先に ./setup-topology.sh を実行せよ。"
  exit 1
fi

PRIMARY_HOST=127.0.0.1; PRIMARY_PORT=5433
REPLICA1_HOST=127.0.0.1; REPLICA1_PORT=5434
REPLICA2_HOST=127.0.0.1; REPLICA2_PORT=5435
REPLICA1_IP=$(pg_ip pg-replica1)
REPLICA2_IP=$(pg_ip pg-replica2)

if ! command -v psql >/dev/null 2>&1; then
  echo "  [中断] ホストに psql クライアントが無い — 背景負荷の接続に必要である。"
  exit 1
fi
if ! PREFLIGHT=$(PGPASSWORD="$PGPASS" psql -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -d pgosctest -tAc "SELECT 1" 2>&1); then
  echo "  [中断] primary(${PRIMARY_HOST}:${PRIMARY_PORT}) への接続失敗 — 実際のエラー:"
  echo "$PREFLIGHT" | sed 's/^/    /'
  exit 1
fi

ROWS=$(P "SELECT count(*) FROM orders;")
case "$ROWS" in ''|*[!0-9]*) echo "  [中断] orders を読めなかった。"; exit 1;; esac
echo "§X-3 無停止スキーマ変更(PostgreSQL) — INT→BIGINT、ネイティブ vs 手動 expand-contract"
echo "  トポロジー: primary(${PRIMARY_HOST}:${PRIMARY_PORT}) + replica1 正常(${REPLICA1_HOST}:${REPLICA1_PORT}) + replica2 遅延(${REPLICA2_HOST}:${REPLICA2_PORT})"
echo "  orders ${ROWS} 行"
echo

. ./_exp-trap.inc

PSQL_P() { PGPASSWORD="$PGPASS" psql -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -d pgosctest -v ON_ERROR_STOP=1 -Atq "$@"; }

# ══════════════════════════════════════════════════════════════════════
# 背景書き込み負荷 — MySQL 版(§9)で「UPDATE 1 件ごとに新しい接続」がスループットを
# 50〜130/秒に押し潰したのを実測で捕まえた(接続ごとの新規 TCP+認証のオーバーヘッドが
# 実際の負荷より大きくなる)。最初からローダーごとに接続を 1 本開いて再利用する。
#
# ⚠️ ★致命的バグ、実測で発見★(§X-5、オンラインインデックス実験の準備中に
# 発見) — 過去の版は「生成器 | psql | while read」構造だった。これは
# **psql/mysql クライアントが、入力が処理速度より速いとまだ実行されていない
# 複数の statement を一度にサーバーへ送り、その結果もすべて終わった後で
# まとめて吐き出す**ことを見落としていた — その間に実際には数百 ms 詰まっていても
# ログには「ほぼ同時に複数行」と出て空白が消える。ローカル再現(2M 行、
# MySQL の RENAME TABLE で偽の cutover): 実際には 16〜124ms 詰まっていたのに、この
# 構造では毎回「最大空白 0ms」と出た — **完全に隠れていた**。§X-3/§X-2 の
# 「cutover ブロック(ms)」/「書き込みログ最大空白」列はすべてこの max_gap_ms() で
# 取り出した値なので、これまでのその数値(特に gh-ost 6〜11ms、PG CREATE INDEX
# 数 ms)がこのバグにさらされていた — 再検証が必要である。
#
# 直し方: statement ごとに結果を実際に読んで確認してから次の
# statement を送る(`_loader-body.sh`、bash coproc) — 一度に 1 つだけが
# 「飛行中」になるよう強制すればバッチにまとめられようがない。
start_load() {
  local logfile="$1"
  : > "$logfile"
  for i in $(seq 1 "$LOADERS"); do
    LOADER_ROWS="$ROWS" LOADER_HOST="$PRIMARY_HOST" LOADER_PORT="$PRIMARY_PORT" \
    LOADER_PW="$PGPASS" LOADER_IDX="$i" LOADER_LOG="$logfile" \
    setsid ./_loader-body.sh &
    EXP_PIDS="$EXP_PIDS $!"
  done
}
stop_load() { exp_kill_bg; }

verify_load_running() {
  local logfile="$1" before after tps i
  for i in 1 2 3; do
    before=$(wc -l < "$logfile" 2>/dev/null || echo 0)
    sleep 2
    after=$(wc -l < "$logfile" 2>/dev/null || echo 0)
    tps=$(( (after - before) / 2 ))
    if [ "$tps" -gt 0 ]; then
      echo "  背景負荷の確認: ${tps} writes/s (接続 ${LOADERS} 本)"
      return 0
    fi
    echo "  背景負荷の確認: 0 writes/s — 再確認 ${i}/3"
  done
  echo "  [中断] 背景負荷が回っていない — この状態で測ると「書き込みブロック」は無意味である。"
  return 1
}

max_gap_ms() {
  sort -n "$1" | awk '
    NR>1 { d=$1-prev; if (d>max) max=d }
    { prev=$1 }
    END { print max+0 }'
}

restore_to_int() {
  # ②/③/④ は cust_id を変えたまま終わる — 次のセクションが「INT→BIGINT」を再び
  # 測るには元に戻す必要がある。この復元も ② とまったく同じく再書き込みを引き起こすが、測定
  # 区間の外で静かに行う(MySQL 版と同じ理由)。
  PSQL_P -c "ALTER TABLE orders ALTER COLUMN cust_id TYPE INT;" >/dev/null 2>&1
  PSQL_P -c "ALTER TABLE orders DROP COLUMN IF EXISTS cust_id_new, DROP COLUMN IF EXISTS cust_id_old;" >/dev/null 2>&1
  PSQL_P -c "DROP TRIGGER IF EXISTS cust_id_sync ON orders;" >/dev/null 2>&1
  PSQL_P -c "DROP FUNCTION IF EXISTS cust_id_sync_fn();" >/dev/null 2>&1
  # §9 後続5 で autovacuum_enabled=false にして測定するので、次のセクションが
  # その設定を引き継がないよう毎回デフォルト値に戻す。
  PSQL_P -c "ALTER TABLE orders RESET (autovacuum_enabled);" >/dev/null 2>&1
}

echo "現在の cust_id 型: $(P "SELECT data_type FROM information_schema.columns WHERE table_name='orders' AND column_name='cust_id';")"
echo

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① ADD COLUMN DEFAULT — PG 11+ は既に無停止である ──"
LOG="$PROBEDIR/add.log"
start_load "$LOG"
verify_load_running "$LOG" || { stop_load; exit 1; }
PSQL_P -c "ALTER TABLE orders DROP COLUMN IF EXISTS note;" >/dev/null 2>&1
T0=$(date +%s%3N)
PSQL_P -c "ALTER TABLE orders ADD COLUMN note VARCHAR(50) DEFAULT 'x';" >/dev/null
T1=$(date +%s%3N)
sleep 1
stop_load
DUR1=$(( T1 - T0 ))
GAP1=$(max_gap_ms "$LOG")
printf "  ALTER 所要: %sms   書き込みログ最大空白: %sms\n" "$DUR1" "$GAP1"
echo "  → DEFAULT があってもカタログにだけ保存する(PG 11+) — テーブルには触れない。"
echo "    MySQL の ALGORITHM=INSTANT と同じ結論だが、PG は 11(2018)から既にこうだった。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② ALTER COLUMN TYPE INT→BIGINT、ネイティブ — 書き込み(そして読み取りも)が止まる時間 ──"
restore_to_int
LOG="$PROBEDIR/native.log"
start_load "$LOG"
verify_load_running "$LOG" || { stop_load; exit 1; }
echo "  ALTER 開始 (${ROWS} 行を再書き込み)..."
T0=$(date +%s%3N)
PSQL_P -c "ALTER TABLE orders ALTER COLUMN cust_id TYPE BIGINT;" >/dev/null
T1=$(date +%s%3N)
sleep 1
stop_load
DUR2=$(( T1 - T0 ))
GAP2=$(max_gap_ms "$LOG")
printf "  ALTER 所要: %sms (%.1f秒)   書き込みログ最大空白: %sms (%.1f秒)\n" \
  "$DUR2" "$(awk -v d=$DUR2 'BEGIN{print d/1000}')" "$GAP2" "$(awk -v g=$GAP2 'BEGIN{print g/1000}')"
RATIO2=$(awk -v g="$GAP2" -v d="$DUR2" 'BEGIN{ if(d>0) printf "%.0f", g*100/d; else print "?" }')
echo "  → 最大空白が ALTER 全体時間の ${RATIO2}% である — int4→int8 はバイナリ互換では"
echo "    なく、全体の再書き込みが強制される。ACCESS EXCLUSIVE ロックなのでこの区間は SELECT も止まる"
echo "    (MySQL の COPY は書き込みだけを止め、読み取りはできた — PG の方がひどい)。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
# 手動 expand-contract バックフィル — gh-ost がやること(シャドーカラム + トリガーで二重書き込み +
# バッチバックフィル + アトミックな入れ替え)を手で実装する。PostgreSQL にこれをパッケージとして
# 提供する公式ツールが無いこと自体が結論である。
expand_contract_backfill() {
  local batch="$1" throttle_ip="${2:-}" out="$3"
  local ok=1 total=0 lag_ms attempts
  # ⚠️ スロットル待機回数をバッチループの中で毎回 0 にリセットすると、「このバッチだけ
  # 見れば解除されなかった」ではなく「バッチ境界をまたいで断続的にスロットルされる
  # 場合」に累計待機時間が THROTTLE_TIMEOUT を超えても捕まえられない(バッチが
  # 変わるたびにカウンタが新しく始まるため)。壁時計のデッドラインで測って初めてバッチ
  # 境界と無関係に正確になる。
  local deadline=$(( $(date +%s) + THROTTLE_TIMEOUT ))

  # §9 後続5 の実測: 大量バックフィル(数百万行の UPDATE)は dead tuple を autovacuum
  # の閾値を超えて溜め、その autovacuum(VACUUM ANALYZE)が cutover(RENAME)の
  # AccessExclusiveLock と衝突して ~1 秒(deadlock_timeout のデフォルト値、autovacuum
  # が自分自身をキャンセルするまで他のバックエンドを止めるチェック周期)近く
  # 拘束されるのが、cutover が毎回「約 1 秒」に固定されていた本当の原因だった(直接
  # pg_locks を出して確認した — watch-locks.sh)。バックフィルの間は切っておき、
  # cutover が終わった後に手動で有効化して実行する。
  PSQL_P -c "ALTER TABLE orders SET (autovacuum_enabled = false);" >> "$out" 2>&1

  PSQL_P -c "ALTER TABLE orders ADD COLUMN cust_id_new BIGINT;" >> "$out" 2>&1 || return 1
  PSQL_P -c "
    CREATE OR REPLACE FUNCTION cust_id_sync_fn() RETURNS trigger AS \$\$
    BEGIN
      NEW.cust_id_new := NEW.cust_id;
      RETURN NEW;
    END;
    \$\$ LANGUAGE plpgsql;
    CREATE TRIGGER cust_id_sync BEFORE INSERT OR UPDATE ON orders
      FOR EACH ROW EXECUTE FUNCTION cust_id_sync_fn();
  " >> "$out" 2>&1 || return 1

  local maxid; maxid=$(PSQL_P -c "SELECT max(id) FROM orders;")
  local lo=1
  while [ "$lo" -le "$maxid" ]; do
    local hi=$(( lo + batch - 1 ))

    if [ -n "$throttle_ip" ]; then
      attempts=0
      while :; do
        lag_ms=$(P "SELECT COALESCE(EXTRACT(EPOCH FROM replay_lag)*1000, 0)::bigint FROM pg_stat_replication WHERE client_addr='${throttle_ip}';" 2>/dev/null)
        case "$lag_ms" in ''|*[!0-9]*) lag_ms=0;; esac
        [ "$lag_ms" -le 500 ] && break
        attempts=$((attempts+1))
        echo "    [スロットル] replica(${throttle_ip}) lag=${lag_ms}ms > 500ms — 待機 (${attempts} 回目)" >> "$out"
        sleep 1
        if [ "$(date +%s)" -ge "$deadline" ]; then
          echo "  [中断] ${THROTTLE_TIMEOUT} 秒間スロットルが解除されなかった。" >> "$out"
          ok=0
          break 2
        fi
      done
    fi

    PSQL_P -c "UPDATE orders SET cust_id_new = cust_id WHERE id BETWEEN $lo AND $hi AND cust_id_new IS NULL;" >> "$out" 2>&1 || { ok=0; break; }
    total=$((total + batch))
    lo=$((hi + 1))
  done
  [ "$ok" = 1 ] || return 1

  # コミットされないまま残った NULL(バックフィル窓と交差した UPDATE があった場合)を最後にもう一度掃く。
  PSQL_P -c "UPDATE orders SET cust_id_new = cust_id WHERE cust_id_new IS NULL;" >> "$out" 2>&1

  return 0
}

cutover_rename() {
  # ⚠️ 一時期ここに lock_timeout(50ms) + リトライを入れていた — gh-ost 流の戦略を
  # 真似たものだったが、**実測してみると逆効果だった**: cutover が 1,034ms から
  # 29,236〜29,780ms へと約 29 倍悪化した。理由: 背景ローダー 4 個が途切れなく
  # 連続して UPDATE を撃つ状況では 50ms の隙間がほとんど無く、ほぼ
  # 毎回失敗し、PostgreSQL のロック待ち行列は FIFO なので**失敗して引き下がる
  # 試行でさえ、その待機中は後から来る新しい UPDATE を行列に並ばせる** — 「短く
  # 数百回失敗」の累積ブロック時間が「長く 1 回待つ」よりはるかに大きくなった。
  # gh-ost が MySQL でこの戦略で成功するのは MySQL の cutover メカニズム
  # 自体が違うからであって、このリトライパターンを PostgreSQL にそのまま移しても
  # 同じようになる保証は無かった — 仮説が誤りだと実測で確認したので
  # 単純な版に戻す。
  PSQL_P -c "
    BEGIN;
    ALTER TABLE orders RENAME COLUMN cust_id TO cust_id_old;
    ALTER TABLE orders RENAME COLUMN cust_id_new TO cust_id;
    COMMIT;
  "
}

# ── 接続再利用 cutover (§X-3「残差」診断以降に追加) ──────────────────────
# cutover_rename() は毎回新しい psql プロセスで TCP+認証を最初から張り直す
# — ローカル再現(Docker なしの環境、2,000,000 行)で切り分けて測ると、背景負荷があっても
# 同じ接続内での ACCESS EXCLUSIVE ロック待ちは 1ms 未満で、観測された
# 44〜87ms(10M 行)のほぼすべてが「毎回新しい接続を張るコスト」だった。gh-ost は
# バックフィルの間ずっと開いておいた MySQL 接続 1 本を cutover までそのまま使う — その形を
# そのまま真似る: バックフィルが終わる時点で接続を先に開いておき(CT0 測定前)、
# その上で cutover だけを実行する(bash coproc で psql を対話型で起動しておく)。
open_cutover_conn() {
  coproc CUTCONN { PGPASSWORD="$PGPASS" psql -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -d pgosctest -v ON_ERROR_STOP=1 -Atq; }
  CUTCONN_IN=${CUTCONN[1]}
  CUTCONN_OUT=${CUTCONN[0]}
  # ⚠️ coproc は fork するだけですぐ戻る — TCP+認証が終わる前に CT0 を
  # 記録すると、その接続確立時間がそのまま測定区間に混ざり込み「接続再利用」の
  # 意味がなくなる(実測: この待機を入れ忘れて最初に測ったとき 57〜85ms と、修正前と
  # 変わらない値が出た)。接続が実際に応答するまで待ってから CT0 を
  # 記録しなければならない。
  echo "SELECT 'ready';" >&"$CUTCONN_IN"
  while IFS= read -r line <&"$CUTCONN_OUT"; do [ "$line" = "ready" ] && break; done
}
close_cutover_conn() {
  echo '\q' >&"$CUTCONN_IN" 2>/dev/null
  exec {CUTCONN_IN}>&- 2>/dev/null
  wait "$CUTCONN_PID" 2>/dev/null
}
cutover_rename_reuse() {
  local marker="__pgosc_cutover_done_$$__"
  {
    echo "BEGIN;"
    echo "ALTER TABLE orders RENAME COLUMN cust_id TO cust_id_old;"
    echo "ALTER TABLE orders RENAME COLUMN cust_id_new TO cust_id;"
    echo "COMMIT;"
    echo "SELECT '$marker';"
  } >&"$CUTCONN_IN"
  while IFS= read -r line <&"$CUTCONN_OUT"; do
    [ "$line" = "$marker" ] && break
  done
}

if want 3; then
echo "── ③ 手動 expand-contract — バッチサイズ別のバックフィルスループットと cutover ブロッキング ──"
printf "  %-10s %12s %16s %16s\n" "バッチ" "所要(秒)" "cutoverブロック(ms)" "バックフィル行/秒(推定)"
printf "  %s\n" "------------------------------------------------------------------"
FIRST=1
for b in $BATCHES; do
  restore_to_int
  LOG="$PROBEDIR/ec_$b.log"
  OUT="$PROBEDIR/ec_$b.out"
  start_load "$LOG"
  verify_load_running "$LOG" || { stop_load; continue; }
  T0=$(date +%s%3N)
  if ! expand_contract_backfill "$b" "" "$OUT"; then
    echo "  [失敗] batch=$b — バックフィルが完了しなかった。ログ: $OUT"
    tail -5 "$OUT" | sed 's/^/    /'
    stop_load
    continue
  fi
  open_cutover_conn
  CT0=$(date +%s%3N)
  cutover_rename_reuse
  CT1=$(date +%s%3N)
  close_cutover_conn
  T1=$(date +%s%3N)
  # cutover が終わった後に autovacuum を再び有効にして手動で 1 回実行する — これは
  # 「マイグレーションが終わったとみなせる時点」以降の後片付けなので DUR/CUTGAP の測定
  # 区間の外で行う(実運用でも非同期にしてよい作業である)。
  PSQL_P -c "ALTER TABLE orders RESET (autovacuum_enabled); VACUUM ANALYZE orders;" >> "$OUT" 2>&1
  sleep 1
  stop_load
  DUR=$(( T1 - T0 ))
  CUTGAP=$(( CT1 - CT0 ))
  GAP=$(max_gap_ms "$LOG")
  THR=$(awk -v r="$ROWS" -v d="$DUR" 'BEGIN{ if(d>0) printf "%.0f", r*1000/d }')
  printf "  %-10s %12s %16s %16s\n" "$b" "$(awk -v d=$DUR 'BEGIN{printf "%.1f", d/1000}')" "$CUTGAP" "$THR"
  [ "$FIRST" = "1" ] && { FIRST_GAP="$GAP"; FIRST=0; }
done
echo
if [ -n "${GAP2:-}" ]; then
  echo "  → ネイティブ ALTER TYPE の書き込み空白 ${GAP2}ms に対し、手動バックフィルの cutover(RENAME)"
  echo "    ブロッキングは桁が違う — RENAME はカタログだけを変えるメタデータ操作である。"
  echo "    gh-ost がバイナリ 1 つで自動でやってくれることを、PG ではトリガー+バッチ UPDATE+"
  echo "    RENAME を自分で組んで初めて同じ形になる、というのがこのセクションの結論である。"
fi
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 4; then
echo "── ④ replica lag スロットル — 対照群(正常 replica1) vs 処置群(遅延 replica2) ──"
restore_to_int
R2LAG_RAW=$(R2 "SELECT now() - pg_last_xact_replay_timestamp();" 2>/dev/null)
echo "  replica2 の現在の遅延: ${R2LAG_RAW:-?} (recovery_min_apply_delay で人為的に生成)"
echo

echo "  [対照群] throttle-check=replica1(遅延なし), max-lag=500ms"
LOG="$PROBEDIR/throttle_ctrl.log"; OUT="$PROBEDIR/throttle_ctrl.out"
start_load "$LOG"; verify_load_running "$LOG" || { stop_load; exit 1; }
T0=$(date +%s%3N)
expand_contract_backfill 10000 "$REPLICA1_IP" "$OUT"
RC_CTRL=$?
T1=$(date +%s%3N)
stop_load
DUR_CTRL=$(( T1 - T0 ))
DONE_CTRL=$([ "$RC_CTRL" -eq 0 ] && echo 1 || echo 0)
THROTTLE_LINES_CTRL=$(grep -c "\[スロットル\]" "$OUT" 2>/dev/null); THROTTLE_LINES_CTRL=${THROTTLE_LINES_CTRL:-0}
echo "  対照群: ${DUR_CTRL}ms 所要、完了=$([ "$DONE_CTRL" -ge 1 ] && echo はい || echo いいえ)、実際のスロットル ${THROTTLE_LINES_CTRL} 行"
if [ "$DONE_CTRL" = 1 ]; then
  cutover_rename >/dev/null 2>&1
  PSQL_P -c "ALTER TABLE orders RESET (autovacuum_enabled); VACUUM ANALYZE orders;" >/dev/null 2>&1
fi
restore_to_int

echo
echo "  [処置群] throttle-check=replica2(遅延), max-lag=500ms"
LOG="$PROBEDIR/throttle_treat.log"; OUT="$PROBEDIR/throttle_treat.out"
start_load "$LOG"; verify_load_running "$LOG" || { stop_load; exit 1; }
T0=$(date +%s%3N)
expand_contract_backfill 10000 "$REPLICA2_IP" "$OUT"
RC_TREAT=$?
T1=$(date +%s%3N)
stop_load
DUR_TREAT=$(( T1 - T0 ))
DONE_TREAT=$([ "$RC_TREAT" -eq 0 ] && echo 1 || echo 0)
THROTTLE_LINES_TREAT=$(grep -c "\[スロットル\]" "$OUT" 2>/dev/null); THROTTLE_LINES_TREAT=${THROTTLE_LINES_TREAT:-0}
echo "  処置群: ${DUR_TREAT}ms 所要(タイムアウト ${THROTTLE_TIMEOUT}s 以内に $([ "$DONE_TREAT" -ge 1 ] && echo 完了 || echo 未完了))、実際のスロットル ${THROTTLE_LINES_TREAT} 行"
if [ "$DONE_TREAT" = 1 ]; then
  cutover_rename >/dev/null 2>&1
  PSQL_P -c "ALTER TABLE orders RESET (autovacuum_enabled); VACUUM ANALYZE orders;" >/dev/null 2>&1
fi
echo
if [ "${THROTTLE_LINES_TREAT:-0}" -gt "${THROTTLE_LINES_CTRL:-0}" ] && [ "$DONE_TREAT" -lt 1 ]; then
  echo "  → 対照群は完了し(スロットル ${THROTTLE_LINES_CTRL} 行)、処置群は ${THROTTLE_TIMEOUT} 秒以内に"
  echo "    終わらなかった(スロットル ${THROTTLE_LINES_TREAT} 行) — 同じ変更、同じ負荷なのに replica lag だけが"
  echo "    違う。gh-ost と違い、このスロットルはすべて手で組んだものである — PostgreSQL は"
  echo "    この安全装置をタダではくれない、というのがこのセクションの結論である。"
else
  echo "  [注意] 期待した対比が出なかった — ログを直接見よ: $PROBEDIR/throttle_ctrl.out, $PROBEDIR/throttle_treat.out"
fi
restore_to_int
echo
fi

LAB_DONE=1
echo "後片付け: 実験テーブル(orders)は cust_id=INT の状態で残しておく。"
echo "  トポロジーを完全に片付けるには: ./teardown.sh"
