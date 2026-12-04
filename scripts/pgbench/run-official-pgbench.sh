#!/usr/bin/env bash
# 公式 pgbench 実行 (docker コンテナ内蔵の pgbench を使用)
# 使い方:
#   ./run-official-pgbench.sh init 10        # scale 10 (accounts 100万件) 初期化
#   ./run-official-pgbench.sh init 1000      # scale 1000 (accounts 1億件, ~15GB) ← 表の基準
#   ./run-official-pgbench.sh run 8 30       # 8 clients, 30秒
set -euo pipefail

CMD="${1:-run}"
C=tuninglab-postgres

case "$CMD" in
  init)
    SCALE="${2:-10}"
    docker exec -e PGPASSWORD=tuner "$C" \
      pgbench -h localhost -U tuner -d pgbench_lab -i -s "$SCALE" --foreign-keys=false
    ;;
  run)
    CLIENTS="${2:-8}"
    SECONDS_ARG="${3:-30}"
    docker exec -e PGPASSWORD=tuner "$C" \
      pgbench -h localhost -U tuner -d pgbench_lab -c "$CLIENTS" -j 4 -T "$SECONDS_ARG" -P 5 -r
    ;;
  *)
    echo "usage: $0 init <scale> | run <clients> <seconds>"; exit 1;;
esac
