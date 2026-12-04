#!/usr/bin/env bash
# §T-9 並行性の検証: トリガ同期は複数セッションでも安全か。
#
# t9-trigger-sync.sh は単一セッションでドリフト0を確認した。このスクリプトはその結論が
# 並行実行でも成り立つかを見る。結論から言うと: **成り立たない。**
#
# このスクリプトが示すもの
#   1) トリガの同時書き込みスループットのコスト (pgbench)
#   2) ランダムな負荷ではドリフトが捕まらないという事実 (偽りの安心)
#   3) 狙い撃ちするとドリフトが再現するという事実 (READ COMMITTED の異常現象)
#   4) FOR SHARE で直り、スループットの損はほとんどないという事実
#
# 核心の教訓: 派生データの整合性は負荷テストでは検証されない。
#            「この2つのトランザクションが重なったらどうなるか」を手で詰める必要がある。
#
# 使い方:
#   ./t9-concurrency.sh            # 8 clients / 20秒
#   ./t9-concurrency.sh 16 30      # 16 clients / 30秒
#
# 前提条件: schema → load → **index** 完了
#   ※ index を忘れると lineitem に PK がなく ON CONFLICT が無力化され、重複が入る。
#     実際にそのミスをして測定値が 39倍ずれた(訂正リスト 8番)。
set -uo pipefail

CLIENTS="${1:-8}"
SECS="${2:-20}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
# work_mem — 大きなハッシュ・ソートがディスクに溢れないよう、**このスクリプトが開くセッションだけに**かける。
# PGOPTIONS は libpq の環境変数なので psql と pgbench の両方に渡る。
# サーバーのデフォルト値には触れない — 他の実習の測定条件を変えないためである。
#
# work_mem は**あらかじめ確保する量ではなく上限**である。溢れることがなければ上げても
# 何も起きず(200万行 tpcds・SF=0.5 tpch で 64MB と 4GB が同一)、
# **超えた瞬間から支配的になる** — ハッシュがディスクに流れ、コストが階段状に跳ねる。
# その境界は思ったより低い: t7 の UNION はファクト200万行あたり約 28.7MB を使うので、
# デフォルト 64MB を超える地点は約 457万行である(億単位ではない)。
# 溢れているかは EXPLAIN の 'Batches: N(N>1)' / 'Disk Usage' で判別する。
#
# ただし演算ノードごと・並列ワーカーごとにかかるので、RAM の小さいマシンでは低めにすること:
#   WORK_MEM=512MB ./<script>.sh
WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"


# export しないと pgbench(下の bench())が同じ認証情報を使えない。関数の中だけに置くと pgbench が
# 認証に失敗し、tps が空値になる。
export PGPASSWORD=tuner
# クライアントはホストにある場合も、コンテナ内にしかない場合もある。ないのを放置すると
# psql 呼び出しがすべて空値を返し、その空値が**別の診断にすり替わる** —
# 実際に "psql: command not found" の後に「lineitem にインデックスがありません」が出て、
# ユーザーが正常な DB に index を再実行した。そこでここで分岐させておき、
# 下の pg_precheck が「クライアントなし」「接続不可」「インデックスなし」を区別して伝える。
CONTAINER="${CONTAINER:-tuninglab-postgres}"
if command -v psql >/dev/null 2>&1; then
  PG_VIA=host
else
  PG_VIA=docker
fi
if [ "$PG_VIA" = host ]; then
  PSQL(){ psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q "$@"; }
  PGBENCH(){ pgbench -h "$PGHOST_" -p "$PGPORT_" -U tuner "$@"; }
