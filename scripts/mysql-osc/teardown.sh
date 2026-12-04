#!/usr/bin/env bash
# scripts/mysql-osc のトポロジーを完全に片付ける — コンテナ 3 個 + ネットワーク。
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh
. ./_docker-trap.inc
osc_cleanup
echo "残っている osc-* コンテナ: $(osc_container_count)   (0 であるべき)"
LAB_DONE=1
