#!/usr/bin/env bash
# X-6 가상 스레드 pinning 매트릭스 실행 — docs/vthread-pinning-design.md
#
# 같은 bootJar(--release 21)를 JDK 만 바꿔 실행한다. JDK 경로는 Gradle 툴체인에서 받는다
# (없으면 foojay 가 내려받음). 칸마다 결과 1행이 CSV 에 쌓인다.
#
# 사용법 (값은 전부 환경변수, 괄호는 기본값):
#   scripts/vthread/run-matrix.sh
#   JDKS="21 25"  THREADS="virtual platform"  MODES="none sync-io lock-io sync-acquire"
#   TASKS="1 4 16 64 256 1024"  REPS=3  DURATION=30  WARMUP=10
#   CARRIERS=4  POOL=50  SLEEP_MS=10  CONN_TIMEOUT_MS=5000
#   JFR=0         # 1 이면 처리량 run 대신 JFR pinned 집계 run (오버헤드가 있으므로 따로 돌린다)
#   PGJDBC=       # 예: 42.5.6 — 구버전 드라이버로 빌드해서 돌린다 (H4)
#   OUT=vthread-lab/build/vthread/results.csv
#   DB_URL / DB_USERNAME / DB_PASSWORD   # 기본은 docker/docker-compose.yml 의 PostgreSQL
#
# (SECONDS 는 bash 내장 변수(경과 초)라 쓸 수 없다 — DURATION 으로 받는다)
#
# 예) 빠른 스모크:   DURATION=5 WARMUP=2 REPS=1 TASKS="16 256" scripts/vthread/run-matrix.sh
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

# 1) 빌드 — 드라이버 버전마다 다른 jar
gradle_args=(-q)
[[ -n "$PGJDBC" ]] && gradle_args+=("-PpgjdbcVersion=$PGJDBC")
./gradlew "${gradle_args[@]}" :vthread-lab:bootJar
JAR_DIR=vthread-lab/build/vthread/jars
mkdir -p "$JAR_DIR"
JAR="$JAR_DIR/vthread-lab-pgjdbc-${PGJDBC:-bom}.jar"
cp vthread-lab/build/libs/vthread-lab-*[0-9].jar "$JAR" 2>/dev/null \
  || cp "$(ls vthread-lab/build/libs/*.jar | grep -v plain | head -1)" "$JAR"

# 2) JDK 경로
declare -A JAVA_HOMES
for j in $JDKS; do
  home=$(./gradlew -q :vthread-lab:printJavaHome "-PrunJdk=$j" | sed -n 's/^JAVA_HOME=//p')
  [[ -x "$home/bin/java" ]] || { echo "JDK $j 를 찾지 못했다: $home" >&2; exit 1; }
  JAVA_HOMES[$j]="$home"
  echo "JDK $j → $home"
done

# 3) 소요 예상
n_cells=0
for _ in $JDKS; do for _ in $THREADS; do for _ in $MODES; do for _ in $TASKS; do n_cells=$((n_cells+1)); done; done; done; done
total=$(( n_cells * REPS * (DURATION + WARMUP + 5) ))
echo "run_id=$RUN_ID · ${n_cells}칸 × ${REPS}회 · 예상 약 $((total/60))분 · → $OUT"

# 4) 실행 — 반복을 가장 바깥에 둬서, 같은 칸의 3회가 시간적으로 떨어지게 한다
#    (한 번에 몰아 돌리면 그 순간의 호스트 상태가 3회 모두에 같이 묻는다)
jfr_flag=false; [[ "$JFR" == 1 ]] && jfr_flag=true
for rep in $(seq 1 "$REPS"); do
  for j in $JDKS; do
    for th in $THREADS; do
      for mode in $MODES; do
        for t in $TASKS; do
          echo "── rep=$rep jdk=$j $th $mode tasks=$t"
          # 칸 하나가 멈춰도(기아·교착) 매트릭스 전체가 서지 않게 상한을 둔다 → 그 칸은 CSV 에 행이 없다.
          # 상한 = 앱 자신의 최악 예산(워밍업 + 측정 + 샘플러 5s + 종료 대기 connTimeout+30s + 10s)
          #        + JVM·Spring·Hikari 기동과 JFR 덤프/파싱 여유 90s
          limit=$(( WARMUP + DURATION + 5 + CONN_TIMEOUT_MS / 1000 + 30 + 10 + 90 ))
          # 종료 코드는 `|| true` 전에 잡는다 — 뒤에서 읽으면 PIPESTATUS 가 `true` 의 (0) 으로 바뀐다.
          # { ...; } || true 안에서는 set -e 가 꺼지므로 grep 이 아무것도 못 찾아도 스크립트가 서지 않는다.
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
              2>&1 | grep -E "JDK |ops/s=|마지막 오류|WARN|ERROR"
            st=${PIPESTATUS[0]}
          } || true
          if [[ $st -eq 137 ]]; then
            echo "!! ${limit}s 시간 초과로 강제 종료 (rep=$rep jdk=$j $th $mode tasks=$t)" | tee -a "${OUT%.csv}.timeouts.log"
          elif [[ $st -ne 0 ]]; then
            echo "!! java 종료 코드 $st (rep=$rep jdk=$j $th $mode tasks=$t)" | tee -a "${OUT%.csv}.timeouts.log"
          fi
        done
      done
    done
  done
done

echo "완료 → $OUT"