else
  PSQL(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" psql -U tuner -d tpch -X -q "$@"; }
  PGBENCH(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" pgbench -U tuner "$@"; }
fi
# 診断を混ぜない — 原因ごとに別の文を出す。
pg_precheck() {
  if [ "$PG_VIA" = docker ] && ! command -v docker >/dev/null 2>&1; then
    echo "  [中断] psql も docker もありません。どちらかを用意:"
    echo "         sudo apt install postgresql-client"
    echo "         docker compose -f docker/docker-compose.yml up -d postgres"
    exit 1
  fi
  # この時点で sql() はまだ定義前かもしれない(スクリプトごとに順序が違う)。
  # 定義されている方を選んで直接叩いてみる。
  local ok=""
  if declare -f PSQL >/dev/null 2>&1; then ok=$(PSQL -tAc "SELECT 1" 2>/dev/null)
  elif declare -f q >/dev/null 2>&1;    then ok=$(q "SELECT 1" 2>/dev/null); fi
  if ! printf %s "$ok" | grep -q 1; then
    echo "  [中断] PostgreSQL に接続できません (経路: $PG_VIA)。"
    [ "$PG_VIA" = docker ] && echo "         docker start $CONTAINER   # コンテナ名が違うなら CONTAINER=... で渡す"
    echo "         ./scripts/restore-lab.sh --check"
    exit 1
  fi
}
# コンテナ経路では -f で渡すファイルが**コンテナ内に**なければならない。パスを置き換える。
pg_stage() {
  if [ "$PG_VIA" = host ]; then printf %s "$1"; return; fi
  docker cp "$1" "$CONTAINER:/tmp/$(basename "$1")" >/dev/null 2>&1
  printf %s "/tmp/$(basename "$1")"
}


pg_precheck

sql(){ PSQL -tAc "$1"; }
# ── 規模ガード ── (sql/q の定義の**後**でなければならない — 前に置いたら "sql: command not found")
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_scale-guard.inc"
scale_guard "$(sql "SELECT count(*) FROM lineitem")" 4 "$0"
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_abort-trap.inc"

# ── 前提条件のチェック ────────────────────────────────────────────────────
NIDX=$(sql "SELECT count(*) FROM pg_indexes WHERE tablename='lineitem'")
if [ "${NIDX:-0}" -lt 2 ]; then
  echo "  [中断] lineitem にインデックスがありません。先に実行してください:"
  echo "         ./gradlew :tpch:bootRun --args=\"index --db=postgres\""
  exit 1
fi

rebuild_denorm(){
  sql "SET client_min_messages=warning; DROP TABLE IF EXISTS lineitem_denorm CASCADE;" >/dev/null 2>&1
  sql "CREATE TABLE lineitem_denorm (
         l_orderkey BIGINT NOT NULL, l_linenumber INTEGER NOT NULL,
         l_extendedprice DECIMAL(15,2) NOT NULL, l_discount DECIMAL(15,2) NOT NULL,
         l_shipdate DATE NOT NULL, c_mktsegment CHAR(10) NOT NULL,
         o_orderdate DATE NOT NULL, o_shippriority INTEGER NOT NULL,
         CONSTRAINT pk_ld PRIMARY KEY (l_orderkey, l_linenumber));" >/dev/null 2>&1
  sql "INSERT INTO lineitem_denorm
       SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,l.l_shipdate,
              c.c_mktsegment,o.o_orderdate,o.o_shippriority
       FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                       JOIN customer c ON o.o_custkey=c.c_custkey; ANALYZE lineitem_denorm;" >/dev/null 2>&1
}

# 素朴な実装 (ハザードあり)
install_naive(){
PSQL >/dev/null 2>&1 <<'EOSQL'
CREATE OR REPLACE FUNCTION sync_li() RETURNS trigger AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    DELETE FROM lineitem_denorm WHERE l_orderkey=OLD.l_orderkey AND l_linenumber=OLD.l_linenumber;
    RETURN OLD;
  END IF;
  IF TG_OP='UPDATE' THEN
    DELETE FROM lineitem_denorm WHERE l_orderkey=OLD.l_orderkey AND l_linenumber=OLD.l_linenumber;
  END IF;
  INSERT INTO lineitem_denorm
  SELECT NEW.l_orderkey,NEW.l_linenumber,NEW.l_extendedprice,NEW.l_discount,NEW.l_shipdate,
         c.c_mktsegment,o.o_orderdate,o.o_shippriority
    FROM orders o JOIN customer c ON o.o_custkey=c.c_custkey
   WHERE o.o_orderkey=NEW.l_orderkey;      -- ロックせずに読む ← ここがハザード
  RETURN NEW;
END $$ LANGUAGE plpgsql;
EOSQL
}

# 修正版 (3経路すべて FOR SHARE)
install_fixed(){
PSQL >/dev/null 2>&1 <<'EOSQL'
-- H3 対応: 継承列を導出するとき、上位をロックして読む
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
   WHERE o.o_orderkey=NEW.l_orderkey
     FOR SHARE OF o, c;
  IF FOUND THEN
    INSERT INTO lineitem_denorm VALUES (NEW.l_orderkey,NEW.l_linenumber,NEW.l_extendedprice,
           NEW.l_discount,NEW.l_shipdate,seg,od,sp);
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

-- H1 対応: 顧客が変わるとき、その顧客行をロックして読む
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

-- H2' 対応: 走査する注文リストをロックする (走査中に注文が抜けていくのを防ぐ)
CREATE OR REPLACE FUNCTION sync_cust() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
     WHERE l_orderkey IN (SELECT o_orderkey FROM orders
                           WHERE o_custkey=NEW.c_custkey FOR SHARE);
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;
EOSQL
}

install_common(){
PSQL >/dev/null 2>&1 <<'EOSQL'
CREATE OR REPLACE FUNCTION sync_ord() RETURNS trigger AS $$
BEGIN
  IF NEW.o_orderdate IS DISTINCT FROM OLD.o_orderdate
     OR NEW.o_shippriority IS DISTINCT FROM OLD.o_shippriority THEN
    UPDATE lineitem_denorm SET o_orderdate=NEW.o_orderdate, o_shippriority=NEW.o_shippriority
     WHERE l_orderkey=NEW.o_orderkey;
  END IF;
  IF NEW.o_custkey IS DISTINCT FROM OLD.o_custkey THEN
    UPDATE lineitem_denorm d SET c_mktsegment=c.c_mktsegment FROM customer c
     WHERE c.c_custkey=NEW.o_custkey AND d.l_orderkey=NEW.o_orderkey;   -- ロックせずに読む
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION sync_cust() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
     WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=NEW.c_custkey);
  END IF;                                                               -- ロックせずに読む
  RETURN NEW;
END $$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS t_sync_li ON lineitem;
DROP TRIGGER IF EXISTS t_sync_ord ON orders;
DROP TRIGGER IF EXISTS t_sync_cust ON customer;
CREATE TRIGGER t_sync_li   AFTER INSERT OR UPDATE OR DELETE ON lineitem FOR EACH ROW EXECUTE FUNCTION sync_li();
CREATE TRIGGER t_sync_ord  AFTER UPDATE ON orders   FOR EACH ROW EXECUTE FUNCTION sync_ord();
CREATE TRIGGER t_sync_cust AFTER UPDATE ON customer FOR EACH ROW EXECUTE FUNCTION sync_cust();
EOSQL
}

