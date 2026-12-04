#!/usr/bin/env bash
# ラボ環境の復旧 — コンテナ/VM が再作成された後に実習を続けるための一行エントリポイント。
#
# このラボは**二つの形**で動く。このスクリプトは両方を扱う:
#   (a) ホストに直接インストールした PostgreSQL 16 / MySQL 8  → pg_ctlcluster, service mysql
#   (b) docker/docker-compose.yml のコンテナ                  → tuninglab-postgres, tuninglab-mysql
# 起動方法が違うだけで残りの点検は同じ。**どちらなのかはスクリプトが自分で判別する** —
# 以前は (a) だけを前提にしていて、Docker を使う環境で `pg_ctlcluster: command not found` で落ちた。
#
# コンテナ/クラスタが再作成されると次のどれかが壊れており、症状が互いに似ていて紛らわしい:
#
#   症状                                          実際の原因                 このスクリプトがすること
#   ─────────────────────────────────────────────────────────────────────────────
#   Connection refused                            クラスタが down            pg_ctlcluster start
#   password authentication failed for "tuner"    ロールが消えた             ロール再作成
#   database "tpcds" does not exist               DB が消えた                DB 再作成
#   relation "store_sales" does not exist         データだけ消えた           generate→schema→load→index
#   測定値がドキュメントと倍単位で違う            サーバー設定がデフォルト   測定条件に戻す
#   gradlew build が verify-lab:test で失敗       verifylab DB がない        setup-verifylab.sh 実行
#
# **データが残っていれば触らない。** 再ロードは空のときだけ行う。
#
# 使い方:
#   ./scripts/restore-lab.sh              # PostgreSQL を点検し、欠けているものだけ復旧
#   ./scripts/restore-lab.sh --mysql      # **MySQL 側**を点検/復旧 (mt-*-mysql.sh・sysbench 用)
#   ./scripts/restore-lab.sh --check      # 点検のみ (何も変えない)
#   ./scripts/restore-lab.sh --mysql --check
#   ./scripts/restore-lab.sh --force-tpch # tpch をデータがあっても再ロード
#   SF=1 ./scripts/restore-lab.sh         # tpch スケール (デフォルト 0.5 — ドキュメントの測定条件)
#   SALES=2000000 ./scripts/restore-lab.sh   # tpcds store_sales 行数 (デフォルト 200万)
set -uo pipefail

usage() {
  sed -n '/^# 使い方:/,/^set -uo/p' "$0" | sed '$d;s/^# \{0,1\}//'
}

# 知らない引数を**黙って無視しては**いけない。実際 `--mysql` がなかった頃にその引数を渡すと
# スクリプトがそれを捨てて PostgreSQL の経路に入り、見当違いの場所で失敗した
# (`pg_ctlcluster: command not found`)。ユーザーは MySQL を直そうとして PostgreSQL のエラーを受け取る。
MODE=""
DO_MYSQL=0
for a in "$@"; do
  case "$a" in
    --check)      MODE="--check" ;;
    --force-tpch) MODE="--force-tpch" ;;
    --mysql)      DO_MYSQL=1 ;;
    -h|--help)    usage; exit 0 ;;
    *) printf "  \033[33m!\033[0m 不明な引数: %s\n\n" "$a"; usage; exit 2 ;;
  esac
done

# **明示的に与えた値かを覚えておく。** 下の再ロードで generate を回すかどうかが
# ここで決まる — 与えなかった場合はディスク上の既存データファイルを尊重する。
SF_GIVEN="${SF+1}"
SALES_GIVEN="${SALES+1}"
SF="${SF:-0.5}"
SALES="${SALES:-2000000}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 1

# ドキュメント(§T-0 以降の全実習)の測定条件。この値が違うと実測表と倍率がずれる。
WANT_SHARED_BUFFERS="1GB"
WANT_WORK_MEM="64MB"          # スクリプトは自分のセッションにだけ PGOPTIONS で 4GB を設定する
WANT_PARALLEL="4"

say()  { printf "%s\n" "$*"; }
ok()   { printf "  \033[32m✓\033[0m %s\n" "$*"; }
warn() { printf "  \033[33m!\033[0m %s\n" "$*"; }
act()  { printf "  \033[36m→\033[0m %s\n" "$*"; }
CHANGED=0

