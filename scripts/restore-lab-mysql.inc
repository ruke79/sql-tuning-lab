# shellcheck shell=bash
# restore-lab.sh --mysql の本体。単独実行用ではなく source して使う。
#
# なぜ別にあるか — PostgreSQL 側と重なる点検が一つもないからだ。ロールも DB も設定も
# 残留物も全部別の名前・別のコマンドで、同じファイルに入れると分岐がずらずらと付く。
#
# 扱うもの:
#   1) クライアント / サーバー  — ホストインストール(service mysql)と Docker(tuninglab-mysql) の両方
#   2) アカウント tuner
#   3) DB tpch / tpcds / sysbench_lab とデータ・インデックス
#   4) 測定条件                 — innodb_buffer_pool_size など。**報告だけして変えない**(下のコメント)
#   5) 実習の残留物             — mt-*-mysql.sh が作るテーブル・DB・ビュー・関数・アカウント
#
# 使う場所: scripts/tpch/mt-tenant-isolation-mysql.sh, scripts/tpcds/mt-tenant-isolation-mysql.sh,
#          scripts/sysbench/m4-m7-mysql.sh

restore_mysql() {
  local MYHOST="${MYSQL_HOST:-127.0.0.1}"
  local MYPORT="${MYSQL_PORT:-3306}"
  local MYUSER="${MYSQL_USER:-tuner}"
  local MYPASS="${MYSQL_PASS:-tuner}"
  local MYROOT="${MYSQL_ROOT_PASS:-root}"
  local MYCON="${MYSQL_CONTAINER:-tuninglab-mysql}"

  say "MySQL ラボ点検 — $HERE"
  say

  # ── 1) クライアント ───────────────────────────────────────────────────
  # PostgreSQL 側のスクリプトが psql がなければ docker exec に切り替えるのと同じ構造だ。
  # Docker で回す環境ではホストにクライアントがないのが普通なので、ないからと止まると
  # **サーバーは無事なのに点検ができない。** 実際にそうして詰まった。
  local VIA
  if have mysql; then
    VIA=host; ok "mysql クライアントあり (ホスト)"
  elif have docker && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$MYCON"; then
    VIA=docker; ok "ホストにクライアントがない — コンテナ($MYCON) 内のものを使う"
  else
    warn "mysql クライアントも $MYCON コンテナもない"
    say  "       sudo apt install mysql-client        # ホストにインストールするか"
    say  "       docker compose -f docker/docker-compose.yml up -d mysql   # コンテナを起動する"
    return 1
  fi

  # -N -B でヘッダー・罫線を除いて値だけを受け取る。警告一行("Using a password on the command line")は
  # 常に付くので取り除く — 取り除かないと数値比較が全部ずれる。
  # docker 経路は -i(標準入力を維持)だけを与え -t は与えない — TTY を付けると出力に CR が
  # 混じって数値比較が黙ってずれる。
  m() {
    if [ "$VIA" = host ]; then mysql -h "$MYHOST" -P "$MYPORT" -u "$MYUSER" -p"$MYPASS" -N -B -e "$1" 2>/dev/null
    else docker exec -i "$MYCON" mysql -u "$MYUSER" -p"$MYPASS" -N -B -e "$1" 2>/dev/null; fi
  }
  mr() {
    if [ "$VIA" = host ]; then mysql -h "$MYHOST" -P "$MYPORT" -u root -p"$MYROOT" -N -B -e "$1" 2>/dev/null
    else docker exec -i "$MYCON" mysql -u root -p"$MYROOT" -N -B -e "$1" 2>/dev/null; fi
  }
  # mysqladmin もホストにないことがあるので、ping をクエリで代用する。
  m_up() { [ "$(m "SELECT 1")" = "1" ]; }

  # root パスワードは**コンテナ作成時に埋め込まれた値**なので、今の compose ファイルと違うことがある。
  # ユーザーが与えていなければコンテナの環境変数から読む — 推測するよりましだ。
  if [ "$VIA" = docker ] && [ -z "${MYSQL_ROOT_PASS:-}" ]; then
    local ENVROOT
    ENVROOT=$(docker inspect "$MYCON" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
              | sed -n 's/^MYSQL_ROOT_PASSWORD=//p' | head -1)
    [ -n "$ENVROOT" ] && MYROOT="$ENVROOT"
  fi

  # ── 2) サーバー ─────────────────────────────────────────────────────────
  if m_up; then
    ok "MySQL サーバー online ($(m "SELECT VERSION()"))"
  elif [ "$MODE" = "--check" ]; then
    warn "MySQL サーバー down または接続不可"
    return 1
  else
    act "MySQL を起動する"
    if dk_exists "$MYCON"; then
      say "     (Docker — $MYCON)"
      docker start "$MYCON" 2>&1 | sed 's/^/     /'
    elif have docker && [ -f docker/docker-compose.yml ] && ! have mysqld; then
      say "     (コンテナがまだない — docker compose up -d mysql)"
      ( cd docker && docker compose up -d mysql ) 2>&1 | tail -3 | sed 's/^/     /'
    elif have mysqld || [ -x /etc/init.d/mysql ]; then
      say "     (ホストインストール — service mysql start)"
      service mysql start 2>&1 | tail -2 | sed 's/^/     /'
    else
      warn "MySQL を起動する方法がない — mysqld も tuninglab-mysql コンテナも見当たらない"
      return 1
    fi
    # 起動直後はソケットが開いても初期化が終わっていない。最大 30秒待つ。
    local i=0
    while [ "$i" -lt 30 ] && ! m_up; do sleep 1; i=$((i+1)); done
    m_up && { ok "MySQL 起動済み ($(m "SELECT VERSION()"))"; CHANGED=1; } \
          || { warn "起動したのに接続できない — ホストなら /var/log/mysql/error.log、"
               warn "           Docker なら docker logs tuninglab-mysql"; return 1; }
  fi

  # ── 3) アカウント ─────────────────────────────────────────────────────────
  # ここまで来たということは tuner ですでに接続できたということだ(m_up が tuner で ping する)。
  # 権限は別に見る — mt-*-mysql.sh が DB 25個とアカウント一つを作って消す。
  #
  # **SHOW GRANTS を文字列としてパースしない。** 一度そうして間違えた:
  # `GRANT ALL PRIVILEGES ON \`tpch\`.* TO ...` には "CREATE" という文字がそもそもないので
  # 「CREATE 権限なし」と判定されたが、実際にはその権限で CREATE DATABASE tpch ができる
  # (DB 単位の CREATE はその名前の DB を作れる)。逆に ALL なのにできないこともある。
  # だから**実際にやってみる** — スクリプトがやることをそのまま試すのが唯一正確だ。
  can_do() {  # 実験オブジェクトを作ってすぐ消す。成功すれば 0。
    local probe="mt_probe_$$"
    m "CREATE DATABASE $probe" >/dev/null 2>&1 || return 1
    m "DROP DATABASE $probe"   >/dev/null 2>&1
    m "CREATE USER '$probe'@'%' IDENTIFIED BY 'x'" >/dev/null 2>&1 || return 1
    m "DROP USER '$probe'@'%'" >/dev/null 2>&1
    return 0
  }
  if can_do; then
    ok "アカウント $MYUSER — DB・アカウントを作る権限あり (実際に作って消して確認)"
  elif [ "$MODE" = "--check" ]; then
    warn "アカウント $MYUSER が**新しい DB やアカウントを作れない** — mt-*-mysql.sh が準備段階で落ちる"
    say  "       (mt_n0..24 / mt_s1..N とアカウント mt_app を作って消す実習だ)"
    say  "       GRANT ALL ON *.* TO '$MYUSER'@'%' WITH GRANT OPTION;"
  else
    # compose の init(docker/mysql/init/01-create-databases.sql)は **tpch.\*・tpcds.\*・
    # sysbench_lab.\* にだけ** ALL を与える。ところが mt-*-mysql.sh は mt_n0..24 という**新しい DB** 25個と
    # アカウント mt_app を作る — その権限は init にない。だからスクリプトが準備段階で落ちる。
    # 実習用のローカルコンテナなので root で広げる。何を実行したかをそのまま出力する。
    warn "アカウント $MYUSER が**新しい DB やアカウントを作れない** — mt-*-mysql.sh が準備段階で落ちる"
    act "root で権限を広げる"
    for h in '%' 'localhost'; do
      mr "GRANT ALL ON *.* TO '$MYUSER'@'$h' WITH GRANT OPTION" >/dev/null 2>&1
      # SET GLOBAL(§M-7 の redo・耐久性の調整)は ALL に含まれない — 動的権限は別に与える。
      mr "GRANT SYSTEM_VARIABLES_ADMIN ON *.* TO '$MYUSER'@'$h'" >/dev/null 2>&1
    done
    mr "FLUSH PRIVILEGES" >/dev/null 2>&1
    say  "       GRANT ALL ON *.* TO '$MYUSER'@'%' WITH GRANT OPTION;"
    say  "       GRANT SYSTEM_VARIABLES_ADMIN ON *.* TO '$MYUSER'@'%';"
    if can_do; then
      ok "広げた (再度作って消して確認)"; CHANGED=1
    else
      warn "権限がそのまま — root で接続できなかった。"
      if [ "$VIA" = docker ]; then
        say "     このコンテナが**作られたときに**埋め込まれた root パスワードは今の compose ファイルと"
        say "     違うことがある。コンテナの環境変数から直接読んでみる:"
        say "       docker inspect $MYCON --format '{{range .Config.Env}}{{println .}}{{end}}' | grep MYSQL_ROOT"
      fi
      say "     見つかったら: MYSQL_ROOT_PASS=<パスワード> ./scripts/restore-lab.sh --mysql"
      say "     **ロードは続行する** — tpch/tpcds を埋めるのにこの権限は要らない。"
      say "     詰まるのは mt-*-mysql.sh だけだ(新しい DB 25個 + アカウント mt_app)。"
    fi
  fi

  # ── 4) データ ───────────────────────────────────────────────────────
  # MySQL には pg_indexes がない。information_schema.statistics は**カラムごとに一行**なので
  # DISTINCT index_name で数える必要がある — そうしないと複合インデックスが複数として数えられる。
  local mgen_ran=0
  mgen() {  # $1 = モジュール, $2.. = args
    local mod="$1"; shift
    for a in "$@"; do
      printf "     ./gradlew :%s:bootRun --args=\"%s\"\n" "$mod" "$a"
      ./gradlew -q ":$mod:bootRun" --args="$a" 2>&1 \
        | grep -viE '^(picked up|note:|warning: )' | tail -3 | sed 's/^/       /'
    done
    mgen_ran=1
  }
  nidx() { m "SELECT count(DISTINCT index_name) FROM information_schema.statistics
               WHERE table_schema='$1' AND table_name='$2'"; }

  chk_data() {  # $1 = DB, $2 = テーブル, $3 = モジュール, $4 = generate 引数(なければ空文字列)
    local db="$1" tbl="$2" mod="$3" genarg="$4" n idx
    if [ "$(m "SELECT count(*) FROM information_schema.schemata WHERE schema_name='$db'")" != "1" ]; then
      if [ "$MODE" = "--check" ]; then
        # ここで止めずに gradlew を先に回すとこう落ちる — 原因が見えないエラーなので書いておく:
        #   HikariPool$PoolInitializationException: Failed to initialize pool: Unknown database 'tpch'
        # JDBC URL が .../tpch なので**DB が先にないと** schema が回らない。
        warn "DB $db なし — この状態で gradlew を回すと Unknown database '$db' で落ちる"
        return
      fi
      # compose の init は**ボリュームが空の初回起動時にだけ**動く。ボリュームを先に作っておいた
      # 環境では tpch/tpcds/sysbench_lab が永遠にできない — 実際その状態だった。
      act "DB $db を作る"
      m "CREATE DATABASE $db CHARACTER SET utf8mb4" >/dev/null 2>&1 \
        || mr "CREATE DATABASE $db CHARACTER SET utf8mb4" >/dev/null 2>&1
      if [ "$(m "SELECT count(*) FROM information_schema.schemata WHERE schema_name='$db'")" != "1" ]; then
        warn "DB $db を作れなかった — $MYUSER に CREATE 権限がなく root 接続もできない"
        say  "       MYSQL_ROOT_PASS=<パスワード> ./scripts/restore-lab.sh --mysql"
        return
      fi
      CHANGED=1
    fi
    n=$(m "SELECT count(*) FROM $db.$tbl" 2>/dev/null)
    if [ -n "$n" ] && [ "$n" -gt 0 ]; then
      idx=$(nidx "$db" "$tbl")
      if [ "${idx:-0}" -ge 2 ]; then
        ok "$db.$tbl $n 行 (インデックス ${idx}個)"
      else
        # PostgreSQL 側の訂正 8番と同じ落とし穴だ — 行はあるのにインデックスがないと
        # エラーなしで測定値だけが倍単位でずれる。InnoDB は PK がそのまま物理配置なのでもっと大きくずれる。
        warn "$db.$tbl が $n 行なのにインデックスが ${idx:-0}個だ — index を回していない"
        if [ "$MODE" = "--check" ]; then
          say "       ./gradlew :$mod:bootRun --args=\"index --db=mysql\""
        else
          act "index 実行"; mgen "$mod" "index --db=mysql"
          ok "$db.$tbl インデックス $(nidx "$db" "$tbl")個"; CHANGED=1
        fi
      fi
    else
      if [ "$MODE" = "--check" ]; then warn "$db が空だ"; return; fi
      act "$db ロード (MySQL)"
      # データファイルは PostgreSQL 側と共有する。すでにあれば generate を飛ばす
      # (SF=10 なら生成だけで数分かかる)。
      if [ -n "$genarg" ] && [ ! -d "$HERE/$mod/data/$mod" ]; then
        mgen "$mod" "$genarg"
      fi
      case "$mod" in
        tpch)  mgen tpch  "schema --db=mysql" "load --db=mysql --dir=./data/tpch" "index --db=mysql" ;;
        tpcds) mgen tpcds "schema --db=mysql" "load --db=mysql"                   "index --db=mysql" ;;
      esac
      # 行数だけを出してはいけない — この節が存在する理由が「インデックスが抜けたままロードされた状態」だ。
      ok "$db.$tbl $(m "SELECT count(*) FROM $db.$tbl") 行 (インデックス $(nidx "$db" "$tbl")個)"; CHANGED=1
    fi
  }
  chk_data tpch  lineitem    tpch  "generate --sf=$SF --dir=./data/tpch"
  chk_data tpcds store_sales tpcds "generate --sales=$SALES"

  # sysbench_lab は gradle ではなく sysbench バイナリが埋める — コマンドが違う。
  #
  # **DB がないのと空なのを分ける必要がある。** 以前は information_schema.tables だけを
  # 数えて 0 なら「空だ、sysbench prepare を回せ」と案内していたが、DB 自体がないと
  # その案内は行き止まりだ — **sysbench は DB を作ってくれない**(実測: error 1049
  # Unknown database)。すると「restore-lab が指示したコマンドが Unknown database で落ちる」状態に
  # なる。tpch/tpcds は chk_data が DB を作るのに、ここだけ抜けていた。
  local SBDB; SBDB=$(m "SELECT count(*) FROM information_schema.schemata WHERE schema_name='sysbench_lab'")
  if [ "${SBDB:-0}" != "1" ]; then
    if [ "$MODE" = "--check" ]; then
      warn "DB sysbench_lab がない — この状態では sysbench prepare も Unknown database で落ちる"
      say  "       ./scripts/restore-lab.sh --mysql   # まず DB を作る"
    else
      act "DB sysbench_lab を作る"
      m  "CREATE DATABASE sysbench_lab CHARACTER SET utf8mb4" >/dev/null 2>&1 \
        || mr "CREATE DATABASE sysbench_lab CHARACTER SET utf8mb4" >/dev/null 2>&1
      SBDB=$(m "SELECT count(*) FROM information_schema.schemata WHERE schema_name='sysbench_lab'")
      if [ "${SBDB:-0}" != "1" ]; then
        warn "DB sysbench_lab を作れなかった — $MYUSER に CREATE 権限がなく root 接続もできない"
        say  "       MYSQL_ROOT_PASS=<パスワード> ./scripts/restore-lab.sh --mysql"
      else
        CHANGED=1
      fi
    fi
  fi
  local SB; SB=$(m "SELECT count(*) FROM information_schema.tables WHERE table_schema='sysbench_lab'")
  if [ "${SB:-0}" -gt 0 ]; then
    ok "sysbench_lab テーブル ${SB}個 (M-4~M-7 用)"
  elif [ "${SBDB:-0}" = "1" ]; then
    warn "sysbench_lab が空だ — scripts/sysbench/m4-m7-mysql.sh が回せない"
    say  "       sysbench oltp_read_write --mysql-host=$MYHOST --mysql-user=tuner --mysql-password=tuner \\"
    say  "         --mysql-db=sysbench_lab --tables=4 --table-size=1000000 prepare"
  fi

  # ── 5) 測定条件 ────────────────────────────────────────────────────
  # PostgreSQL 側は ALTER SYSTEM で戻すが、ここでは**報告だけする。**
  # 設定の出所が環境ごとに違うからだ — Docker なら docker/mysql/my.cnf(再起動が必要)、
  # ホストインストールなら /etc/mysql/...  SET GLOBAL で上書きするとファイルと実際の値がずれたまま残り、
  # 次の人が my.cnf を読んで間違った条件を前提にしてしまう。そのほうが悪い。
  local BP RL FL TI
  BP=$(m "SELECT round(@@innodb_buffer_pool_size/1024/1024)")
  RL=$(m "SELECT round(@@innodb_redo_log_capacity/1024/1024)")
  FL=$(m "SELECT @@innodb_flush_log_at_trx_commit")
  TI=$(m "SELECT @@transaction_isolation")
  say
  say "  測定条件 (docker/mysql/my.cnf の値が基準):"
  [ "${BP:-0}" = "1024" ] && ok "innodb_buffer_pool_size = ${BP}M" \
                          || warn "innodb_buffer_pool_size = ${BP}M (基準 1024M) — hit rate の実習値がずれる"
  [ "${RL:-0}" = "1024" ] && ok "innodb_redo_log_capacity = ${RL}M" \
                          || warn "innodb_redo_log_capacity = ${RL}M (基準 1024M) — M-7 が圧力を作れないか、作りすぎる"
  [ "${FL:-}" = "1" ]     && ok "innodb_flush_log_at_trx_commit = 1" \
                          || warn "innodb_flush_log_at_trx_commit = $FL (基準 1) — コミット耐久性が違うと TPS が丸ごと違う"
  [ "${TI:-}" = "REPEATABLE-READ" ] && ok "transaction_isolation = $TI" \
                          || warn "transaction_isolation = $TI (基準 REPEATABLE-READ) — ギャップロックの実習が変わる"
  say "  ※ m4-m7-mysql.sh は redo・耐久性を実習中に変え、**最後に元の値に戻す。**"
  say "     途中で切れていれば上の値がその痕跡だ。戻すには:"
  say "       mysql -u tuner -ptuner -e \"SET GLOBAL innodb_redo_log_capacity=1073741824;\""

  # ── 6) 実習の残留物 ──────────────────────────────────────────────────
  # mt-*-mysql.sh は自分で消すが、途中で切れると残る。残った li_ac/ss_ac は
  # 次の実行の ① 測定を黙って変え、残った mt_n* DB 25個は SHOW DATABASES を埋め尽くす。
  local L_TBL L_DB L_USR
  L_TBL=$(m "SELECT count(*) FROM information_schema.tables
              WHERE (table_schema='tpch'  AND table_name IN ('li_a','li_ac','li_part','li_bad','v_li'))
                 OR (table_schema='tpcds' AND table_name IN ('ss_a','ss_ac','ss_part','ss_bad','v_ss'))")
  L_DB=$(m "SELECT count(*) FROM information_schema.schemata
             WHERE schema_name LIKE 'mt\_n%' OR schema_name LIKE 'mt\_s%'")
  L_USR=$(m "SELECT count(*) FROM mysql.user WHERE user='mt_app'")
  say
  if [ "${L_TBL:-0}" = "0" ] && [ "${L_DB:-0}" = "0" ] && [ "${L_USR:-0}" = "0" ]; then
    ok "実習の残留物なし"
  else
    warn "実習の残留物 — テーブル/ビュー ${L_TBL:-0} / DB ${L_DB:-0}個 / アカウント mt_app ${L_USR:-0}"
    say  "     残ると次の測定が**エラーなしで**変わる。消すには:"
    say  "       mysql -u tuner -ptuner -e \"DROP TABLE IF EXISTS tpch.li_a, tpch.li_ac, tpch.li_part, tpch.li_bad;\" \\"
    say  "         -e \"DROP VIEW IF EXISTS tpch.v_li; DROP FUNCTION IF EXISTS tpch.app_tenant;\" \\"
    say  "         -e \"DROP TABLE IF EXISTS tpcds.ss_a, tpcds.ss_ac, tpcds.ss_part, tpcds.ss_bad;\" \\"
    say  "         -e \"DROP VIEW IF EXISTS tpcds.v_ss; DROP FUNCTION IF EXISTS tpcds.app_store;\" \\"
    say  "         -e \"DROP USER IF EXISTS 'mt_app'@'%';\""
    say  "       # mt_n0..24 / mt_s1..N は数が多い — 一行で:"
    say  "       mysql -N -B -u tuner -ptuner -e \"SELECT concat('DROP DATABASE \\\`',schema_name,'\\\`;')"
    say  "         FROM information_schema.schemata WHERE schema_name LIKE 'mt\\_n%' OR schema_name LIKE 'mt\\_s%'\" \\"
    say  "         | mysql -u tuner -ptuner"
  fi

  say
  if [ "$MODE" = "--check" ]; then
    say "点検だけした。復旧するには --check なしで再実行する。"
  elif [ "$CHANGED" = "1" ]; then
    say "復旧完了。すぐに実習を続けられる:"
    say "  ./scripts/tpch/mt-tenant-isolation-mysql.sh"
    say "  ./scripts/tpcds/mt-tenant-isolation-mysql.sh"
  else
    say "直すものはなかった。"
  fi
  return 0
}
