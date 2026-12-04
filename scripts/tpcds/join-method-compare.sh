#!/usr/bin/env bash
# §T-3 / §T-5 (TPC-DS 版) — 結合方式(NL/Hash/Merge)を強制して比較する。
#
# ロジックは scripts/tpch/join-method-compare.sh と完全に同じ。違うのは DB 名と
# クエリディレクトリだけなので、複製せず MODULE 変数だけ変えてそのスクリプトをそのまま呼び出す。
# (ロジックをコピーすると、片方だけ直される事態が必ず起きる。)
#
# 使い方:
#   ./join-method-compare.sh                        # 既定 q03_brand_by_year
#   ./join-method-compare.sh q19_store_zip          # 6-way 結合
#   ./join-method-compare.sh q07_demographics 6     # 6回反復
#   TIMEOUT=120s ./join-method-compare.sh q67_window_rank
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec env MODULE=tpcds DBNAME=tpcds "$HERE/../tpch/join-method-compare.sh" "${1:-q03_brand_by_year}" "${2:-4}"
