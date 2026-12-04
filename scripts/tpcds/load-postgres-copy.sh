#!/usr/bin/env bash
# 大容量の TPC-DS データを PostgreSQL COPY で高速ロード (JDBC バッチより 5~10倍速い)
# dsdgen -parallel で分割された store_sales_1_8.dat のようなファイルも自動ですべてロードする。
#
# 使い方: ./load-postgres-copy.sh [データディレクトリ]
#
# 使い方:
#   ./load-postgres-copy.sh [データディレクトリ] [オプション]
#
#   (オプションなし)       ロード後に ANALYZE を実行 — **普段はこちら**。
#                          §T-2 以降の大半の実習は、統計がないと意味のある計画が出ない。
#   --no-analyze           ロード後に ANALYZE をせず、対象テーブルの autovacuum も無効にする。
#                          §T-1 地点 A(統計のない状態)を測るためのモード。
#                          ANALYZE だけ省いて autovacuum を残すと、長くても 1分後には統計が
#                          できてしまうので(§T-0 ⑥ 実測)、両方を一緒に処理する。
#   --restore-autovacuum   上で無効にした autovacuum を元に戻す(ロードはしない)。
#                          A の測定が終わったら必ず実行すること — さもないと §T-0 ⑤(VACUUM が
#                          計画を変える問題)が代わりに起きる。
#
# 例)
#   ./load-postgres-copy.sh ./data/tpcds                       # 普段
#   ./load-postgres-copy.sh ./data/tpcds --no-analyze          # T-1 地点 A の準備
#   ./load-postgres-copy.sh --restore-autovacuum           # A 測定後に復元
#
set -euo pipefail

DIR="./data/tpcds"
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
PSQL="psql -h localhost -U tuner -d tpcds -v ON_ERROR_STOP=1"

# ディメンション → ファクトの順
TABLES="date_dim item store customer_address customer_demographics household_demographics customer promotion store_sales"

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
  # ANALYZE を省くだけでは足りない — autovacuum が 1分後に統計を作る。
  set_autovacuum off
  echo "[--no-analyze] autovacuum を無効にした。ロード後も統計は作られない。"
fi

for t in $TABLES; do
  # {table}.dat と {table}_<child>_<parallel>.dat だけにマッチ (customer が customer_address を飲み込まないように)
  files=$(find "$DIR" -maxdepth 1 -type f \
            \( -name "${t}.dat" -o -regex ".*/${t}_[0-9]+_[0-9]+\.dat" \) 2>/dev/null | sort || true)
  if [ -z "$files" ]; then
    echo "skip $t (ファイルなし)"
    continue
  fi
  for f in $files; do
    echo "loading $t <- $(basename "$f")"
    # dsdgen は行末に '|' がもう一つ付くので、除去してから COPY
    # QUOTE をバックスペースに指定して引用符を通常の文字として扱う (データに " が入っていても安全)
    sed 's/|$//' "$f" | $PSQL -c "\\copy $t FROM STDIN WITH (FORMAT csv, DELIMITER '|', QUOTE E'\b')"
  done
done

if [ "$DO_ANALYZE" = true ]; then
  $PSQL -c "ANALYZE"
else
  echo
  echo "[--no-analyze] ANALYZE を省き、autovacuum も無効のまま — §T-1 地点 A の状態。"
  echo "  確認:  SELECT count(*) FROM pg_stats WHERE tablename = '$(echo $TABLES | awk '{print $NF}')';   -- 0 であるべき"
  echo "  復元:  $0 --restore-autovacuum        <- A の測定が終わったら必ず"
fi
echo "完了。インデックス作成: ./gradlew :tpcds:bootRun --args=\"index --db=postgres\""
