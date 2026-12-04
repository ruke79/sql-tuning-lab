#!/usr/bin/env bash
# X-6 仮想スレッド pinning マトリクス実行 — docs/vthread-pinning-design.md
#
# 同じ bootJar(--release 21)を JDK だけ替えて実行する。JDK パスは Gradle ツールチェーンから受け取る
# (なければ foojay がダウンロード)。マスごとに結果 1行が CSV に溜まる。
#
# 使用法 (値はすべて環境変数、括弧内はデフォルト値):
#   scripts/vthread/run-matrix.sh
#   JDKS="21 25"  THREADS="virtual platform"  MODES="none sync-io lock-io sync-acquire"
#   TASKS="1 4 16 64 256 1024"  REPS=3  DURATION=30  WARMUP=10
#   CARRIERS=4  POOL=50  SLEEP_MS=10  CONN_TIMEOUT_MS=5000
#   JFR=0         # 1 ならスループット run の代わりに JFR pinned 集計 run (オーバーヘッドがあるので別に回す)
#   PGJDBC=       # 例: 42.5.6 — 旧バージョンのドライバでビルドして回す (H4)
#   OUT=vthread-lab/build/vthread/results.csv
#   DB_URL / DB_USERNAME / DB_PASSWORD   # デフォルトは docker/docker-compose.yml の PostgreSQL
#
# (SECONDS は bash の組み込み変数(経過秒)なので使えない — DURATION で受け取る)
#
# 例) 手早いスモーク:   DURATION=5 WARMUP=2 REPS=1 TASKS="16 256" scripts/vthread/run-matrix.sh
#     H4:           PGJDBC=42.5.6 JFR=1 THREADS=virtual MODES=none TASKS="64 256" scripts/vthread/run-matrix.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

JDKS="${JDKS:-21 25}"
THREADS="${THREADS:-virtual platform}"
MODES="${MODES:-none sync-io lock-io sync-acquire}"
TASKS="${TASKS:-1 4 16 64 256 1024}"
REPS="${REPS:-3}"
DURATION="${DURATION:-30}"
WARMUP="${WARMUP:-10}"
CARRIERS="${CARRIERS:-4}"
POOL="${POOL:-50}"
SLEEP_MS="${SLEEP_MS:-10}"
CONN_TIMEOUT_MS="${CONN_TIMEOUT_MS:-5000}"
JFR="${JFR:-0}"
PGJDBC="${PGJDBC:-}"
OUT="${OUT:-vthread-lab/build/vthread/results.csv}"
RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"

# 1) ビルド — ドライバのバージョンごとに別の jar
gradle_args=(-q)
[[ -n "$PGJDBC" ]] && gradle_args+=("-PpgjdbcVersion=$PGJDBC")
./gradlew "${gradle_args[@]}" :vthread-lab:bootJar
JAR_DIR=vthread-lab/build/vthread/jars
mkdir -p "$JAR_DIR"
JAR="$JAR_DIR/vthread-lab-pgjdbc-${PGJDBC:-bom}.jar"
cp vthread-lab/build/libs/vthread-lab-*[0-9].jar "$JAR" 2>/dev/null \
  || cp "$(ls vthread-lab/build/libs/*.jar | grep -v plain | head -1)" "$JAR"

# 2) JDK パス
declare -A JAVA_HOMES
for j in $JDKS; do
  home=$(./gradlew -q :vthread-lab:printJavaHome "-PrunJdk=$j" | sed -n 's/^JAVA_HOME=//p')
  [[ -x "$home/bin/java" ]] || { echo "JDK $j が見つからない: $home" >&2; exit 1; }
  JAVA_HOMES[$j]="$home"
  echo "JDK $j → $home"
done

# 3) 所要時間の見積もり
n_cells=0
for _ in $JDKS; do for _ in $THREADS; do for _ in $MODES; do for _ in $TASKS; do n_cells=$((n_cells+1)); done; done; done; done
total=$(( n_cells * REPS * (DURATION + WARMUP + 5) ))
echo "run_id=$RUN_ID · ${n_cells}マス × ${REPS}回 · 予想 約 $((total/60))分 · → $OUT"

# 4) 実行 — 反復を最も外側に置き、同じマスの 3回が時間的に離れるようにする
#    (一度にまとめて回すと、その瞬間のホストの状態が 3回すべてに一緒に乗ってしまう)
jfr_flag=false; [[ "$JFR" == 1 ]] && jfr_flag=true
for rep in $(seq 1 "$REPS"); do
  for j in $JDKS; do
    for th in $THREADS; do
      for mode in $MODES; do
        for t in $TASKS; do
          echo "── rep=$rep jdk=$j $th $mode tasks=$t"
          # マス 1つが止まっても(飢餓・デッドロック)マトリクス全体が止まらないよう上限を置く → そのマスは CSV に行がない。
          # 上限 = アプリ自身の最悪予算(ウォームアップ + 測定 + サンプラー 5s + 終了待ち connTimeout+30s + 10s)
          #        + JVM・Spring・Hikari の起動と JFR ダンプ/パースの余裕 90s
          limit=$(( WARMUP + DURATION + 5 + CONN_TIMEOUT_MS / 1000 + 30 + 10 + 90 ))
          # 終了コードは `|| true` の前に取る — 後で読むと PIPESTATUS が `true` の (0) に変わる。
          # { ...; } || true の中では set -e が無効になるので、grep が何も見つけられなくてもスクリプトは止まらない。
          st=0
          {
            timeout --signal=KILL "${limit}s" \
            "${JAVA_HOMES[$j]}/bin/java" \
              -Djdk.virtualThreadScheduler.parallelism="$CARRIERS" \
              -Xms1g -Xmx1g \
              -jar "$JAR" run \
                --threads="$th" --mode="$mode" --tasks="$t" \
                --seconds="$DURATION" --warmup="$WARMUP" --sleep-ms="$SLEEP_MS" \
                --pool="$POOL" --conn-timeout-ms="$CONN_TIMEOUT_MS" \
                --jfr="$jfr_flag" --rep="$rep" --run-id="$RUN_ID" --out="$OUT" \
              2>&1 | grep -E "JDK |ops/s=|最終エラー|WARN|ERROR"
            st=${PIPESTATUS[0]}
          } || true
          if [[ $st -eq 137 ]]; then
            echo "!! ${limit}s タイムアウトで強制終了 (rep=$rep jdk=$j $th $mode tasks=$t)" | tee -a "${OUT%.csv}.timeouts.log"
          elif [[ $st -ne 0 ]]; then
            echo "!! java 終了コード $st (rep=$rep jdk=$j $th $mode tasks=$t)" | tee -a "${OUT%.csv}.timeouts.log"
          fi
        done
      done
    done
  done
done

echo "完了 → $OUT"