# A セッションが「UPDATE とそのトリガ伝播を終えた」時点を確実に捉える。
#
# 固定 sleep は使えない — 負荷状況で B が A の UPDATE より先に実行されると、
# A の伝播が B の新しい行まで上書きしてハザードが消える(H3 が実際にそうして埋もれた)。
# pg_stat_activity.query で検知するのも駄目だ — psql -c は複数の文を1つの塊として
# 送るので、query 文字列に 'pg_sleep' が UPDATE 実行前から入っている。
# そこで A に UPDATE の**後で**アドバイザリロックを取らせ、B はそのロックが見えるまで待つ。
SIGNAL=777
sig_count(){ sql "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=$SIGNAL"; }
# 前のシナリオのロックが残っていると wait_for_A が即座に通過してしまう → まず空になるまで待つ
wait_clear(){ local i=0; until [ "$(sig_count)" -eq 0 ]; do sleep 0.1; i=$((i+1)); [ $i -gt 200 ] && break; done; }
wait_for_A(){
  local i=0
  until [ "$(sig_count)" -ge 1 ]; do
    sleep 0.1; i=$((i+1)); [ $i -gt 200 ] && { echo "  [警告] A セッションのシグナルを受け取れませんでした"; break; }
  done
}
# A セッションの実行: UPDATE の後にシグナルをかけ、しばらく待ってからコミット
run_A(){ sql "BEGIN; $1 SELECT pg_advisory_lock($SIGNAL); SELECT pg_sleep(3); COMMIT;" >/dev/null 2>&1; }