# ホストインストールか Docker か — 起動/再起動の方法だけが違う。どちらもなければそう伝える。
have()      { command -v "$1" >/dev/null 2>&1; }
dk_exists() { have docker && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$1"; }

# **クライアントがホストにないことがある。** 実習スクリプト 8本にはこの分岐を入れておきながら
# 肝心のこのファイルは直さず、Docker で回す環境でこう出た:
#   ! クラスタ down        ← pg_isready がないだけでサーバーは無事だった
# 直前に gradlew schema/load/index が JDBC で成功したばかりだった。
# **「ツールがない」を「サーバーが死んだ」と報告してはいけない。**
PGCON="${PGCON:-tuninglab-postgres}"
if have psql; then
  PG_VIA=host
elif dk_exists "$PGCON"; then
  PG_VIA=docker
else
  PG_VIA=none
fi
# スーパーユーザー接続: ホストインストールは OS ロール(postgres)、compose は POSTGRES_USER=tuner がスーパーユーザー。
as_pg()  {
  case "$PG_VIA" in
    host)   sudo -u postgres psql -X -q -tAc "$1" 2>/dev/null ;;
    docker) docker exec -i -e PGPASSWORD=tuner "$PGCON" psql -U tuner -d postgres -X -q -tAc "$1" 2>/dev/null ;;
  esac
}
as_pgc() {
  case "$PG_VIA" in
    host)   sudo -u postgres psql -X -q -c "$1" 2>&1 ;;
    docker) docker exec -i -e PGPASSWORD=tuner "$PGCON" psql -U tuner -d postgres -X -q -c "$1" 2>&1 ;;
  esac
}
t_sql()  {
  case "$PG_VIA" in
    host)   PGPASSWORD=tuner psql -h localhost -U tuner -d "$1" -X -q -tAc "$2" 2>/dev/null ;;
    docker) docker exec -i -e PGPASSWORD=tuner "$PGCON" psql -U tuner -d "$1" -X -q -tAc "$2" 2>/dev/null ;;
  esac
}
# pg_isready も psql と同じパッケージに入っている — なければクエリで代わりに確認する。
pg_up() {
  case "$PG_VIA" in
    host)   pg_isready -h localhost -p 5432 >/dev/null 2>&1 ;;
    docker) [ "$(as_pg "SELECT 1" | tr -d ' ')" = "1" ] ;;
    *)      return 1 ;;
  esac
}

pg_start() {
  if have pg_ctlcluster; then
    # コンテナが落ちたときに残った pid ファイルが起動を妨げる — pg_ctlcluster が自分で片付ける
    pg_ctlcluster 16 main start 2>&1 | sed 's/^/     /'
  elif dk_exists tuninglab-postgres; then
    say "     (ホストインストールではなく Docker だ — tuninglab-postgres を起動する)"
    docker start tuninglab-postgres 2>&1 | sed 's/^/     /'
  elif have docker && [ -f docker/docker-compose.yml ]; then
    say "     (コンテナがまだない — docker compose up -d postgres)"
    ( cd docker && docker compose up -d postgres ) 2>&1 | tail -3 | sed 's/^/     /'
  else
    warn "PostgreSQL を起動する方法がない — pg_ctlcluster も docker も見当たらない"
    return 1
  fi
}
pg_restart() {
  if have pg_ctlcluster;                then pg_ctlcluster 16 main restart 2>&1 | sed 's/^/     /'
  elif dk_exists tuninglab-postgres;    then docker restart tuninglab-postgres 2>&1 | sed 's/^/     /'
  else warn "再起動の方法が見つからない — 設定が反映されていない"; fi
}

# MySQL 側は PostgreSQL と重なる点検が一つもないので、別経路で完結させる。
if [ "$DO_MYSQL" = "1" ]; then
  . "$HERE/scripts/restore-lab-mysql.inc"
  restore_mysql
  exit $?
fi

say "ラボ環境の点検 — $HERE"
say

if [ "$PG_VIA" = none ]; then
  warn "psql も $PGCON コンテナもない — 点検する方法がない。どちらか一つ:"
  say  "       sudo apt install postgresql-client"
  say  "       docker compose -f docker/docker-compose.yml up -d postgres"
  exit 1
fi
[ "$PG_VIA" = docker ] && ok "ホストに psql がない — コンテナ($PGCON) 内のものを使う"

