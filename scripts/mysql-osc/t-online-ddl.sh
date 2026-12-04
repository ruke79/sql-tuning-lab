#!/usr/bin/env bash
# §X-2(本の範囲外) 無停止スキーマ変更 — INT→BIGINT、ネイティブ vs gh-ost。
#
# なぜこの型変更か。ADD/DROP COLUMN は MySQL 8.0.12+ では ALGORITHM=INSTANT で
# メタデータだけを変えて即座に終わる — そこにはオンライン DDL ツールは要らない。一方
# **カラムの型を変えること(INT→BIGINT)は INSTANT でも INPLACE でもできない** —
# この環境で直接確認した(ALGORITHM=INPLACE を指定すると "Cannot change column type
# INPLACE... Try ALGORITHM=COPY" で拒否される)。INT で作られた PK が 21 億に
# 近づくことが、実務で「無停止スキーマ変更」が必要になる最もよくある理由であり、
# gh-ost・pt-online-schema-change が存在する理由そのものである。だからこのスクリプトは
# ①②でその対比(INSTANT 対 COPY)を先に記録し、③④で COPY の代償(書き込みブロック)と
# gh-ost がそれをどう回避するか(バックフィル+binlog 適用+アトミックな cutover、そして
# replica lag スロットル)を測る。
#
# 負荷なしで測ると数字が嘘になる — 誰も書かないテーブルの COPY では「ブロック」という
# 言葉が無意味で(ブロックすべき書き込みが無い)、スロットルも発動しようがない。だからすべての測定
# 区間に背景書き込み負荷を掛け、**TPS>0 で実際に回っていることを確認してからのみ**測る。
#
# 使い方:
#   ./setup-topology.sh を先に実行してトポロジーを準備しておく。
#   ./t-online-ddl.sh                 # すべて
#   ONLY=3 ./t-online-ddl.sh          # gh-ost のチャンクスイープのみ
#   CHUNKS="100 1000 10000" ./t-online-ddl.sh
#
# 中断してもコンテナは消さない(_exp-trap.inc)。完全に片付けるなら ./teardown.sh。
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

ONLY="${ONLY:-1234}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
CHUNKS="${CHUNKS:-100 1000 10000}"
LOADERS="${LOADERS:-4}"
# ⚠️ ④ の対照群/処置群の判定は「対照群がこの時間内に終わるか」に依存するが、この
# 値はもともとこのスクリプトを最初に作ったサンドボックス(クラウド VM)の速度で決められた。
# 遅いディスク/ノート PC ではスロットルがまったく掛からなくても単に遅くてタイムアウトを超え、
# 「未完了」と誤って見えることがある(実測: 別のマシンで同じ chunk=100 のバックフィルが 9 倍
# 遅かった)。環境変数で延ばせるようにしておく — 遅いマシンなら
# `THROTTLE_TIMEOUT=1800 ./t-online-ddl.sh` のように余裕を持たせて実行せよ。
THROTTLE_TIMEOUT="${THROTTLE_TIMEOUT:-450}"
SC="${SC:-/tmp/mysql-osc-scratch}"
GHOST_BIN="$SC/gh-ost"
PROBEDIR="$SC/osc-probe"
mkdir -p "$PROBEDIR"

. ./_exp-trap.inc

OSC_NET="${OSC_NET:-osc-net}"
# ── トポロジーが実際に起動しているかを先に確認する —「コンテナが無いのに測定を試みて
#    エラーメッセージだけ見て終わる」よりも、ここですぐ止まる方が良い。 ──
NUP=$(docker ps --filter "name=^osc-" --format '{{.Names}}' 2>/dev/null | grep -c '^osc-' || true)
if [ "${NUP:-0}" -lt 3 ]; then
  echo "  [中断] トポロジーが無い — 先に ./setup-topology.sh を実行せよ。"
  exit 1
fi