# H1/H2'/H3 を狙った実験 — orders/customer 経路まですべて点検
hazard_suite(){   # $1 = ラベル
  local OTHER
  OTHER=$(sql "SELECT o_custkey FROM orders WHERE o_custkey<>1 LIMIT 1")
  reset(){ sql "UPDATE orders SET o_custkey=1 WHERE o_orderkey=1;
                UPDATE customer SET c_mktsegment='MACHINERY' WHERE c_custkey IN (1,2);
                DELETE FROM lineitem WHERE l_orderkey=1 AND l_linenumber=80;" >/dev/null 2>&1
           rebuild_denorm; }

  # H1: 区分変更(未コミット) ∥ 注文をその顧客に移動
  reset; sql "UPDATE orders SET o_custkey=$OTHER WHERE o_orderkey=1;" >/dev/null 2>&1
  wait_clear
  ( run_A "UPDATE customer SET c_mktsegment='H1X' WHERE c_custkey=1;" ) &
  wait_for_A; sql "UPDATE orders SET o_custkey=1 WHERE o_orderkey=1;" >/dev/null 2>&1; wait
  PSQL -c "SELECT '$1 / H1' AS シナリオ, d.c_mktsegment AS denorm, c.c_mktsegment AS 実際,
    (d.c_mktsegment IS DISTINCT FROM c.c_mktsegment) AS ドリフト FROM lineitem_denorm d
    JOIN orders o ON d.l_orderkey=o.o_orderkey JOIN customer c ON o.o_custkey=c.c_custkey
    WHERE d.l_orderkey=1 LIMIT 1;"

  # H2': 注文の移動を先に開き、区分変更が後からコミット
  reset
  wait_clear
  ( run_A "UPDATE orders SET o_custkey=2 WHERE o_orderkey=1;" ) &
  wait_for_A
  ( sql "BEGIN; UPDATE customer SET c_mktsegment='H2X' WHERE c_custkey=1; COMMIT;" >/dev/null 2>&1 ) &
  wait
  PSQL -c "SELECT '$1 / H2逆順' AS シナリオ, d.c_mktsegment AS denorm, c.c_mktsegment AS 実際,
    (d.c_mktsegment IS DISTINCT FROM c.c_mktsegment) AS ドリフト FROM lineitem_denorm d
    JOIN orders o ON d.l_orderkey=o.o_orderkey JOIN customer c ON o.o_custkey=c.c_custkey
    WHERE d.l_orderkey=1 LIMIT 1;"

  # H3: 注文の日付変更(未コミット) ∥ その注文に lineitem INSERT
  reset
  wait_clear
  ( run_A "UPDATE orders SET o_orderdate=DATE '2001-09-09' WHERE o_orderkey=1;" ) &
  wait_for_A
  sql "INSERT INTO lineitem (l_orderkey,l_partkey,l_suppkey,l_linenumber,l_quantity,l_extendedprice,
       l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,l_receiptdate,
       l_shipinstruct,l_shipmode,l_comment)
       VALUES (1,1,1,80,1,100.00,0.05,0.05,'N','O',DATE '1995-01-01',DATE '1995-01-01',
               DATE '1995-01-01','DELIVER','AIR','h3');" >/dev/null 2>&1
  wait
  PSQL -c "SELECT '$1 / H3' AS シナリオ, d.o_orderdate::text AS denorm, o.o_orderdate::text AS 実際,
    (d.o_orderdate IS DISTINCT FROM o.o_orderdate) AS ドリフト FROM lineitem_denorm d
    JOIN orders o ON d.l_orderkey=o.o_orderkey WHERE d.l_orderkey=1 AND d.l_linenumber=80;"
  # H3 が再現したかは**環境によって異なる**(下のコメント参照)。表を出力するのとは別に
  # 値を取っておき、解説を測定に合わせて書けるようにする。
  H3_DRIFT=$(sql "SELECT (d.o_orderdate IS DISTINCT FROM o.o_orderdate)::text FROM lineitem_denorm d
    JOIN orders o ON d.l_orderkey=o.o_orderkey WHERE d.l_orderkey=1 AND d.l_linenumber=80;" | tr -d ' ')
  reset
}