# ── 1) クラスタ ───────────────────────────────────────────────────────
if pg_up; then
  ok "PostgreSQL クラスタ online"
else
  if [ "$MODE" = "--check" ]; then
    warn "クラスタ down"
  else
    act "クラスタを起動する"
    pg_start
    sleep 2
    pg_up \
      && { ok "クラスタ起動済み"; CHANGED=1; } \
      || { warn "起動失敗 — ホストインストールなら /var/log/postgresql/postgresql-16-main.log、"
           warn "           Docker なら docker logs tuninglab-postgres"; exit 1; }
  fi
fi
pg_up || { warn "クラスタがないと以下を見られない"; exit 1; }

# ── 2) ロール ─────────────────────────────────────────────────────────────
if [ "$(as_pg "SELECT 1 FROM pg_roles WHERE rolname='tuner'")" = "1" ]; then
  ok "ロール tuner あり"
else
  if [ "$MODE" = "--check" ]; then warn "ロール tuner なし"; else
    act "ロール tuner を作る (スーパーユーザー — verify-lab の RLS ケースがロール作成権限を使う)"
    as_pgc "CREATE ROLE tuner LOGIN SUPERUSER PASSWORD 'tuner'" | sed 's/^/     /'; CHANGED=1
  fi
fi

# ── 3) データベース ───────────────────────────────────────────────────
for db in tpch tpcds; do
  if [ "$(as_pg "SELECT 1 FROM pg_database WHERE datname='$db'")" = "1" ]; then
    ok "DB $db あり"
  else
    if [ "$MODE" = "--check" ]; then warn "DB $db なし"; else
      act "DB $db を作る"
      as_pgc "CREATE DATABASE $db OWNER tuner" | sed 's/^/     /'; CHANGED=1
    fi
  fi
done

