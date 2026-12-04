#!/usr/bin/env bash
# 大容量の TPC-H データを PostgreSQL COPY で高速ロード (JDBC バッチより 5~10倍速い)
# dbgen -C n -S i で分割された lineitem.tbl.1 のようなファイルも自動ですべてロードする。
#
# 使い方: ./load-postgres-copy.sh [データディレクトリ]
#
# 使い方:
#   ./load-postgres-copy.sh [データディレクトリ] [オプション]
#
#   (オプションなし)       ロード後に ANALYZE を実行 — **普段はこちら**。
#                          §T-2 以降のほとんどの実習は、統計がないと意味のある計画が出ない。
#   --no-analyze           ロード後に ANALYZE をせず、対象テーブルの autovacuum も止める。
#                          §T-1 地点 A(統計のない状態)を測るためのモードである。
#                          ANALYZE だけ飛ばして autovacuum を残すと、長くても1分後には統計が
#                          できてしまうため(§T-0 ⑥ 実測)、両方を一緒に処理する。
#   --restore-autovacuum   上で止めた autovacuum を元に戻す(ロードはしない)。
#                          A の測定が終わったら必ず実行すること — さもないと §T-0 ⑤(VACUUM が
#                          計画を変える問題)が代わりに起きる。
#
# 例)
#   ./load-postgres-copy.sh ./data/tpch                       # 普段
#   ./load-postgres-copy.sh ./data/tpch --no-analyze          # T-1 地点 A の準備
#   ./load-postgres-copy.sh --restore-autovacuum           # A 測定後に元に戻す
#
set -euo pipefail

DIR="./data/tpch"
DO_ANALYZE=true
RESTORE_ONLY=false
for arg in "$@"; do
  case "$arg" in
    --no-analyze)         DO_ANALYZE=false ;;
    --restore-autovacuum) RESTORE_ONLY=true ;;
    -*) echo "不明なオプション: $arg" >&2; exit 2 ;;
    *)  DIR="$arg" ;;
  esac
done
export PGPASSWORD=tuner
# ホストに psql がなければコンテナ内のものを使う。このスクリプトはもともとファイルを
# **STDIN で流し込む**(\copy ... FROM STDIN)ので、docker exec -i でそのままつながる —
# 7GB のファイルをコンテナにコピーする必要はない。
PGCON="${PGCON:-tuninglab-postgres}"
if command -v psql >/dev/null 2>&1; then
  PSQL_VIA=host
  psql_() { psql -h localhost -U tuner -d tpch -v ON_ERROR_STOP=1 "$@"; }
elif command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$PGCON"; then
  PSQL_VIA=docker
  psql_() { docker exec -i -e PGPASSWORD=tuner "$PGCON" psql -U tuner -d tpch -v ON_ERROR_STOP=1 "$@"; }
else
  echo "  psql も $PGCON コンテナもありません。どちらかを用意:" >&2
  echo "    sudo apt install postgresql-client" >&2
  echo "    docker compose -f docker/docker-compose.yml up -d postgres" >&2
  exit 1
fi
PSQL=psql_

# **ロードのセッションだけに**かける設定。サーバー全体には触れないので元に戻すものはない(今日
# 何度も痛い目を見た部分だ)。synchronous_commit=off は COPY コミットの fsync 待ちをなくす —
# ロード中にサーバーが落ちると最後のコミットが失われうるが、どうせ再ロードすればよいデータだ。
COPYOPT="SET synchronous_commit=off; SET maintenance_work_mem='1GB';"

TABLES="region nation supplier customer part partsupp orders lineitem"

set_autovacuum() {   # $1 = on|off
  for t in $TABLES; do
    $PSQL -c "ALTER TABLE $t SET (autovacuum_enabled = $1);" >/dev/null
  done
}

if [ "$RESTORE_ONLY" = true ]; then
  set_autovacuum on
  echo "autovacuum を再び有効にした ($TABLES)"
  exit 0
fi

if [ "$DO_ANALYZE" = false ]; then
  # ANALYZE を飛ばすだけでは不十分 — autovacuum が1分後に統計を作る。
  set_autovacuum off
  echo "[--no-analyze] autovacuum を止めた。ロード後も統計はできない。"
fi

for t in $TABLES; do
  files=$(find "$DIR" -maxdepth 1 -type f \
            \( -name "${t}.tbl" -o -name "${t}.tbl.[0-9]*" \) 2>/dev/null | sort || true)
  if [ -z "$files" ]; then
    echo "skip $t (ファイルなし)"
    continue
  fi
  for f in $files; do
    echo "loading $t <- $(basename "$f")"
    # dbgen は行末に '|' をもう1つ付けるので、除去してから COPY。
    # QUOTE をバックスペースに指定し、引用符を普通の文字として扱う (データに " があっても安全)。
    sed 's/|$//' "$f" | $PSQL -c "$COPYOPT" -c "\\copy $t FROM STDIN WITH (FORMAT csv, DELIMITER '|', QUOTE E'\b')"
  done
done

if [ "$DO_ANALYZE" = true ]; then
  $PSQL -c "ANALYZE"
else
  echo
  echo "[--no-analyze] ANALYZE を飛ばし、autovacuum も止まっている — §T-1 地点 A の状態だ。"
  echo "  確認:  SELECT count(*) FROM pg_stats WHERE tablename = '$(echo $TABLES | awk '{print $NF}')';   -- 0 でなければならない"
  echo "  元に戻す:  $0 --restore-autovacuum        <- A の測定が終わったら必ず"
fi
echo "完了。インデックス作成: ./gradlew :tpch:bootRun --args=\"index --db=postgres\""