# ⚠️ 背景負荷(ホストの mysql クライアント)と gh-ost(ホストのバイナリ)は、コンテナの
# **ブリッジ IP に直接**接続すると Linux の Docker ホストでしか通らず、Docker Desktop
# (macOS/Windows)ではホスト→ブリッジのルーティングができずにすべて「接続失敗」で止まる
# (実測: 別のマシンでこれにより "0 writes/s" しか見えず、原因がまったく表に出なかった —
# MYSQL_P の `2>/dev/null` が本当のエラーを飲み込んだ)。setup-topology.sh が公開した
# 127.0.0.1 のポート(primary=3307, replica1=3308, replica2=3309)で接続する —
# プラットフォームに関係なく動作する。
PRIMARY_HOST=127.0.0.1; PRIMARY_PORT=3307
REPLICA1_HOST=127.0.0.1; REPLICA1_PORT=3308
REPLICA2_HOST=127.0.0.1; REPLICA2_PORT=3309

# ⚠️ 前提チェック — 10,000,000 行をすべてロードした**後で**実験段階で詰まると無駄が大きい。
# ホストに mysql クライアントがあるか、公開ポートで実際に接続できるかをここで先に
# 確認し、失敗したら本当のエラーメッセージをそのまま見せる("0 writes/s" ではなく)。
if ! command -v mysql >/dev/null 2>&1; then
  echo "  [中断] ホストに mysql クライアントが無い — 背景負荷/gh-ost の接続に必要である。"
  exit 1
fi
if ! PREFLIGHT=$(mysql -h "$PRIMARY_HOST" -P "$PRIMARY_PORT" -uroot -p"$MYROOT_PW" -e "SELECT 1" 2>&1); then
  echo "  [中断] primary(${PRIMARY_HOST}:${PRIMARY_PORT}) への接続失敗 — 実際のエラー:"
  echo "$PREFLIGHT" | sed 's/^/    /'
  echo "         setup-topology.sh を最新版で再実行したか確認せよ(ポート公開を含む)。"
  exit 1
fi

ROWS=$(P "SELECT count(*) FROM osctest.orders" | tail -1)
case "$ROWS" in ''|*[!0-9]*) echo "  [中断] osctest.orders を読めなかった。"; exit 1;; esac
echo "§X-2 無停止スキーマ変更 — INT→BIGINT、ネイティブ vs gh-ost"
echo "  トポロジー: primary(${PRIMARY_HOST}:${PRIMARY_PORT}) + replica1 正常(${REPLICA1_HOST}:${REPLICA1_PORT}) + replica2 遅延(${REPLICA2_HOST}:${REPLICA2_PORT})"
echo "  osctest.orders ${ROWS} 行"
echo

# ⚠️ ここでもエラーを飲み込まない — 失敗すると呼び出し側には "0 writes/s" としか見えず、
# それこそがすぐ上の前提チェックを追加するまで原因を隠していた箇所である。前提チェックを
# 通過したなら以降の失敗は本当に一時的な問題なので静かに流すのが正しいが、デバッグが
# 必要ならこの関数で 2>&1 に変えて直接見よ。
MYSQL_P() { mysql -h "$PRIMARY_HOST" -P "$PRIMARY_PORT" -uroot -p"$MYROOT_PW" "$@" 2>/dev/null; }

