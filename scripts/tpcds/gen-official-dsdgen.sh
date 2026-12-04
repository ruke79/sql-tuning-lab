#!/usr/bin/env bash
# 公式 TPC-DS dsdgen でデータを生成
#
# 使い方: ./gen-official-dsdgen.sh <SCALE> [出力ディレクトリ] [並列度]
#   ./gen-official-dsdgen.sh 1                    # store_sales 約 288万件 (~1GB)
#   ./gen-official-dsdgen.sh 10  ./data/tpcds 4   # 約 2,880万件 (~10GB)   ← 推奨の出発点
#   ./gen-official-dsdgen.sh 100 ./data/tpcds 8   # 約 2.9億件 (~40GB)     ← 表の基準「1億件以上」
#
# このプロジェクトのスキーマは store_sales チャネルの 9 テーブルだけを使うので、そのテーブルだけを生成する。
# (全 24 テーブルを作ると catalog_sales/web_sales のせいで容量が 2 倍以上に増える)
#
# ── 重要 ──────────────────────────────────────────────────────────────
# * GCC 10+ は既定が -fno-common なので、tpcds-kit がリンク段階で
#   "multiple definition of 'nItemIndex'" で失敗する。下で -fcommon により解決する。
# * WSL 使用時に /mnt/c, /mnt/d のような Windows ドライブに生成すると I/O が数倍遅い。
#   Linux ネイティブのパス(~/data など)に生成してからロードすることを強く推奨する。
# ─────────────────────────────────────────────────────────────────────
set -euo pipefail

SCALE="${1:-1}"
OUT="${2:-./data/tpcds}"
PARALLEL="${3:-1}"

mkdir -p "$OUT"
OUT_ABS="$(cd "$OUT" && pwd)"

# このプロジェクトがロードする 9 テーブル (ディメンション → ファクトの順)
DIMENSIONS="date_dim item store customer_address customer_demographics household_demographics customer promotion"
FACT="store_sales"

echo "SCALE=$SCALE  OUT=$OUT_ABS  PARALLEL=$PARALLEL"
case "$OUT_ABS" in
  /mnt/[a-z]/*) echo "[警告] Windows ドライブのパスです。WSL ネイティブのパスの方がはるかに速いです。" ;;
esac
echo "[情報] store_sales 予想行数: 約 $((SCALE * 2880000)) 件"
echo

docker run --rm -v "$OUT_ABS":/out gcc:13 bash -c "
  set -e
  apt-get update -qq && apt-get install -y -qq flex bison git > /dev/null

  # GCC 10+ 対応: 実際の gcc の前に -fcommon を注入するラッパーを PATH の優先位置に配置。
  # (/usr/local/sbin が /usr/local/bin より先に探索される)
  # makefile に手を加えないので、キットのビルドロジックに影響しない。
  REAL_GCC=\$(command -v gcc)
  for w in gcc cc; do
    printf '#!/bin/sh\nexec %s -fcommon \"\$@\"\n' \"\$REAL_GCC\" > /usr/local/sbin/\$w
    chmod +x /usr/local/sbin/\$w
  done
  hash -r
  echo \"[ビルド] gcc wrapper: \$(command -v gcc) -> \$REAL_GCC -fcommon\"

  git clone --depth 1 https://github.com/gregrahn/tpcds-kit.git /tpcds-kit
  cd /tpcds-kit/tools
  make OS=LINUX > /tmp/build.log 2>&1 || { tail -30 /tmp/build.log; exit 1; }
  test -x ./dsdgen || { echo '[失敗] dsdgen が生成されませんでした'; tail -30 /tmp/build.log; exit 1; }
  echo '[ビルド] dsdgen OK'

  # ディメンションテーブル: 単一プロセスで十分速い
  for t in $DIMENSIONS; do
    echo \"[生成] \$t\"
    ./dsdgen -scale $SCALE -dir /out -table \$t -force -quiet
  done

  # ファクトテーブル: 並列生成 (結果は store_sales_<child>_<parallel>.dat に分割される)
  echo '[生成] $FACT (parallel=$PARALLEL)'
  if [ '$PARALLEL' -gt 1 ]; then
    for c in \$(seq 1 $PARALLEL); do
      ./dsdgen -scale $SCALE -dir /out -table $FACT -force -quiet \
               -parallel $PARALLEL -child \$c &
    done
    wait
  else
    ./dsdgen -scale $SCALE -dir /out -table $FACT -force -quiet
  fi

  chmod -R a+rw /out
"

echo
echo '生成完了:'
ls -lh "$OUT_ABS" | head -20
echo
echo "ロード (分割ファイル store_sales_1_${PARALLEL}.dat なども自動認識):"
echo "  ./gradlew :tpcds:bootRun --args=\"schema --db=postgres\""
echo "  ./gradlew :tpcds:bootRun --args=\"load   --db=postgres --dir=$OUT\""
echo "  ./gradlew :tpcds:bootRun --args=\"index  --db=postgres\""
echo
echo "大容量(SCALE>=10)は JDBC バッチより COPY が 5~10倍速いです:"
echo "  scripts/tpcds/load-postgres-copy.sh $OUT"