trg(){ if [ "$1" = on ]; then A=ENABLE; else A=DISABLE; fi
  sql "ALTER TABLE lineitem $A TRIGGER t_sync_li; ALTER TABLE orders $A TRIGGER t_sync_ord;
       ALTER TABLE customer $A TRIGGER t_sync_cust;" >/dev/null 2>&1; }

# ドリフト検査は2段階である — 安いチェックサムで先に見て、違うときだけ正確に数える。
# 双方向の EXCEPT は両側をソート・ハッシュするので、work_mem を超えると線形から外れる。
# SF=10 でこのクエリ1つに閉じ込められた事例があった(ロック待ち 0、純粋な仕事量)。
DRIFT_TRUTH="SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,l.l_shipdate,
                    c.c_mktsegment,o.o_orderdate,o.o_shippriority
             FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                             JOIN customer c ON o.o_custkey=c.c_custkey"
drift(){
  local same
  same=$(sql "WITH truth AS ($DRIFT_TRUTH)
    SELECT CASE WHEN (SELECT count(*) FROM truth) = (SELECT count(*) FROM lineitem_denorm)
                 AND (SELECT sum(hashtext(t::text)::bigint) FROM truth t)
                   = (SELECT sum(hashtext(d::text)::bigint) FROM lineitem_denorm d)
                THEN 1 ELSE 0 END")
  [ "$same" = "1" ] && { echo 0; return; }
  sql "WITH truth AS ($DRIFT_TRUTH)
       SELECT (SELECT count(*) FROM (SELECT * FROM truth EXCEPT SELECT * FROM lineitem_denorm) x)
            + (SELECT count(*) FROM (SELECT * FROM lineitem_denorm EXCEPT SELECT * FROM truth) y)"
}

# pgbench ワークロード
cat > /tmp/t9_concurrent.sql <<'EOF'
\set cust random(1, 150)
\set ord  random(1, 600)
\set lnum random(90, 99)
\set seg  random(0, 4)
BEGIN;
UPDATE customer SET c_mktsegment = 'SEG' || :seg WHERE c_custkey = :cust;
UPDATE orders   SET o_shippriority = :seg WHERE o_orderkey = :ord;
INSERT INTO lineitem (l_orderkey,l_partkey,l_suppkey,l_linenumber,l_quantity,l_extendedprice,
                      l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,
                      l_receiptdate,l_shipinstruct,l_shipmode,l_comment)
SELECT :ord,1,1,:lnum,1,100.00,0.05,0.05,'N','O',
       DATE '1995-01-01',DATE '1995-01-01',DATE '1995-01-01','DELIVER','AIR','c'
 WHERE EXISTS (SELECT 1 FROM orders WHERE o_orderkey = :ord)
ON CONFLICT DO NOTHING;
END;
EOF

bench(){ local out
  out=$(PGBENCH -f "$(pg_stage /tmp/t9_concurrent.sql)" \
          -c "$CLIENTS" -j 4 -T "$SECS" -n tpch 2>&1)
  TPS_LAST=$(printf %s "$out" | awk '/^tps/{print $3}')
  printf %s "$out" | grep -E "^tps|latency average"; }

echo "§T-9 並行性 — ${CLIENTS} clients / ${SECS}秒"
echo
rebuild_denorm; install_naive; install_common

# ── 1) スループット比較 ────────────────────────────────────────────────────
DL0=$(sql "SELECT deadlocks FROM pg_stat_database WHERE datname='tpch'")
# **初回の実行は捨てる。** 以前は [A] が最初に走り、キャッシュが冷えたまま基準線になって、
# その結果「トリガを有効にしたら速くなった」(A 927 → B 1018 tps)が実際に出力された。
# 物理的にありえない値で、順序が作ったものだ(§T-0 原則 6)。
echo "  (ウォームアップ 1回 — 捨てる値)"; trg off; bench >/dev/null 2>&1
echo "── [A] トリガ OFF (基準線) ──"; trg off; bench; TPS_A="$TPS_LAST"
rebuild_denorm
echo; echo "── [B] トリガ ON (素朴な実装) ──"; trg on; bench; TPS_B="$TPS_LAST"
echo "  ワークロード後のドリフト: $(drift)"
DL1=$(sql "SELECT deadlocks FROM pg_stat_database WHERE datname='tpch'")
echo "  デッドロック: $((DL1-DL0))"
echo
echo "  ⚠️ ドリフト0が出ても安全だという意味ではない。"
echo "     ワークロードが cust/ord を独立に選ぶので、T2 が選んだ注文がたまたま T1 が今"
echo "     直している顧客のものである場合がほとんど起きなかっただけだ。狙い撃ちして作り直してみる。"
echo

# ── 2) 狙い撃ち実験: ハザードの再現 ─────────────────────────────────────────
hazard_test(){  # $1 = ラベル, $2 = セットする区分値
  local ORD LN=$3
  ORD=$(sql "SELECT o_orderkey FROM orders WHERE o_custkey=1 LIMIT 1")
  sql "DELETE FROM lineitem WHERE l_orderkey=$ORD AND l_linenumber=$LN;" >/dev/null 2>&1
  wait_clear
  ( run_A "UPDATE customer SET c_mktsegment='$2' WHERE c_custkey=1;" ) &
  wait_for_A
  sql "INSERT INTO lineitem (l_orderkey,l_partkey,l_suppkey,l_linenumber,l_quantity,l_extendedprice,
       l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,l_receiptdate,
       l_shipinstruct,l_shipmode,l_comment)
       VALUES ($ORD,1,1,$LN,1,100.00,0.05,0.05,'N','O',DATE '1995-01-01',DATE '1995-01-01',
               DATE '1995-01-01','DELIVER','AIR','hz');" >/dev/null 2>&1
  wait
  PSQL -c "SELECT '$1' AS 実装, d.c_mktsegment AS denorm記録, c.c_mktsegment AS 実際の区分,
             (d.c_mktsegment IS DISTINCT FROM c.c_mktsegment) AS ドリフト
      FROM lineitem_denorm d JOIN orders o ON d.l_orderkey=o.o_orderkey
                             JOIN customer c ON o.o_custkey=c.c_custkey
     WHERE d.l_orderkey=$ORD AND d.l_linenumber=$LN;"
  sql "DELETE FROM lineitem WHERE l_orderkey=$ORD AND l_linenumber=$LN;" >/dev/null 2>&1
}

echo "── 狙い撃ち実験 (1): lineitem INSERT 経路 ──"
echo "  A: BEGIN; UPDATE customer(顧客1) ...  (未コミット — トリガが既存の行を更新)"
echo "  B:        INSERT lineitem(顧客1の注文に新しい行)  (トリガが上位を読む)"
echo "  A: COMMIT;"
echo
trg on
hazard_test "素朴な実装" HAZARD 77
echo
install_fixed
hazard_test "FOR SHARE 修正版" FIXED 78

# ── 2b) orders / customer 経路まで全数点検 ──────────────────────────
echo
echo "── 狙い撃ち実験 (2): orders / customer 経路 ──"
echo "  H1  区分変更(未コミット) ∥ 注文をその顧客に移動   → 競合がまったくない"
echo "  H2' 注文の移動を先に開き、区分変更が後からコミット   → 後で書いた方が誤った値を書く"
echo "  H3  注文の日付変更(未コミット) ∥ その注文に INSERT     → 上位をロックせずに読む"
echo "  (同じ行を触って行ロックが直列化してくれる H4・H5 は除外)"
echo
echo "  ※ H3 は**環境によって再現することも、しないこともある。** 競合ウィンドウがどれだけ開くかに"
echo "    かかっており、それはクライアントの往復時間が決める。結果を見て下で改めて述べる。"
echo
install_naive; install_common; trg on
hazard_suite "素朴な実装"
H3_NAIVE="$H3_DRIFT"
# 以前はこの上に「H3 はこのハーネスでは再現しない(drift=f と出る)」が**断定として**
# 埋め込まれていた。ところがユーザーが docker exec 経路で回すと drift=t が出た — 呼び出しごとに
# プロセスをもう1つ起動する分、A の準備と B の実行の間が開いて競合ウィンドウが広がったのだ。
# **遅いクライアントが結果を変えたのであり、埋め込んだ文はそれを否定していた。** 測ってから書く。
if [ "$H3_NAIVE" = "t" ]; then
  echo "  ※ H3 がこの実行では**再現した**(drift=t)。A の準備と B の実行の間が"
  echo "    十分に開いたということだ — docker exec のように往復が遅い経路でよく出る。"
else
  echo "  ※ H3 がこの実行では**埋もれた**(drift=f)。A の準備シグナルと B の実行の間隔が"
  echo "    狭く競合ウィンドウができなかったのであって、危険がないという意味ではない。"
  echo "    (B が A の UPDATE より先に入ると、A の伝播が B の新しい行まで上書きしてドリフトが消える)"
  echo "    2つのセッションを psql ウィンドウ2つで直接立ち上げると、手では 3/3 再現する:"
  echo "      ウィンドウ1: BEGIN; UPDATE orders SET o_orderdate=DATE '2001-09-09' WHERE o_orderkey=1;"
  echo "      ウィンドウ2: INSERT INTO lineitem (... l_orderkey=1, l_linenumber=80 ...);"
  echo "      ウィンドウ1: COMMIT;   → denorm は古い日付、orders は新しい日付"
fi
echo
install_fixed
hazard_suite "3経路修正版"

# ── 3) 修正版のスループット ──────────────────────────────────────────────────
echo
rebuild_denorm
DL2=$(sql "SELECT deadlocks FROM pg_stat_database WHERE datname='tpch'")
echo "── [C] トリガ ON + FOR SHARE ──"; bench; TPS_C="$TPS_LAST"
echo "  ワークロード後のドリフト: $(drift)"
DL3=$(sql "SELECT deadlocks FROM pg_stat_database WHERE datname='tpch'")
echo "  デッドロック: $((DL3-DL2))"
echo
# 3つの条件は**固定順序**で測る(各20秒なので交互に回すと時間が倍になる)。
# そのため順序の偏りが残りうるので、残ったかを**判定可能な形で**出力する —
# トリガを有効にした方が無効の方より速く出たら、それは戦略ではなく測定が作った値だ。
printf "スループット: A(OFF) %s / B(ON) %s / C(FOR SHARE) %s tps\n" \
  "${TPS_A:-?}" "${TPS_B:-?}" "${TPS_C:-?}"
if [ -n "${TPS_A:-}" ] && [ -n "${TPS_B:-}" ] \
   && awk -v a="$TPS_A" -v b="$TPS_B" 'BEGIN{exit !(b>=a)}'; then
  echo "  ⚠️ B(トリガ ON)が A(OFF)より速く出た — **物理的にありえない。**"
  echo "     固定順序の測定が残した偏りだ。この実行の A・B の差は主張しないこと。"
  echo "     (ウォームアップを入れても出るなら SECS を増やしてみる: ./t9-concurrency.sh $CLIENTS 60)"
fi
echo
echo "解釈:"
echo "  素朴なトリガは単一セッションでは完璧だったが、並行実行では黙ってずれる。"
echo "  さらに悪いのは、ランダムな負荷ではその事実が露見すらしなかった点だ。"
echo "  → 整合性の欠陥は負荷テストではなく、トランザクションの重なりを手で詰めて見つけなければならない。"
echo "  → 非正規化のコストに「設計の難しさ」がもう1つ加わる。"
echo
# トリガだけでも必ず消す — 残ると以降のすべての書き込みで発火する。ただし pgbench
# ワークロードがランダムに変えた customer/orders/lineitem は**元に戻せない**(バックアップがない)。
# そこでここでは「消したもの」と「戻せなかったもの」を分けて伝える。
if [ "${KEEP:-0}" != "1" ]; then
  sql "DROP TRIGGER IF EXISTS t_sync_li ON lineitem;
       DROP TRIGGER IF EXISTS t_sync_ord ON orders;
       DROP TRIGGER IF EXISTS t_sync_cust ON customer;
       DROP TABLE IF EXISTS lineitem_denorm;" >/dev/null 2>&1
  LT=$(sql "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't\\_sync%'")
  echo "後片付け: トリガ3種と lineitem_denorm を消した (残った t_sync% ${LT} — 0 でなければならない)。"
  echo
fi
echo "注意: このスクリプトは元のテーブルをコミットで変更する。**その変更は元に戻せない** — 再ロードする:"
echo "  ./gradlew :tpch:bootRun --args=\"schema --db=postgres\""
echo "  ./gradlew :tpch:bootRun --args=\"load --db=postgres\""
echo "  ./gradlew :tpch:bootRun --args=\"index --db=postgres\"   ← 忘れないこと"

# ここまで来たら本体の後片付けは終わっている — EXIT トラップが同じことを再度しないようにする。
LAB_DONE=1