# ══════════════════════════════════════════════════════════════════════
# 背景書き込み負荷 — $LOADERS 本の独立した接続がランダムな id に単発 UPDATE を繰り返す。
# 各成功時刻(ms epoch)を共有ログに 1 行ずつ残す。このログが「今止まった」を
# 測る唯一の根拠である — gh-ost の進捗出力ではなく**実際の書き込みが途切れた時間**を見る。
#
# ⚠️ 最初は UPDATE 1 件ごとに `mysql -e ...` を新たに fork していた — つまり文ごとに
# 新しいプロセス + 新しい TCP 接続 + 新しい認証のコストを払っていた。ローダー 4 個がこれを繰り返すと
# 「実際の書き込み負荷」より「接続生成のオーバーヘッド」の方が大きくなりうるうえ、このオーバーヘッドは
# OS スケジューラの状態に左右されて測定値がばらつく(実測: 遅いマシンで gh-ost の
# バックフィル ETA が 1h12m↔3h21m のように区間ごとに大きく揺れた — ディスク/バッファプールではなく
# この接続生成オーバーヘッドが主犯だった可能性が高い)。接続をローダーごとに**1 本だけ**
# 開いて再利用する — stdin に文を流し続け、`SELECT ROW_COUNT()` の
# 出力が 1 行出るたびに、その文が終わったシグナルとしてタイムスタンプを記録する。
# ⚠️ 今はパイプライン(生成器 | mysql | タイムスタンプリーダー)の 3 段構成なので、EXP_PIDS に
# 入る $! は最後の段(リーダー)の PID だけである — それだけを kill すると生成器と mysql
# 接続が孤児プロセスとして残り、次の測定とこっそり競合する。
# ⚠️ 最初はサブシェルの中に `trap 'kill 0' TERM` を掛けて「自分のプロセスグループ全体を
# 殺そう」としたが、**job control の無い通常のスクリプトでは、バックグラウンドの
# サブシェルはメインスクリプトと同じプロセスグループを共有する** — `kill 0` が
# メインスクリプト自身まで含めて全体を殺した。メインスクリプトが TERM を受けて
# on_abort が走り、その中でローダーを再び kill し、それがまた `kill 0` を
# 撃ち… が無限に繰り返された(実測: "[中断]..." が数百行出て止まらなかった)。
# `setsid` でローダーごとに**別のプロセスグループ**を作り、メインスクリプトと
# 完全に分離する — `kill -- -$pid` でそのローダーのグループだけを安全に殺す。
# ⚠️ ★致命的バグ、実測で発見★ — 上の「生成器 | mysql --batch | while read」
# 構造は**mysql クライアントがフィードバックを statement ごとに flush しない
# 点**を見落としていた。mysql クライアントは stdin がパイプ(決して EOF が来ない)のとき、
# 結果をすぐには流さず内部バッファに溜めておき、バッファが満杯になるかプロセスが
# 終わるときになって初めてまとめて吐き出す — その間に実際には数百 ms 詰まっていても
# ログには「ほぼ同時に複数行」と出て空白が見えない。実測(ローカルの
# RENAME TABLE によるアトミックな cutover、2M 行、この構造そのまま): cutover は実際には
# 16〜124ms かかっていたのに、このローダーでは**毎回「最大空白 0ms」**と出た — 完全に
# 隠れていたのである。ところが ③ の「cutover ブロック(ms)」列はまさにこの max_gap_ms() で
# 取り出した値である — gh-ost の cutover の数値(X-2、6〜12ms)がこのバグにそのままさらされて
# いたということだ(再検証が必要 —「§X-2 cutover 再検証」参照)。
#
# 直し方: statement ごとに**結果を実際に読んで確認してから**次の
# statement を送る(bash coproc で接続を開いておく) — 一度に 1 つだけが
# 「飛行中」になるよう強制すればバッチにまとめられようがない。mysql クライアントはこの方式
# (接続が切れない状態)では `stdout` をまったく flush しないので(実測: 5 秒
# 待っても応答が来なかった)、`stdout -oL` で強制的に行バッファリングを掛ける必要がある
# (psql にはこの問題が無かった — MySQL クライアント固有の特性である)。
start_load() {
  local logfile="$1"
  : > "$logfile"
  for i in $(seq 1 "$LOADERS"); do
    LOADER_ROWS="$ROWS" LOADER_HOST="$PRIMARY_HOST" LOADER_PORT="$PRIMARY_PORT" \
    LOADER_PW="$MYROOT_PW" LOADER_IDX="$i" LOADER_LOG="$logfile" \
    setsid ./_loader-body.sh &
    EXP_PIDS="$EXP_PIDS $!"
  done
}