# ── 4) サーバー設定 ──────────────────────────────────────────────────────
# ALTER SYSTEM はトランザクションブロック内では動かない — -c を分けて送る(訂正リストのあの落とし穴)。
NEED_RESTART=0
chk() {  # $1 = パラメータ, $2 = 望む値
  local cur; cur=$(as_pg "SELECT setting||coalesce(unit,'') FROM pg_settings WHERE name='$1'")
  local want_b cur_b
  # 8kB 単位で出るもの(shared_buffers)と文字列を同じ物差しで比べる
  want_b=$(as_pg "SELECT pg_size_bytes('$2')" 2>/dev/null)
  cur_b=$(as_pg "SELECT CASE WHEN unit='8kB' THEN setting::bigint*8192
                             WHEN unit='kB'  THEN setting::bigint*1024
                             WHEN unit IS NULL THEN setting::bigint
                             ELSE NULL END FROM pg_settings WHERE name='$1'")
  if [ -n "$want_b" ] && [ "$want_b" = "$cur_b" ]; then ok "$1 = $2"; return; fi
  if [ "$(as_pg "SELECT setting FROM pg_settings WHERE name='$1'")" = "$2" ]; then ok "$1 = $2"; return; fi
  if [ "$MODE" = "--check" ]; then warn "$1 が $2 ではない (現在 $cur)"; else
    act "$1 → $2 (現在 $cur)"
    as_pgc "ALTER SYSTEM SET $1 = '$2'" >/dev/null; NEED_RESTART=1; CHANGED=1
  fi
}
chk shared_buffers "$WANT_SHARED_BUFFERS"
chk work_mem "$WANT_WORK_MEM"
chk max_parallel_workers_per_gather "$WANT_PARALLEL"
# wal_level は性能設定に見えないが**測定の基準**だ — logical に上がっていると
# UPDATE あたりの WAL が約 80バイト増え、§T-8 の書き込みコストの数値が丸ごと変わる。
# verify-lab の DB-10(CDC)を回すために上げて戻さなかったことが実際にあった。
chk wal_level "${WANT_WAL_LEVEL:-replica}"
if [ "$NEED_RESTART" = "1" ]; then
  act "設定反映のため再起動"
  pg_restart; sleep 2
fi

# ── 5) データ ─────────────────────────────────────────────────────────
# 注意: `--dir=./data/tpch` はリポジトリのルートではなく**モジュールディレクトリ**基準で解決される
# (gradle bootRun の作業ディレクトリが tpch/ なので実際のパスは tpch/data/tpch だ)。
# generate と load が同じ相対パスを使うので動作に問題はないが、
# COPY スクリプトを直接呼ぶときは tpch/data/tpch を渡す必要がある。
# **ロードは COPY で行う — JDBC バッチより 7倍速い。** SF=0.5(300万行) の実測で
# gradlew load が 120秒、scripts/tpch/load-postgres-copy.sh が 17秒だった。SF=10 なら
# この差が数十分になる。COPY スクリプトはファイルを STDIN に流し込むので
# ホストに psql がなくても docker exec -i でつながる(その分岐はスクリプト内にある)。
load_tpch() {
  if [ -x "$HERE/scripts/tpch/load-postgres-copy.sh" ]; then
    say "     ./scripts/tpch/load-postgres-copy.sh ./tpch/data/tpch   (COPY — JDBC より 7倍速い)"
    "$HERE/scripts/tpch/load-postgres-copy.sh" "$HERE/tpch/data/tpch" 2>&1 | tail -3 | sed 's/^/       /'
  else
    gen tpch "load --db=postgres --dir=./data/tpch"
  fi
}

gen() {  # $1 = モジュール, $2.. = args
  local m="$1"; shift
  for a in "$@"; do
    printf "     ./gradlew :%s:bootRun --args=\"%s\"\n" "$m" "$a"
    ./gradlew -q ":$m:bootRun" --args="$a" 2>&1 | grep -viE '^(picked up|note:|warning: )' | tail -3 | sed 's/^/       /'
  done
}

# 行があっても**インデックスがなければ使えない状態**だ。訂正リスト 8番がその事故だった —
# load 後に index を回さずに測ったら lineitem に PK がなく ON CONFLICT が無力化されて
# 重複が入り、測定値は 39倍ずれた。エラーにならないのでここで捕まえる。
idx_warn() {  # $1 = db, $2 = テーブル, $3 = 最小インデックス数
  local n; n=$(t_sql "$1" "SELECT count(*) FROM pg_indexes WHERE tablename='$2'")
  [ "${n:-0}" -ge "$3" ] && { echo "$n"; return 0; }
  echo "$n"; return 1
}
TPCH_N=$(t_sql tpch "SELECT count(*) FROM lineitem")
if [ -n "$TPCH_N" ] && [ "$TPCH_N" -gt 0 ] && [ "$MODE" != "--force-tpch" ]; then
  if NIDX=$(idx_warn tpch lineitem 2); then
    ok "tpch lineitem $TPCH_N 行 (インデックス ${NIDX}個)"
  else
    warn "tpch lineitem が $TPCH_N 行なのにインデックスが ${NIDX}個だ — ロードが終わりきっていないか index を回していない"
    say  "     この状態で測ると測定値が倍単位でずれる(訂正 8番)。インデックスを作る:"
    if [ "$MODE" != "--check" ]; then
      act "index 実行"
      gen tpch "index --db=postgres"
      ok "tpch インデックス $(t_sql tpch "SELECT count(*) FROM pg_indexes WHERE tablename='lineitem'")個"; CHANGED=1
    else
      say "       ./gradlew :tpch:bootRun --args=\"index --db=postgres\""
    fi
  fi
else
  if [ "$MODE" = "--check" ]; then warn "tpch が空だ"; else
    # **既存のデータファイルをむやみに上書きしない。** 以前は --force-tpch が無条件に
    # generate を回し、SF=10 で作っておいた .tbl をデフォルトの SF=0.5 で作り直してしまった。
    # ユーザーが 41分かけて作ったデータがそうして消えた。MySQL の経路にはこのガードを
    # 入れておき、PostgreSQL の経路にだけ入れていなかった箇所だ。
    if [ -s "$HERE/tpch/data/tpch/lineitem.tbl" ] && [ -z "$SF_GIVEN" ]; then
      act "tpch 再ロード — 既存のデータファイルをそのまま使う (lineitem.tbl $(du -h "$HERE/tpch/data/tpch/lineitem.tbl" | cut -f1))"
      say "     別のスケールで**作り直すなら**スケールを明示する: SF=10 $0 --force-tpch"
      gen tpch "schema --db=postgres"; load_tpch; gen tpch "index --db=postgres"
    else
      act "tpch 再ロード (SF=$SF — データファイルから新しく作る)"
      gen tpch "generate --sf=$SF --dir=./data/tpch" "schema --db=postgres"
      load_tpch
      gen tpch "index --db=postgres"
    fi
    ok "tpch lineitem $(t_sql tpch "SELECT count(*) FROM lineitem") 行"; CHANGED=1
  fi
fi

TPCDS_N=$(t_sql tpcds "SELECT count(*) FROM store_sales")
if [ -n "$TPCDS_N" ] && [ "$TPCDS_N" -gt 0 ]; then
  if NIDX=$(idx_warn tpcds store_sales 2); then
    ok "tpcds store_sales $TPCDS_N 行 (インデックス ${NIDX}個)"
  else
    warn "tpcds store_sales が $TPCDS_N 行なのにインデックスが ${NIDX}個だ"
    if [ "$MODE" != "--check" ]; then
      act "index 実行"; gen tpcds "index --db=postgres"
      ok "tpcds インデックス $(t_sql tpcds "SELECT count(*) FROM pg_indexes WHERE tablename='store_sales'")個"; CHANGED=1
    else
      say "       ./gradlew :tpcds:bootRun --args=\"index --db=postgres\""
    fi
  fi
else
  if [ "$MODE" = "--check" ]; then warn "tpcds が空だ"; else
    if [ -s "$HERE/tpcds/data/tpcds/store_sales.dat" ] && [ -z "$SALES_GIVEN" ]; then
      act "tpcds 再ロード — 既存のデータファイルをそのまま使う ($(du -h "$HERE/tpcds/data/tpcds/store_sales.dat" | cut -f1))"
      say "     作り直すなら行数を明示する: SALES=5000000 $0"
      gen tpcds "schema --db=postgres" "load --db=postgres" "index --db=postgres"
    else
      act "tpcds 再ロード (store_sales $SALES 行 — データファイルから新しく作る)"
      gen tpcds "generate --sales=$SALES" "schema --db=postgres" "load --db=postgres" "index --db=postgres"
    fi
    ok "tpcds store_sales $(t_sql tpcds "SELECT count(*) FROM store_sales") 行"; CHANGED=1
  fi
fi

# ── 6) 実習の残留物 ────────────────────────────────────────────────────
# 実験スクリプトは自分で消すが、途中で切れると残る。残ると次の測定を汚染する
# (特に lineitem のトリガーは**すべての書き込み**に付く)。
# verify-lab のテストが使う DB。なければ ./gradlew build が :verify-lab:test で落ちるが、
# コンソールのエラー(DialectFactoryImpl:191)が原因を教えてくれないので迷いやすい — ここで指摘する。
VL=$(as_pg "SELECT count(*) FROM pg_database WHERE datname='verifylab'")
if [ "${VL:-0}" = "1" ]; then
  ok "verifylab DB あり (./gradlew build がこれを要求する)"
else
  if [ "$MODE" = "--check" ]; then
    warn "verifylab DB なし — ./gradlew build が :verify-lab:test で失敗する"
    say  "       ./scripts/verify/setup-verifylab.sh"
  else
    act "verifylab DB/アカウントを作る"
    # スクリプトが自分でホスト/Docker の経路とスーパーユーザーを判別する — ここでは渡さない。
    "$HERE/scripts/verify/setup-verifylab.sh" 2>&1 | sed 's/^/     /'
    CHANGED=1
  fi
fi

# t_sync%(同期トリガー)だけを見るとキュー実習の t_enq%(enqueue トリガー)を見逃す — どちらも lineitem の
# すべての書き込みに付く。実際 t9-notify-vs-poll を回した後 3個残っていたのに「残留物なし」が
# 出た。両方見る。
LEFT=$(t_sql tpch "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't\_sync%' OR tgname LIKE 't\_enq%'")
# キュー/同時実行の実習は lineitem に l_linenumber>=90 の行を入れて消す。途中で切れると残るが、
# **行数が増えたのはエラーではなく数字だけが変わる汚染**だ(SF=0.5 は 3,000,491 行)。
LEFT5=$(t_sql tpch "SELECT count(*) FROM lineitem WHERE l_linenumber >= 90")
LEFT2=$(t_sql tpcds "SELECT count(*) FROM pg_class WHERE relname LIKE 'mt\_%' OR relname IN ('ss_probe','ss_denorm')")
# 実験が作ったインデックスも残留物だ。§T-8 は後始末コマンドを**出力するだけ**なので手で消さないと残り、
# 残った idx_li_orderkey_shipdate は §T-3・§T-5 の結合測定を黙って変えてしまう
# (エラーがないので次の人は自分が別のものを測っていることに気づかない)。
LEFT3=$(t_sql tpch "SELECT count(*) FROM pg_indexes WHERE indexname IN
          ('idx_li_orderkey_shipdate','idx_li_cover','idx_ord_custkey_orderdate')")
# **マテビューは残留物の中でも特にたちが悪い。** 元テーブルに依存するので残っていると
# schema の再ロードが丸ごと止まる(DROP TABLE lineitem が拒否される)。しかもその後に
# load を続けて回すと「重複キー」という見当違いのエラーになり原因を探しにくい。
# 実際にそうして止まったのに、この検査がなくて「残留物なし」と出た。
LEFT6=$(t_sql tpch  "SELECT count(*) FROM pg_matviews WHERE matviewname IN ('mv_q03')")
LEFT7=$(t_sql tpcds "SELECT count(*) FROM pg_matviews WHERE matviewname IN ('mv_brand_month','mv_baked')")
LEFT4=$(t_sql tpcds "SELECT count(*) FROM pg_indexes WHERE indexname IN
          ('idx_ss_item_solddate','idx_ss_cover','mt_shared_date')")
if [ "${LEFT:-0}" = "0" ] && [ "${LEFT2:-0}" = "0" ] && [ "${LEFT3:-0}" = "0" ] && [ "${LEFT4:-0}" = "0" ] \
   && [ "${LEFT5:-0}" = "0" ] && [ "${LEFT6:-0}" = "0" ] && [ "${LEFT7:-0}" = "0" ]; then
  ok "実習の残留物なし"
else
  warn "実習の残留物 — tpch トリガー ${LEFT:-0} / tpcds 一時テーブル ${LEFT2:-0} / 実験インデックス tpch ${LEFT3:-0}・tpcds ${LEFT4:-0} / 実験 lineitem 行 ${LEFT5:-0} / マテビュー tpch ${LEFT6:-0}・tpcds ${LEFT7:-0}"
  [ "${LEFT6:-0}" != "0" ] || [ "${LEFT7:-0}" != "0" ] && \
    say "     **マテビューが残っていると schema の再ロードが止まる** — 先に消すこと:"
  [ "${LEFT6:-0}" != "0" ] && say "       psql -d tpch  -c \"DROP MATERIALIZED VIEW IF EXISTS mv_q03;\""
  [ "${LEFT7:-0}" != "0" ] && say "       psql -d tpcds -c \"DROP MATERIALIZED VIEW IF EXISTS mv_brand_month, mv_baked;\""
  say  "     残ると次の測定が**エラーなしで**変わる。消すには:"
  say  "       psql -d tpch  -c \"DROP TRIGGER IF EXISTS t_sync_li ON lineitem;\" \\"
  say  "                     -c \"DROP TRIGGER IF EXISTS t_sync_ord ON orders;\" \\"
  say  "                     -c \"DROP TRIGGER IF EXISTS t_sync_cust ON customer;\" \\"
  say  "                     -c \"DROP TABLE IF EXISTS lineitem_denorm;\" \\"
  say  "                     -c \"DROP INDEX IF EXISTS idx_li_orderkey_shipdate, idx_li_cover, idx_ord_custkey_orderdate;\" \\"
  say  "                     -c \"CREATE INDEX IF NOT EXISTS idx_orders_custkey ON orders(o_custkey);\""
  say  "       psql -d tpcds -c \"DROP TABLE IF EXISTS mt_shared, mt_part, ss_probe, ss_denorm CASCADE;\" \\"
  say  "                     -c \"DROP INDEX IF EXISTS idx_ss_item_solddate, idx_ss_cover;\""
fi

say
if [ "$MODE" = "--check" ]; then
  say "点検だけした。復旧するには引数なしで再実行する。"
elif [ "$CHANGED" = "1" ]; then
  say "復旧完了。すぐに実習を続けられる:"
  say "  ./scripts/tpcds/mt-tenant-isolation.sh"
  say "  ./scripts/tpch/t8-combined-index.sh"
else
  say "直すものはなかった。"
fi
