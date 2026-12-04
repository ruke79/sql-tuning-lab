#!/usr/bin/env bash
# §T-9 並行性・完結編: **`FOR SHARE` 修正版は上位の分離レベルでも成り立つか。**
#
# t9-concurrency.sh が残した宿題である。そこで素朴なトリガーのドリフトを `FOR SHARE` で直したが、
# その検証はすべて READ COMMITTED でのものだった。引き継ぎノートにこう書いておいた —
# 「REPEATABLE READ / SERIALIZABLE ではシリアライズ失敗によりリトライが必要になり得る。」
# 本スクリプトがそれを測る。
#
# 結論から: **上位の分離レベルはドリフトを防ぐのではなく、書き込みを失敗させる。**
# `FOR SHARE` は RC で必要だった仕掛けだが、RR/SER ではその仕掛けがそのまま失敗地点になる。
# だからこの節の本当のテーマは分離レベルではなく**リトライ方針**である。
#
#   ① 狙い撃ちのハザードを 3 つの分離レベルで — 書き込みの成否とドリフトを**別々に**見る。
#      (ドリフト 0 は安全を意味しない。書き込みがそもそも起きなかったのかもしれない。)
#   ② 負荷下での失敗率とリトライコスト — pgbench 16 の --max-tries / --failures-detailed。
#   ③ 失敗の後、派生テーブルが壊れていないかを確認。
#
# 使い方:
#   ./t9-isolation-levels.sh            # すべて (約 3 分)
#   SECS=20 CLIENTS=16 ./t9-isolation-levels.sh
#   ONLY=1 ./t9-isolation-levels.sh     # 狙い撃ちハザードのみ
#   KEEP=1 ./t9-isolation-levels.sh     # トリガー/派生テーブルを残す
#
# 前提条件: tpch ロード + インデックス。pgbench 16 以上(--max-tries が必要)。
#
# **データを原状復帰する。** 負荷が customer 1~50 のセグメントを変えるので、開始前にバックアップし
# 最後に戻す。lineitem は挿入して削除するトランザクションなので正味の変化はない。
set -uo pipefail

SECS="${SECS:-8}"
CLIENTS="${CLIENTS:-8}"
JOBS="${JOBS:-4}"
NCUST="${NCUST:-50}"
ONLY="${ONLY:-123}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
export PGPASSWORD="${PGPASSWORD:-tuner}"
PGUSER_="${PGUSER:-tuner}"
DB=tpch
TMPD="${TMPDIR:-/tmp}/t9iso.$$"

want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
# クライアントはホストにあることも、コンテナ内にしかないこともある。ないのを放置すると
# psql 呼び出しがすべて空値を返し、その空値が**別の診断に化ける** —
# 実際に "psql: command not found" の後に「lineitem にインデックスがない」と表示され、
# ユーザーが正常な DB に index を再実行した。そこでここで分岐させておき、
# 下の pg_precheck が「クライアントなし」「接続不可」「インデックスなし」を区別して伝える。
CONTAINER="${CONTAINER:-tuninglab-postgres}"
if command -v psql >/dev/null 2>&1; then
  PG_VIA=host
else
  PG_VIA=docker