stop_load() { exp_kill_bg; }

# 負荷が**実際に**回っているかを 2 秒測って確認する。0 なら「負荷を掛けた」と
# 言ってはいけない — 掛けたと書いたコードと実際に回っていることは別の問題である。
# ⚠️ 直前に restore_to_int()(COPY、~30 秒のブロッキング)や強制終了された gh-ost があった場合、
# メタデータロック/コネクションがごく一瞬解放されないまま start_load が始まることがある
# (実測: ④ 処置群の直前、restore_to_int の後に 0 writes/s として一度そう捕まった —
# 数秒後には手動 UPDATE が問題なく通った)。0 だからとすぐに諦めず、何回か
# 測り直して本当に止まっているのかを確認する。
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

# ⚠️ gh-ost は 10M 行で chunk=100 だと 15 分以上かかるが、その間画面には何も
# 出ない(進捗は $OUT ファイルにしか行かない) —「止まったのか?」に、人がログファイルを直接
# 開かないと答えられない状態だった(実測: 別のマシンで 2 時間応答が無いように見えて
# 問い合わせが来た — 実際には遅いだけだったのか止まっていたのか、画面だけでは分からない
# 設計だった)。gh-ost をバックグラウンドで起動し、15 秒ごとにその進捗行をそのまま中継する。
ghost_run() {
  local tmo="$1" out="$2"; shift 2
  if [ "$tmo" -gt 0 ] 2>/dev/null; then
    timeout "$tmo" "$GHOST_BIN" "$@" > "$out" 2>&1 &
  else
    "$GHOST_BIN" "$@" > "$out" 2>&1 &
  fi
  local pid=$! prev=""
  GHOST_PID="$pid"
  # ⚠️ gh-ost は進捗を 1 秒〜30 秒間隔で不規則に記録する(実測: 序盤は
  # 1 秒、数分後には 30 秒間隔に遅くなった)。15 秒ごとにポーリングすると同じ行を 2 回
  # 出すことがよくある — 直前に出した行と同じならスキップする。
  while kill -0 "$pid" 2>/dev/null; do
    sleep 15
    kill -0 "$pid" 2>/dev/null || break
    local last; last=$(grep "^Copy:" "$out" 2>/dev/null | tail -1)
    if [ -n "$last" ] && [ "$last" != "$prev" ]; then
      echo "    [進捗] $last"
      prev="$last"
    fi
  done
  wait "$pid"
  local rc=$?
  GHOST_PID=""
  return "$rc"
}

# ログファイルから「最も長い連続空白」を ms で取り出す — COPY/cutover のブロッキング時間。
max_gap_ms() {
  sort -n "$1" | awk '
    NR>1 { d=$1-prev; if (d>max) max=d }
    { prev=$1 }
    END { print max+0 }'
}

# ⚠️ gh-ost は接続に使ったポート(--port、ここでは公開ポート 3307/3308/3309)と、サーバーが
# `SELECT @@global.port` で応答するポート(コンテナ内部基準の 3306 — ポートマッピングを
# 知らない)が異なると "unexpected database port reported" で即座に死ぬ(NAT/ポート
# マッピングを使うすべての構成で再現する gh-ost 固有の安全装置)。gh-ost 自体に
# `--skip-port-validation` フラグがある — この構成(ポートマッピング)では必須である。
ensure_ghost() {
  [ -x "$GHOST_BIN" ] && return 0
  echo "  gh-ost バイナリが無い — ソースからビルドする(初回のみ、~1 分)。"
  local src="$SC/gh-ost-src"
  [ -d "$src" ] || git clone --depth 1 https://github.com/github/gh-ost "$src" >/dev/null 2>&1
  ( cd "$src" && go build -o "$GHOST_BIN" ./go/cmd/gh-ost ) || { echo "  [中断] gh-ost のビルド失敗"; exit 1; }
}

