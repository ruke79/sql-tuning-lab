#!/usr/bin/env bash
# 公式 TPC-H dbgen でデータ生成 (正確な分布が必要なとき)
#
# 使い方: ./gen-official-dbgen.sh <SF> [出力ディレクトリ] [並列度]
#   ./gen-official-dbgen.sh 1                  # lineitem 約600万件 (~1GB)
#   ./gen-official-dbgen.sh 17 ./data/tpch 4   # lineitem 約1億件 (~17GB)
#   ./gen-official-dbgen.sh 100 ./data/tpch 8  # lineitem 約6億件 (~100GB) ← 表の基準
#
# GCC 10+ はデフォルトが -fno-common のため、古いベンチマークキットはリンク段階で
# "multiple definition of ..." で失敗する。下で -fcommon を付けて回避する。
# WSL 使用時、/mnt/c, /mnt/d など Windows ドライブは I/O が非常に遅いため、
# Linux ネイティブのパス(~/data など)に生成することを推奨する。
set -euo pipefail

SF="${1:-1}"
OUT="${2:-./data/tpch}"
PARALLEL="${3:-1}"

mkdir -p "$OUT"
OUT_ABS="$(cd "$OUT" && pwd)"

echo "SF=$SF  OUT=$OUT_ABS  PARALLEL=$PARALLEL"
case "$OUT_ABS" in
  /mnt/[a-z]/*) echo "[警告] Windows ドライブのパスです。WSL ネイティブのパスの方がはるかに速いです。" ;;
esac
echo "[情報] lineitem 予想行数: 約 $((SF * 6000000)) 件"
echo

docker run --rm -v "$OUT_ABS":/out gcc:13 bash -c "
  set -e
  apt-get update -qq && apt-get install -y -qq git > /dev/null

  # GCC 10+ 対応: -fcommon を注入する gcc ラッパーを PATH の優先位置に置く
  REAL_GCC=\$(command -v gcc)
  for w in gcc cc; do
    printf '#!/bin/sh\nexec %s -fcommon \"\$@\"\n' \"\$REAL_GCC\" > /usr/local/sbin/\$w
    chmod +x /usr/local/sbin/\$w
  done
  hash -r

  git clone --depth 1 https://github.com/gregrahn/tpch-kit.git /tpch-kit
  cd /tpch-kit/dbgen
  make MACHINE=LINUX DATABASE=POSTGRESQL > /tmp/build.log 2>&1 \
    || { tail -30 /tmp/build.log; exit 1; }
  test -x ./dbgen || { echo '[失敗] dbgen が生成されませんでした'; tail -30 /tmp/build.log; exit 1; }
  echo '[ビルド] dbgen OK'

  # dbgen は dists.dss をカレントディレクトリから探すため、DSS_CONFIG で場所を教える
  export DSS_CONFIG=/tpch-kit/dbgen
  export DSS_PATH=/out

  if [ '$PARALLEL' -gt 1 ]; then
    # 並列生成: lineitem.tbl.1, lineitem.tbl.2 ... に分割される (ローダーが自動認識)
    for c in \$(seq 1 $PARALLEL); do
      ./dbgen -s $SF -C $PARALLEL -S \$c -f &
    done
    wait
  else
    ./dbgen -s $SF -f
  fi

  # DSS_PATH を使えないバージョンへの備え: カレントディレクトリに残った生成物を移す
  mv -f *.tbl* /out/ 2>/dev/null || true
  chmod -R a+rw /out
"

echo
echo '生成完了:'
ls -lh "$OUT_ABS" | head -20
echo
echo "ロード (分割ファイル lineitem.tbl.1 なども自動認識):"
echo "  ./gradlew :tpch:bootRun --args=\"schema --db=postgres\""
echo "  ./gradlew :tpch:bootRun --args=\"load   --db=postgres --dir=$OUT\""
echo "  ./gradlew :tpch:bootRun --args=\"index  --db=postgres\""
echo
echo "大容量(SF>=10)は COPY が 5~10倍速いです:"
echo "  scripts/tpch/load-postgres-copy.sh $OUT"