fi
if [ "$PG_VIA" = host ]; then
  q()  { psql -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" -d "$DB" -X -q -tAc "$1" 2>&1; }
  PGBENCH(){ pgbench -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" "$@"; }
else
  q()  { docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" psql -U "$PGUSER_" -d "$DB" -X -q -tAc "$1" 2>&1; }
  PGBENCH(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" pgbench -U "$PGUSER_" "$@"; }
fi
# 診断を混ぜない — 原因ごとに別のメッセージを出す。
pg_precheck() {
  if [ "$PG_VIA" = docker ] && ! command -v docker >/dev/null 2>&1; then
    echo "  [中断] psql も docker もない。どちらか一方を:"
    echo "         sudo apt install postgresql-client"
    echo "         docker compose -f docker/docker-compose.yml up -d postgres"
    exit 1
  fi
  # この時点で sql() はまだ定義前かもしれない(スクリプトごとに順序が異なる)。
  # 定義済みの方を選んで直接叩いてみる。
  local ok=""
  if declare -f PSQL >/dev/null 2>&1; then ok=$(PSQL -tAc "SELECT 1" 2>/dev/null)
  elif declare -f q >/dev/null 2>&1;    then ok=$(q "SELECT 1" 2>/dev/null); fi
  if ! printf %s "$ok" | grep -q 1; then
    echo "  [中断] PostgreSQL に接続できない (経路: $PG_VIA)。"
    [ "$PG_VIA" = docker ] && echo "         docker start $CONTAINER   # コンテナ名が異なれば CONTAINER=... で指定する"
    echo "         ./scripts/restore-lab.sh --check"
    exit 1
  fi
}
# コンテナ経路では -f に渡すファイルが**コンテナ内に**なければならない。パスを置き換える。
pg_stage() {
  if [ "$PG_VIA" = host ]; then printf %s "$1"; return; fi
  docker cp "$1" "$CONTAINER:/tmp/$(basename "$1")" >/dev/null 2>&1
  printf %s "/tmp/$(basename "$1")"
}

# ── 規模ガード ── (sql の定義より後であること — 前に置いたら "sql: command not found" が出た)
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_scale-guard.inc"
# NLI は下(130 行目)で決まるのでここで直接数える — 前で使うと unbound になる。
scale_guard "$(q "SELECT count(*) FROM lineitem")" 1 "$0"

pg_precheck

# -f で渡すファイルはコンテナ経路ではコンテナ内になければならない — pg_stage が移す。
if [ "$PG_VIA" = host ]; then
  qf() { psql -h "$PGHOST_" -p "$PGPORT_" -U "$PGUSER_" -d "$DB" -X -q -f "$1" 2>&1; }
else
  qf() { docker exec -i -e PGPASSWORD=tuner "$CONTAINER" psql -U "$PGUSER_" -d "$DB" -X -q -f "$(pg_stage "$1")" 2>&1; }
fi
qx() { local o; o=$(q "$1"); case "$o" in *ERROR*) echo "  [中断] 準備に失敗: $1"; echo "  $o"; exit 1;; esac; }

dispw() { local b k; b=$(printf %s "$1" | wc -c); k=$(printf %s "$1" | LC_ALL=C tr -dc '\200-\277' | wc -c)
          echo $(( b - k / 2 )); }
padr()  { local n; n=$(dispw "$1"); printf "%s" "$1"; while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; }
padl()  { local n; n=$(dispw "$1"); while [ "$n" -lt "$2" ]; do printf " "; n=$((n+1)); done; printf "%s" "$1"; }

# **バージョン確認には PGBENCH ラッパーを使ってはならない。** ラッパーが -U を前に差し込むが、
# pgbench は他のオプションが先にあると --version を拒否する:
#   pgbench --version          → pgbench (PostgreSQL) 16.13
#   pgbench -U tuner --version → unrecognized option '--version'
# そのため「pgbench が見つからない」と表示された — コンテナにはちゃんとあるのに。
# メタオプションは引数を差し込まずそのまま呼ぶ。
if [ "$PG_VIA" = host ]; then
  pgbench_ver(){ pgbench --version 2>&1; }
else
  pgbench_ver(){ docker exec -i "$CONTAINER" pgbench --version 2>&1; }
fi
PGBVRAW=$(pgbench_ver)
PGBV=$(printf %s "$PGBVRAW" | grep -oE "[0-9]+" | head -1)
if [ -z "$PGBV" ]; then
  echo "  [中断] pgbench のバージョンを読めなかった (経路: $PG_VIA)。"
  echo "         受け取った出力: ${PGBVRAW:-(なし)}"
  [ "$PG_VIA" = docker ] && echo "         確認: docker exec -i $CONTAINER pgbench --version"
  exit 1
fi
if [ "${PGBV:-0}" -lt 14 ]; then
  echo "  [中断] pgbench $PGBV である。--max-tries は 14 以上でしか使えない — ② を測れない。"
  exit 1
fi
NLI=$(q "SELECT count(*) FROM lineitem"); case "$NLI" in ''|*[!0-9]*) echo "tpch を読めなかった: $NLI"; exit 1;; esac
[ "$NLI" -lt 100000 ] && { echo "  [中断] lineitem が ${NLI} 行しかない。先にロードすること。"; exit 1; }

mkdir -p "$TMPD"
cleanup() {
  # データの原状復帰が先 — 実験が失敗しても tpch は元に戻しておく。
  q "UPDATE customer c SET c_mktsegment=b.c_mktsegment FROM t9_iso_bak b
      WHERE c.c_custkey=b.c_custkey AND c.c_mktsegment IS DISTINCT FROM b.c_mktsegment" >/dev/null 2>&1
  q "DELETE FROM lineitem WHERE l_comment='t9iso'" >/dev/null 2>&1
  q "DROP INDEX IF EXISTS idx_t9iso" >/dev/null 2>&1
  if [ "${KEEP:-0}" != "1" ]; then
    q "DROP TRIGGER IF EXISTS t_sync_li ON lineitem;
       DROP TRIGGER IF EXISTS t_sync_ord ON orders;
       DROP TRIGGER IF EXISTS t_sync_cust ON customer;" >/dev/null 2>&1
    q "DROP FUNCTION IF EXISTS sync_li() CASCADE; DROP FUNCTION IF EXISTS sync_ord() CASCADE;
       DROP FUNCTION IF EXISTS sync_cust() CASCADE;" >/dev/null 2>&1
    q "DROP TABLE IF EXISTS lineitem_denorm" >/dev/null 2>&1
  fi
  q "DROP TABLE IF EXISTS t9_iso_bak" >/dev/null 2>&1
  rm -rf "$TMPD"
}
trap cleanup EXIT

echo "§T-9 並行性・完結 — FOR SHARE 修正版の分離レベル別検証"
echo "  lineitem ${NLI} 行 / クライアント ${CLIENTS} / 条件あたり ${SECS} 秒 / pgbench $PGBV"
echo

echo "準備: 派生テーブルと FOR SHARE トリガーを設置する (約 20 秒)"
qx "DROP TABLE IF EXISTS t9_iso_bak"
qx "CREATE TABLE t9_iso_bak AS SELECT c_custkey, c_mktsegment FROM customer WHERE c_custkey <= $NCUST"

# **測定トランザクション内の DELETE が lineitem 全体を走査していた。**
#   DELETE FROM lineitem WHERE l_linenumber = 90+:client_id AND l_comment='t9iso'
# lineitem の PK は (l_orderkey, l_linenumber) なので先頭列は l_orderkey —
# l_linenumber 単独の条件には使えない。l_comment のインデックスもない。だから順次スキャンになり、
# pg_stat_statements に mean 1,719ms / 467 回として記録された(SF=10, 6千万行)。
# その 1.7 秒がトランザクション内にあるので、**測っていたのは分離レベルではなく順次スキャン**だった。
# 部分インデックスでインデックススキャンにする。実験行にしか付かないのでほぼタダで、
# 作成は 1 回の全体スキャンだが、トランザクションごとに走査するより圧倒的に安い。
# cleanup で削除する — 残すと次の実習の lineitem 書き込みに付いてしまう。
echo "  実験行専用の部分インデックスを作る (なければ DELETE が lineitem を丸ごと走査する)..."
qx "CREATE INDEX IF NOT EXISTS idx_t9iso ON lineitem (l_linenumber) WHERE l_comment='t9iso'"
q "SET client_min_messages=warning; DROP TABLE IF EXISTS lineitem_denorm CASCADE" >/dev/null
qx "CREATE TABLE lineitem_denorm (
      l_orderkey BIGINT NOT NULL, l_linenumber INTEGER NOT NULL,
      l_extendedprice DECIMAL(15,2) NOT NULL, l_discount DECIMAL(15,2) NOT NULL,
      l_shipdate DATE NOT NULL, c_mktsegment CHAR(10) NOT NULL,
      o_orderdate DATE NOT NULL, o_shippriority INTEGER NOT NULL,
      CONSTRAINT pk_ld PRIMARY KEY (l_orderkey, l_linenumber))"
qx "INSERT INTO lineitem_denorm
      SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,l.l_shipdate,
             c.c_mktsegment,o.o_orderdate,o.o_shippriority
        FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                        JOIN customer c ON o.o_custkey=c.c_custkey"
qx "ANALYZE lineitem_denorm"

cat > "$TMPD/trg.sql" <<'EOSQL'
-- t9-concurrency.sh の修正版と同じ: 3 経路とも上位の行を FOR SHARE でロックして読む。
CREATE OR REPLACE FUNCTION sync_li() RETURNS trigger AS $$
DECLARE seg CHAR(10); od DATE; sp INTEGER;
BEGIN
  IF TG_OP='DELETE' THEN
    DELETE FROM lineitem_denorm WHERE l_orderkey=OLD.l_orderkey AND l_linenumber=OLD.l_linenumber;
    RETURN OLD;
  END IF;
  IF TG_OP='UPDATE' THEN
    DELETE FROM lineitem_denorm WHERE l_orderkey=OLD.l_orderkey AND l_linenumber=OLD.l_linenumber;
  END IF;
  SELECT c.c_mktsegment,o.o_orderdate,o.o_shippriority INTO seg,od,sp
    FROM orders o JOIN customer c ON o.o_custkey=c.c_custkey
   WHERE o.o_orderkey=NEW.l_orderkey FOR SHARE OF o, c;
  IF FOUND THEN
    INSERT INTO lineitem_denorm VALUES (NEW.l_orderkey,NEW.l_linenumber,NEW.l_extendedprice,
           NEW.l_discount,NEW.l_shipdate,seg,od,sp);
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sync_ord() RETURNS trigger AS $$
DECLARE seg CHAR(10);
BEGIN
  IF NEW.o_orderdate IS DISTINCT FROM OLD.o_orderdate
     OR NEW.o_shippriority IS DISTINCT FROM OLD.o_shippriority THEN
    UPDATE lineitem_denorm SET o_orderdate=NEW.o_orderdate, o_shippriority=NEW.o_shippriority
     WHERE l_orderkey=NEW.o_orderkey;
  END IF;
  IF NEW.o_custkey IS DISTINCT FROM OLD.o_custkey THEN
    SELECT c_mktsegment INTO seg FROM customer WHERE c_custkey=NEW.o_custkey FOR SHARE;
    UPDATE lineitem_denorm SET c_mktsegment=seg WHERE l_orderkey=NEW.o_orderkey;
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION sync_cust() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
     WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=NEW.c_custkey FOR SHARE);
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS t_sync_li ON lineitem;
DROP TRIGGER IF EXISTS t_sync_ord ON orders;
DROP TRIGGER IF EXISTS t_sync_cust ON customer;
CREATE TRIGGER t_sync_li   AFTER INSERT OR UPDATE OR DELETE ON lineitem FOR EACH ROW EXECUTE FUNCTION sync_li();
CREATE TRIGGER t_sync_ord  AFTER UPDATE ON orders   FOR EACH ROW EXECUTE FUNCTION sync_ord();
CREATE TRIGGER t_sync_cust AFTER UPDATE ON customer FOR EACH ROW EXECUTE FUNCTION sync_cust();
EOSQL
O=$(qf "$TMPD/trg.sql"); case "$O" in *ERROR*) echo "トリガーの設置に失敗: $O"; exit 1;; esac
echo "  完了 (派生 $(q "SELECT count(*) FROM lineitem_denorm") 行)"
echo