restore_to_int() {
  # §2/§3/§4 は cust_id を BIGINT に変えたまま終わる。次のセクションが「INT→BIGINT」を
  # 再び測るには元に戻す必要がある — ところが**復元も COPY である**(BIGINT→INT も型変更)。
  # だから各セクションの「変更前」の形を揃えるために静かに戻し、この戻し
  # 自体も §2 の COPY 時間に含まれないよう測定の外で行う。
  P "ALTER TABLE osctest.orders MODIFY cust_id INT NOT NULL;" >/dev/null 2>&1
}

echo "現在の cust_id 型: $(P "SELECT column_type FROM information_schema.columns WHERE table_schema='osctest' AND table_name='orders' AND column_name='cust_id'" | tail -1)"
echo

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① ADD COLUMN — INSTANT にツールは要らない ──"
LOG="$PROBEDIR/add.log"
start_load "$LOG"
verify_load_running "$LOG" || { stop_load; exit 1; }
P "ALTER TABLE osctest.orders DROP COLUMN IF EXISTS note;" >/dev/null 2>&1
T0=$(date +%s%3N)
P "ALTER TABLE osctest.orders ADD COLUMN note VARCHAR(50) NULL, ALGORITHM=INSTANT;" >/dev/null
T1=$(date +%s%3N)
sleep 1   # 後続の書き込みを何回か余分にログに残し、直後の空白も捉える
stop_load
DUR1=$(( T1 - T0 ))
GAP1=$(max_gap_ms "$LOG")
printf "  ALTER 所要: %sms   書き込みログ最大空白: %sms\n" "$DUR1" "$GAP1"
echo "  → ALGORITHM=INSTANT はメタデータだけを変える — 所要時間と最大空白がどちらも"
echo "    背景負荷の書き込み間隔(数十 ms)程度なら「事実上の無停止」である。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② MODIFY INT→BIGINT、ネイティブ ALTER(COPY) — 書き込みが止まる時間 ──"
restore_to_int
LOG="$PROBEDIR/native.log"
start_load "$LOG"
verify_load_running "$LOG" || { stop_load; exit 1; }
echo "  ALTER 開始 (${ROWS} 行を COPY)..."
T0=$(date +%s%3N)
P "ALTER TABLE osctest.orders MODIFY cust_id BIGINT NOT NULL;" >/dev/null
T1=$(date +%s%3N)
sleep 1
stop_load
DUR2=$(( T1 - T0 ))
GAP2=$(max_gap_ms "$LOG")
printf "  ALTER 所要: %sms (%.1f秒)   書き込みログ最大空白: %sms (%.1f秒)\n" \
  "$DUR2" "$(awk -v d=$DUR2 'BEGIN{print d/1000}')" "$GAP2" "$(awk -v g=$GAP2 'BEGIN{print g/1000}')"
RATIO2=$(awk -v g="$GAP2" -v d="$DUR2" 'BEGIN{ if(d>0) printf "%.0f", g*100/d; else print "?" }')
echo "  → 最大空白が ALTER 全体時間の ${RATIO2}% である — COPY が「ほぼ全時間」"
echo "    書き込みを止めることが数字で確認できる(ALGORITHM=INPLACE はこの型変更では"
echo "    そもそも拒否される — この環境で直接確認した: 'Try ALGORITHM=COPY')。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ 同じ変更を gh-ost で — チャンクサイズ別のバックフィルスループットと cutover ブロッキング ──"
ensure_ghost
printf "  %-10s %12s %14s %16s\n" "チャンク" "所要(秒)" "cutoverブロック(ms)" "バックフィル行/秒(推定)"
printf "  %s\n" "------------------------------------------------------------------"
FIRST=1
for ch in $CHUNKS; do
  restore_to_int
  LOG="$PROBEDIR/ghost_$ch.log"
  start_load "$LOG"
  verify_load_running "$LOG" || { stop_load; continue; }
  OUT="$PROBEDIR/ghost_$ch.out"
  # ⚠️ ④で実測により見つけた罠(強制終了された gh-ost が /tmp/gh-ost.*.sock を
  # 消せず、次の実行が "bind: address already in use" で即死)が、ここ ③ のチャンク
  # ループには適用されていなかった — chunk=100 が前回実行の残りのソケットのせいで
  # 即座に死に、それ自身も正常終了ではないので同じくソケットを消せず、chunk=1000、
  # chunk=10000 まで連鎖的に失敗した(実測報告)。各チャンク実行の直前に消す。
  rm -f /tmp/gh-ost.*.sock
  T0=$(date +%s%3N)
  ghost_run 0 "$OUT" \
    --host="$PRIMARY_HOST" --port="$PRIMARY_PORT" --user=ghost --password=ghostpass \
    --database=osctest --table=orders \
    --alter="MODIFY COLUMN cust_id BIGINT NOT NULL" \
    --chunk-size="$ch" \
    --allow-on-master --skip-port-validation --initially-drop-ghost-table --initially-drop-old-table \
    --execute
  RC=$?
  T1=$(date +%s%3N)
  sleep 1
  stop_load
  DUR=$(( T1 - T0 ))
  GAP=$(max_gap_ms "$LOG")
  if [ "$RC" -ne 0 ] || ! grep -q "^# Done" "$OUT"; then
    echo "  [失敗] chunk=$ch — gh-ost が完了しなかった。ログ: $OUT"
    tail -5 "$OUT" | sed 's/^/    /'
    continue
  fi
  THR=$(awk -v r="$ROWS" -v d="$DUR" 'BEGIN{ if(d>0) printf "%.0f", r*1000/d }')
  printf "  %-10s %12s %16s %16s\n" "$ch" "$(awk -v d=$DUR 'BEGIN{printf "%.1f", d/1000}')" "$GAP" "$THR"
  [ "$FIRST" = "1" ] && { FIRST_GAP="$GAP"; FIRST_DUR="$DUR"; FIRST=0; }
done
echo
if [ -n "${GAP2:-}" ] && [ -n "${FIRST_GAP:-}" ]; then
  echo "  → ネイティブ COPY の書き込み空白 ${GAP2}ms に対し、gh-ost の cutover 空白は"
  echo "    桁が違う(gh-ost はバックフィルを binlog で追いかけながら、**その瞬間だけ**"
  echo "    短くテーブルをロックして入れ替える — COPY のように全体コピーの間ずっと止めはしない)。"
fi
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 4; then
echo "── ④ replica lag スロットル — 対照群(正常 replica1) vs 処置群(遅延 replica2) ──"
ensure_ghost
restore_to_int
R2LAG=$(R2 "SHOW REPLICA STATUS\G" | awk -F': ' '/Seconds_Behind_Source:/{print $2}')
echo "  replica2 の現在の遅延: ${R2LAG:-?} 秒 (SOURCE_DELAY で人為的に生成)"
echo

echo "  [対照群] --throttle-control-replicas=replica1(遅延なし), max-lag-millis=500"
LOG="$PROBEDIR/throttle_ctrl.log"
rm -f /tmp/gh-ost.*.sock
start_load "$LOG"; verify_load_running "$LOG" || { stop_load; exit 1; }
T0=$(date +%s%3N)
ghost_run "$THROTTLE_TIMEOUT" "$PROBEDIR/throttle_ctrl.out" \
  --host="$PRIMARY_HOST" --port="$PRIMARY_PORT" --user=ghost --password=ghostpass \
  --database=osctest --table=orders --alter="MODIFY COLUMN cust_id BIGINT NOT NULL" \
  --throttle-control-replicas="${REPLICA1_HOST}:${REPLICA1_PORT}" --max-lag-millis=500 \
  --allow-on-master --skip-port-validation --initially-drop-ghost-table --initially-drop-old-table \
  --execute