LEVELS=('read\ committed:READ COMMITTED' 'repeatable\ read:REPEATABLE READ' 'serializable:SERIALIZABLE')

# ══════════════════════════════════════════════════════════════════════
if want 1; then
echo "── ① 狙い撃ちハザード H1 — 3 つの分離レベルで何が変わるか ──"
echo
echo "  A: 顧客1 のセグメントを変更し、まだコミットしていない"
echo "  B: その間に注文1 を顧客1 へ移す → トリガーが customer を FOR SHARE で読む"
echo
OTHER=$(q "SELECT o_custkey FROM orders WHERE o_orderkey=1 AND o_custkey<>1
           UNION ALL SELECT o_custkey FROM orders WHERE o_custkey<>1 LIMIT 1")
printf "  %s%-12s %s\n" "$(padr 分離レベル 18)" "Bの書き込み" "派生テーブル"
printf "  %s\n" "-------------------------------------------------------------------------"
for e in "${LEVELS[@]}"; do
  LBL="${e#*:}"
  q "UPDATE orders SET o_custkey=$OTHER WHERE o_orderkey=1" >/dev/null
  q "UPDATE customer SET c_mktsegment='MACHINERY' WHERE c_custkey=1" >/dev/null
  ( q "BEGIN; UPDATE customer SET c_mktsegment='H1X' WHERE c_custkey=1; SELECT pg_sleep(2); COMMIT;" >/dev/null ) &
  sleep 0.7
  OUT=$(q "BEGIN ISOLATION LEVEL $LBL; UPDATE orders SET o_custkey=1 WHERE o_orderkey=1; COMMIT;")
  wait
  case "$OUT" in
    *"could not serialize"*) VERD="**失敗(40001)**";;
    *ERROR*)                 VERD="エラー";;
    *)                       VERD="成功";;
  esac
  D=$(q "SELECT CASE WHEN d.c_mktsegment IS DISTINCT FROM c.c_mktsegment
                     THEN 'ドリフトあり' ELSE '一致' END
           FROM lineitem_denorm d JOIN orders o ON d.l_orderkey=o.o_orderkey
           JOIN customer c ON o.o_custkey=c.c_custkey WHERE d.l_orderkey=1 LIMIT 1")
  printf "  %s%s %s\n" "$(padr "$LBL" 18)" "$(padr "$VERD" 20)" "$D"
done
q "UPDATE orders SET o_custkey=$OTHER WHERE o_orderkey=1" >/dev/null
echo
echo "  **右の列だけ見ると 3 つとも安全に見える。真ん中の列を併せて見る必要がある。**"
echo "   · READ COMMITTED — B が成功する。FOR SHARE が A のコミットを待ってから新しい値を読む。"
echo "     t9-concurrency.sh が直したのはまさにこの経路である。"
echo "   · REPEATABLE READ / SERIALIZABLE — B が**死ぬ。** スナップショットが固定されているので「自分が見ていた行が"
echo "     その間に変わった」ことになり、リトライ以外に手がない。"
echo "     ドリフトがないのは安全だからではなく、**書き込みがそもそも起きなかったから**だ。"
echo "   → 上位の分離レベルはこの問題を解決しない。**移す**だけだ — 整合性の問題から可用性の問題へ。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 2; then
echo "── ② 負荷下で — リトライ方針がなければどれだけ失うか ──"
echo
cat > "$TMPD/wa.sql" <<EOF
\\set c random(1, $NCUST)
\\set s random(1, 5)
BEGIN;
UPDATE customer SET c_mktsegment =
  CASE :s WHEN 1 THEN 'BUILDING' WHEN 2 THEN 'AUTOMOBILE' WHEN 3 THEN 'MACHINERY'
          WHEN 4 THEN 'HOUSEHOLD' ELSE 'FURNITURE' END
 WHERE c_custkey = :c;
END;
EOF
cat > "$TMPD/wb.sql" <<EOF
\\set c random(1, $NCUST)
BEGIN;
INSERT INTO lineitem (l_orderkey,l_partkey,l_suppkey,l_linenumber,l_quantity,l_extendedprice,
  l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,l_receiptdate,
  l_shipinstruct,l_shipmode,l_comment)
SELECT o_orderkey,1,1,90+:client_id,1,100.00,0.05,0.05,'N','O',
  DATE '1995-01-01',DATE '1995-01-01',DATE '1995-01-01','DELIVER','AIR','t9iso'
  FROM orders WHERE o_custkey = :c LIMIT 1;
DELETE FROM lineitem WHERE l_linenumber = 90+:client_id AND l_comment='t9iso';
END;
EOF
echo "  ワークロードの半分は顧客セグメント変更(sync_cust)、半分は lineitem 挿入(sync_li の FOR SHARE)。"
echo "  顧客を ${NCUST} 人に絞って競合を作る。lineitem は挿入してすぐ削除するので正味の変化はない。"
echo
printf "  %s%s %10s %8s %8s %9s\n" "$(padr 分離レベル 18)" "$(padr リトライ 20)" \
  "$(padl TPS 10)" "$(padl 失敗 8)" "$(padl 失敗率 8)" "$(padl リトライ数 9)"
printf "  %s\n" "-------------------------------------------------------------------------"
declare -A T1 FAIL1 NTX1 T10 FAIL10
for e in "${LEVELS[@]}"; do
  LVL="${e%%:*}"; LBL="${e#*:}"
  for MT in 1 10; do
    # **-f で渡すファイルはコンテナ内になければならない。** 他のスクリプトの -f は pg_stage で
    # 包んでいたがここだけ漏れていた — docker 経路で pgbench がホストのパスを見つけられず落ち、
    # 表が丸ごと 0 と ? で出力された(TPS 0 / 失敗 ? / リトライ 0)。そして ③ がその上で
    # 「シリアライズ失敗を数百件出した後」と言っていた — 1 件も出ていないのに。
    R=$(PGOPTIONS="-c default_transaction_isolation=$LVL" \
        PGBENCH -d "$DB" -n \
          -f "$(pg_stage "$TMPD/wa.sql")" -f "$(pg_stage "$TMPD/wb.sql")" \
          -c "$CLIENTS" -j "$JOBS" -T "$SECS" \
          --max-tries=$MT --failures-detailed 2>&1)
    TPS=$(echo "$R" | grep -oE "^tps = [0-9.]+" | grep -oE "[0-9.]+" | head -1)
    # **空値を 0 と表示して済ませない。** なぜ空なのかを示す。
    if [ -z "$TPS" ]; then
      echo "  [中断] pgbench が結果を出さなかった (分離レベル $LVL, max-tries=$MT)。"
      printf "%s\n" "$R" | sed 's/^/         /' | head -8
      exit 1
    fi
    FAIL=$(echo "$R" | grep -oE "number of failed transactions: [0-9]+" | grep -oE "[0-9]+" | head -1)
    RETR=$(echo "$R" | grep -oE "number of transactions retried: [0-9]+" | grep -oE "[0-9]+" | head -1)
    # 失敗率 — **TPS 列だけ見ると正反対に読んでしまう。** 失敗したトランザクションは早く死ぬので安く、
    # そのため「よく失敗する設定」が「速い設定」に見える。実際に SERIALIZABLE・リトライなしが
    # 2065 tps で表の中で最速だったが、そのうち 1647 件が失敗だった。比率を併せて出力する。
    FRATE=$(awk -v f="${FAIL:-0}" -v t="${TPS:-0}" -v s="$SECS" \
            'BEGIN{ d=t*s+f; if(d>0) printf "%.1f%%", f*100/d; else printf "?" }')
    if [ "$MT" = 1 ]; then
      T1["$LBL"]="$TPS"; FAIL1["$LBL"]="${FAIL:-0}"
      # 標本サイズ = tps × 秒。失敗「件数」はこれに比例するので、件数だけ見て
      # 倍率を語ると規模の異なる実行同士を比較できない — 比率に直しておく。
      NTX1["$LBL"]=$(awk -v t="${TPS:-0}" -v s="$SECS" 'BEGIN{printf "%.0f", t*s}')
      RL="なし (max-tries=1)"
    else
      RL="あり (max-tries=10)"; T10["$LBL"]="$TPS"; FAIL10["$LBL"]="${FAIL:-0}"
    fi
    printf "  %s%s %10s %8s %8s %9s\n" "$(padr "$LBL" 18)" "$(padr "$RL" 20)" \
      "$(printf '%.0f' "${TPS:-0}")" "${FAIL:-?}" "$FRATE" "${RETR:-0}"
  done
done
echo
echo "  読み方 — **TPS 列を生産性として読むな。失敗率の列と併せて見る必要がある。**"
echo "   失敗したトランザクションは早く死ぬので安い。だからよく失敗する設定が表では速く見える。"
# RC が遅いのはできないからではなく**待つから**だ。RR/SER は待たずに死ぬから速い。
# この対比を数字で示さないと、表がちょうど逆に読まれる。
if [ -n "${T1[READ COMMITTED]:-}" ] && [ -n "${T1[SERIALIZABLE]:-}" ]; then
  RCX=$(printf '%.0f' "${T1[READ COMMITTED]}"); SEX=$(printf '%.0f' "${T1[SERIALIZABLE]}")
  if awk -v a="$SEX" -v b="$RCX" 'BEGIN{exit !(a+0>b+0)}'; then
    echo "   · リトライなしの場合、SERIALIZABLE(${SEX} tps) が READ COMMITTED(${RCX} tps) より速い。"
    echo "     **多くこなしたのではなく、早く諦めただけだ** — 失敗 ${FAIL1[SERIALIZABLE]:-?} vs ${FAIL1[READ COMMITTED]:-?} 件。"
    echo "     RC は FOR SHARE が先行トランザクションのコミットを**待つので**遅く、"
    echo "     RR/SER はスナップショットが固定されていて待たずに**死ぬので**速い。"
  fi
fi
echo "   · READ COMMITTED は失敗が 0 である。FOR SHARE が待ってから読むのでリトライの必要がない。"
# 「リトライしても TPS はほとんど減らない」と固定文にしていた。実測は 1223 → 398 で 67% 減だった。
if [ -n "${T1[REPEATABLE READ]:-}" ] && [ -n "${T10[REPEATABLE READ]:-}" ]; then
  RR1=$(printf '%.0f' "${T1[REPEATABLE READ]}"); RRA=$(printf '%.0f' "${T10[REPEATABLE READ]}")
  echo "   · REPEATABLE READ は失敗が出て(${FAIL1[REPEATABLE READ]:-?} 件)、リトライするとほぼすべて回復する"
  echo "     (残った失敗 ${FAIL10[REPEATABLE READ]:-?} 件)。その代わり TPS は ${RR1} → ${RRA} に変わる —"
  if awk -v a="$RRA" -v b="$RR1" 'BEGIN{exit !(a+0 < b+0*0.8)}'; then
    echo "     $(awk -v a="$RR1" -v b="$RRA" 'BEGIN{printf "%.0f%%", (a-b)*100/a}') 減った。リトライはタダではない:"
    echo "     失敗していたトランザクションが今は**最後まで進むので**(待ちを含む)1 件あたりの時間が長くなる。"
    echo "     つまりリトライなしの高い TPS は、失った仕事を数えていない値だった。"
  else
    echo "     ほとんど減らなかった — このワークロードではリトライの代償が小さいということだ。"
  fi
fi
# 倍率を固定文にしない — 測って書く。参考までに 2 つの規模で 8 倍前後と一貫していた
# (SF=0.5: 151/19 = 7.9 倍, SF=10: 17/2 = 8.5 倍)。それでも「10 倍」とは固定しない。
# キーは**表示用ラベル**である(LEVELS の 'serializable:SERIALIZABLE' の右側)。
# 小文字のキーで読んだら set -u の下で unbound variable で落ちた。
SERR=$(awk -v a="${FAIL1[SERIALIZABLE]:-0}" -v b="${FAIL1[REPEATABLE READ]:-0}" \
        'BEGIN{ if (b+0>0) printf "%.1f倍", a/b; else print "(RR の失敗が 0 なので計算不可)" }')
echo "   · SERIALIZABLE の失敗は RR の **${SERR}** である。RR は「自分がロックした行が変わった」しか捕まえないが"
echo "     SER は**読み取り-書き込みの依存関係まで**捕まえるからだ。リトライを付けるとほとんど回復する代わりに"
echo "     その分仕事を 2 回するので TPS が落ち、10 回を使い切っても失敗するものが残り得る。"
echo "   → **リトライ方針のないアプリケーションで SERIALIZABLE を有効にするのは、設定ではなく事故である。**"
echo "     そしてこのワークロードでは RC + FOR SHARE がすでに整合性を与えるので、上位の分離レベルに"
echo "     上げて新たに得るものはない — コストだけがある。"
echo
fi

# ══════════════════════════════════════════════════════════════════════
if want 3; then
echo "── ③ 失敗は残骸を残すか ──"
echo
DR=$(q "WITH truth AS (
   SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,l.l_shipdate,
          c.c_mktsegment,o.o_orderdate,o.o_shippriority
   FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                   JOIN customer c ON o.o_custkey=c.c_custkey)
 SELECT (SELECT count(*) FROM (SELECT * FROM truth EXCEPT SELECT * FROM lineitem_denorm) x)
      + (SELECT count(*) FROM (SELECT * FROM lineitem_denorm EXCEPT SELECT * FROM truth) y)")
LEFT=$(q "SELECT count(*) FROM lineitem WHERE l_comment='t9iso'")
# 「数百件」が固定文になっていた。SF=10 では 19 件だった — 規模が変われば件数も変わる。
TOTF=$(( ${FAIL1[REPEATABLE READ]:-0} + ${FAIL1[SERIALIZABLE]:-0} ))
echo "  ② でシリアライズ失敗を ${TOTF} 件出した後の状態:"
if [ "${NTX1[SERIALIZABLE]:-0}" -lt 300 ]; then
  echo "  ※ 今回の実行は条件あたり約 ${NTX1[SERIALIZABLE]} 件しか回らなかった(${SECS} 秒 × $(printf '%.0f' "${T1[SERIALIZABLE]:-0}") tps)。"
  # SECS・CLIENTS は位置引数ではなく環境変数である(スクリプト冒頭参照)。
  echo "    時間を延ばせば標本が大きくなる: SECS=$(( SECS * 4 )) $0"
  echo "    失敗の**件数**はその分小さく出る — 規模の異なる実行とは件数ではなく"
  echo "    **比率**で比較すること(今回の SER 失敗率 $(awk -v f="${FAIL1[SERIALIZABLE]:-0}" -v n="${NTX1[SERIALIZABLE]:-1}" 'BEGIN{printf "%.0f%%", f*100/n}'))。"
fi
echo "    派生テーブルの不一致行: $DR   (0 であること)"
echo "    残った実験用 lineitem: $LEFT   (0 であること)"
echo
echo "  失敗したトランザクションは**丸ごとロールバックされる** — トリガーが書いた派生行も一緒に消える。"
echo "  だから上位の分離レベルの代償は「壊れたデータ」ではなく**終わらなかった仕事**である。"
echo "  これは良い知らせであり危険な知らせでもある: 整合性チェックではこの損失は捕まらない。"
echo "  → リトライ方針の有無はデータを見ても分からず、**失敗率を測って**初めて分かる。"
echo
fi

echo "まとめ: FOR SHARE 修正版は 3 つの分離レベルすべてで派生テーブルを壊さない。"
echo "  ただし RC では待ってから書き、RR/SER では失敗して引き下がる。"
echo "  **分離レベルを上げるのはこの問題の解法ではない。** 必要なのはリトライ方針である。"
echo
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — トリガーと lineitem_denorm を残す。"
else
  # 原状復帰の確認はバックアップテーブルを削除する**前に**行う必要がある。
  q "UPDATE customer c SET c_mktsegment=b.c_mktsegment FROM t9_iso_bak b
      WHERE c.c_custkey=b.c_custkey AND c.c_mktsegment IS DISTINCT FROM b.c_mktsegment" >/dev/null
  DIFF=$(q "SELECT count(*) FROM customer c JOIN t9_iso_bak b USING (c_custkey)
             WHERE c.c_mktsegment IS DISTINCT FROM b.c_mktsegment")
  cleanup; trap - EXIT
  echo "  後片付けした (tpch の元データは元に戻した):"
  echo "    残ったトリガー     $(q "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't\\_sync%'")"
  echo "    派生テーブル     $(q "SELECT count(*) FROM pg_tables WHERE tablename='lineitem_denorm'")"
  echo "    戻らなかったセグメント  ${DIFF}"
  echo "    実験用 lineitem $(q "SELECT count(*) FROM lineitem WHERE l_comment='t9iso'")   (すべて 0 であること)"
fi