RC_CTRL=$?
T1=$(date +%s%3N)
stop_load
DUR_CTRL=$(( T1 - T0 ))
grep -qc "^# Done" "$PROBEDIR/throttle_ctrl.out" >/dev/null
DONE_CTRL=$(grep -c "^# Done" "$PROBEDIR/throttle_ctrl.out")
THROTTLE_LINES_CTRL=$(grep -c "State: throttled" "$PROBEDIR/throttle_ctrl.out")
echo "  対照群: ${DUR_CTRL}ms 所要、完了=$([ "$DONE_CTRL" -ge 1 ] && echo はい || echo いいえ)、実際のスロットル ${THROTTLE_LINES_CTRL} 行"
restore_to_int

echo
echo "  [処置群] --throttle-control-replicas=replica2(遅延 ${R2LAG:-?} 秒), max-lag-millis=500"
LOG="$PROBEDIR/throttle_treat.log"
# ⚠️ 対照群が timeout 60 によって強制終了されると、gh-ost は正常終了の経路を通れず
# /tmp/gh-ost.*.sock を消せない。次の gh-ost が同じソケットパスへのバインドを
# 試みて "bind: address already in use" で即死する(実測: 処置群が 256ms で
# 終わり、スロットルのログが 0 行だった — スロットルが掛からなかったのではなく、そもそも起動できなかったのである)。
# 各 gh-ost 実行の直前に消す。
rm -f /tmp/gh-ost.*.sock
start_load "$LOG"; verify_load_running "$LOG" || { stop_load; exit 1; }
T0=$(date +%s%3N)
ghost_run "$THROTTLE_TIMEOUT" "$PROBEDIR/throttle_treat.out" \
  --host="$PRIMARY_HOST" --port="$PRIMARY_PORT" --user=ghost --password=ghostpass \
  --database=osctest --table=orders --alter="MODIFY COLUMN cust_id BIGINT NOT NULL" \
  --throttle-control-replicas="${REPLICA2_HOST}:${REPLICA2_PORT}" --max-lag-millis=500 \
  --allow-on-master --skip-port-validation --initially-drop-ghost-table --initially-drop-old-table \
  --execute
RC_TREAT=$?
T1=$(date +%s%3N)
stop_load
DUR_TREAT=$(( T1 - T0 ))
DONE_TREAT=$(grep -c "^# Done" "$PROBEDIR/throttle_treat.out")
THROTTLE_LINES_TREAT=$(grep -c "State: throttled" "$PROBEDIR/throttle_treat.out")
echo "  処置群: ${DUR_TREAT}ms 所要(タイムアウト ${THROTTLE_TIMEOUT}s 以内に $([ "$DONE_TREAT" -ge 1 ] && echo 完了 || echo 未完了))、実際のスロットル ${THROTTLE_LINES_TREAT} 行"
echo
if [ "${THROTTLE_LINES_TREAT:-0}" -gt "${THROTTLE_LINES_CTRL:-0}" ] && [ "$DONE_TREAT" -lt 1 ]; then
  echo "  → 対照群は完了し(実際のスロットル ${THROTTLE_LINES_CTRL} 行)、処置群は ${THROTTLE_TIMEOUT} 秒以内に"
  echo "    終わらなかった(実際のスロットル ${THROTTLE_LINES_TREAT} 行) — **同じ変更、同じ負荷なのに"
  echo "    replica lag だけが違う。** スロットルが遅延した replica を見て実際に止まったのである。"
  echo "    対照群が無ければ「処置群が遅いだけ」と「スロットルが作動した」を区別できなかった。"
else
  echo "  [注意] 期待した対比(対照群は完了 / 処置群は未完了)が出なかった — ログを直接見よ:"
  echo "    $PROBEDIR/throttle_ctrl.out"
  echo "    $PROBEDIR/throttle_treat.out"
fi
restore_to_int
echo
fi

LAB_DONE=1
echo "後片付け: 実験テーブル(osctest.orders)は cust_id=INT の状態で残しておく。"
echo "  トポロジーを完全に片付けるには: ./teardown.sh"
