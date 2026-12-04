#!/usr/bin/env bash
# §T-9 拡張: 変更キュー + 非同期伝播は同期トリガーより安いか。
#
# これまでの流れ
#   t9-trigger-sync.sh  : 同期トリガーは単一セッションでドリフト 0 → 「安全に見える」
#   t9-concurrency.sh   : 並行実行でドリフトを再現 → FOR SHARE で修正
#   t9-lock-range.sh    : FOR SHARE は大口アカウント + 高い命中率で処理量 2.21 倍の損失
#   本スクリプト        : では、ロックを使わない 3 つ目の道はいくらかかるか
#
# 比較対象 (同じワークロード、同じデータ)
#   A. トリガーなし            — 基準線。派生テーブルを更新しない(= 整合性を放棄)
#   B. 同期トリガー naive      — 即時伝播、ロックなし      → ドリフトあり
#   C. 同期トリガー FOR SHARE  — 即時伝播、行ロック        → 強い整合性、競合が高くつく
#   D. 変更キュー (ワーカー OFF) — キューにキーだけ INSERT  → 書き込み経路だけのコスト
#   E. 変更キュー (ワーカー ON)  — D + バックグラウンド伝播 → システム全体のコスト
#
# キュー設計で重要なこと 2 つ
#   1) キューには**値ではなくキーだけ**を入れる。ワーカーが適用時点で真の値を読み直す。
#      → 冪等で順序に依存しなくなる。同じキーを 10 回処理しても結果は同じで、
#        1 バッチ内で同じキーが繰り返されれば 1 回だけ処理する(合併/coalescing)。
#   2) 元データの変更とキュー INSERT が**同じトランザクション**でコミットされる。
#      → ワーカーがキュー項目を見られるということは、その変更もすでに見えるということだ。
#        だからワーカーは決して古い値を読まない。競合が遅延に変わる。
#
# 使い方:
#   ./t9-change-queue.sh            # 8 clients / 15 秒
#   ./t9-change-queue.sh 16 30
#
# 前提条件: schema → load → index 完了
# 注意: orders.o_custkey / customer.c_mktsegment / lineitem を変更する。終了後は再ロード推奨。
set -uo pipefail

CLIENTS="${1:-8}"
SECS="${2:-15}"
PGHOST_="${PGHOST:-localhost}"
PGPORT_="${PGPORT:-5432}"
# work_mem — 大きなハッシュ・ソートがディスクにあふれないよう、**このスクリプトが開くセッションにだけ**設定する。
# PGOPTIONS は libpq の環境変数なので psql と pgbench の両方に渡る。
# サーバーのデフォルト値には触れない — 他の実習の測定条件を変えないためである。
#
# work_mem は**事前に確保する量ではなく上限**である。あふれることがなければ上げても
# 何も起きず(200万行の tpcds・SF=0.5 の tpch では 64MB と 4GB が同一)、
# **超えた瞬間から支配的になる** — ハッシュがディスクに流れ、コストが階段状に跳ね上がる。
# その境界は思ったより低い: t7 の UNION はファクト 200万行あたり約 28.7MB を使うので
# デフォルト 64MB を超えるのは約 457万行である(億単位ではない)。
# あふれたかどうかは EXPLAIN の 'Batches: N(N>1)' / 'Disk Usage' で判別する。
#
# ただし演算ノードごと・並列ワーカーごとに効くので、RAM の小さいマシンでは低めに設定すること:
#   WORK_MEM=512MB ./<script>.sh
WORK_MEM="${WORK_MEM:-4096MB}"
export PGOPTIONS="-c work_mem=$WORK_MEM"


# PGPASSWORD は export する。pgbench もこの環境変数を使い、timeout で包む psql も
# シェル関数ではなく実コマンドでなければならないからだ(下の tsql のコメント参照)。
export PGPASSWORD=tuner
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
  PSQL(){ psql -h "$PGHOST_" -p "$PGPORT_" -U tuner -d tpch -X -q "$@"; }
  PGBENCH(){ pgbench -h "$PGHOST_" -p "$PGPORT_" -U tuner "$@"; }
else
  PSQL(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" psql -U tuner -d tpch -X -q "$@"; }
  PGBENCH(){ docker exec -i -e PGPASSWORD=tuner -e PGOPTIONS="${PGOPTIONS:-}" "$CONTAINER" pgbench -U tuner "$@"; }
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


pg_precheck

sql(){ PSQL -tAc "$1"; }
# ── 規模ガード ── (sql/q の定義より**後**であること — 前に置いたら "sql: command not found" になった)
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_scale-guard.inc"
scale_guard "$(sql "SELECT count(*) FROM lineitem")" 17 "$0"
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/_abort-trap.inc"
# timeout は外部バイナリなので**シェル関数を実行できない。**
#   timeout 20 sql "..."  →  "failed to run command 'sql'" で即失敗する(訂正リスト 10 番)。
# **ラッパーを経由しなければならない。** ここだけ psql を直接呼んでいたため、ホストにクライアントがない
# 環境で `psql: command not found` で即終了した。2>&1 >/dev/null で握りつぶされ、
# ② の競合測定が「3ms / 2ms — ブロックされなかった」と表示された。**実行されなかったものを結果と読むところだった。**
# 外側の `timeout` の代わりに**サーバーの statement_timeout** を使う。関数は bash -c のサブシェルから
# 見えないので timeout とラッパーは併用できず、どのみちここで測りたいのは
# 「ロックをどれだけ待つか」なのでサーバー側で打ち切るのが正しい(転送経路に依存しなくなる)。
tsql(){ PSQL -tAc "SET statement_timeout='$1s'; $2" 2>/dev/null; }

NIDX=$(sql "SELECT count(*) FROM pg_indexes WHERE tablename='lineitem'")
[ "${NIDX:-0}" -lt 2 ] && { echo "  [中断] 先に index を実行すること。"; exit 1; }

echo "§T-9 変更キュー + 非同期伝播 — ${CLIENTS} clients / ${SECS} 秒 / $(nproc) CPU"
echo

# ── スキーマ ────────────────────────────────────────────────────────────
PSQL >/dev/null 2>&1 <<'EOSQL'
SET client_min_messages=warning;
DROP TABLE IF EXISTS lineitem_denorm CASCADE;
CREATE TABLE lineitem_denorm (
  l_orderkey BIGINT NOT NULL, l_linenumber INTEGER NOT NULL,
  l_extendedprice DECIMAL(15,2) NOT NULL, l_discount DECIMAL(15,2) NOT NULL,
  l_shipdate DATE NOT NULL, c_mktsegment CHAR(10) NOT NULL,
  o_orderdate DATE NOT NULL, o_shippriority INTEGER NOT NULL,
  CONSTRAINT pk_ld PRIMARY KEY (l_orderkey, l_linenumber));
CREATE INDEX ix_ld_ord ON lineitem_denorm(l_orderkey);

DROP TABLE IF EXISTS denorm_queue;
CREATE TABLE denorm_queue (
  id BIGSERIAL PRIMARY KEY, kind TEXT NOT NULL, k1 BIGINT NOT NULL, k2 INTEGER,
  enq_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp());
DROP TABLE IF EXISTS denorm_stat;
CREATE TABLE denorm_stat(t TIMESTAMPTZ DEFAULT clock_timestamp(), applied INT,
                         distinct_keys INT, lag_ms NUMERIC);
-- ① のセグメント値を毎回確実に異なる値にするためのシーケンス。
-- random() を使うと新しい値が古い値と同じになってトリガーが no-op になるケースが混じり、
-- 最小値を取った瞬間**その no-op だけを選び出すことになる**(実際に経験した、訂正リスト 11 番)。
DROP SEQUENCE IF EXISTS seg_seq; CREATE SEQUENCE seg_seq;

-- 元の顧客分布を保管する。setsize() が o_custkey を潰すので復元手段が必要である。
DROP TABLE IF EXISTS orders_cust_bak;
CREATE TABLE orders_cust_bak AS SELECT o_orderkey, o_custkey FROM orders;
ALTER TABLE orders_cust_bak ADD PRIMARY KEY (o_orderkey);

-- ── 同期トリガー: 完全な naive(ロックなし) ──
CREATE OR REPLACE FUNCTION sync_cust_naive() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
     WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=NEW.c_custkey);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION sync_ord_naive() RETURNS trigger AS $$
DECLARE seg CHAR(10);
BEGIN
  SELECT c_mktsegment INTO seg FROM customer WHERE c_custkey=NEW.o_custkey;
  UPDATE lineitem_denorm SET c_mktsegment=seg, o_orderdate=NEW.o_orderdate,
         o_shippriority=NEW.o_shippriority WHERE l_orderkey=NEW.o_orderkey;
  RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION sync_li_naive() RETURNS trigger AS $$
BEGIN
  INSERT INTO lineitem_denorm
  SELECT NEW.l_orderkey,NEW.l_linenumber,NEW.l_extendedprice,NEW.l_discount,NEW.l_shipdate,
         c.c_mktsegment,o.o_orderdate,o.o_shippriority
    FROM orders o JOIN customer c ON o.o_custkey=c.c_custkey
   WHERE o.o_orderkey=NEW.l_orderkey
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

-- ── 同期トリガー: 3 経路 FOR SHARE 修正版 (t9-concurrency.sh の結論) ──
CREATE OR REPLACE FUNCTION sync_cust_fs() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
     WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=NEW.c_custkey FOR SHARE);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION sync_ord_fs() RETURNS trigger AS $$
DECLARE seg CHAR(10);
BEGIN
  SELECT c_mktsegment INTO seg FROM customer WHERE c_custkey=NEW.o_custkey FOR SHARE;
  UPDATE lineitem_denorm SET c_mktsegment=seg, o_orderdate=NEW.o_orderdate,
         o_shippriority=NEW.o_shippriority WHERE l_orderkey=NEW.o_orderkey;
  RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION sync_li_fs() RETURNS trigger AS $$
BEGIN
  INSERT INTO lineitem_denorm
  SELECT NEW.l_orderkey,NEW.l_linenumber,NEW.l_extendedprice,NEW.l_discount,NEW.l_shipdate,
         c.c_mktsegment,o.o_orderdate,o.o_shippriority
    FROM orders o JOIN customer c ON o.o_custkey=c.c_custkey
   WHERE o.o_orderkey=NEW.l_orderkey FOR SHARE OF o, c
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END $$ LANGUAGE plpgsql;

-- ── キュー投入トリガー: 値ではなくキーだけを入れる ──
CREATE OR REPLACE FUNCTION enq_cust() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    INSERT INTO denorm_queue(kind,k1) VALUES ('cust', NEW.c_custkey);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION enq_ord() RETURNS trigger AS $$
BEGIN
  IF NEW.o_custkey IS DISTINCT FROM OLD.o_custkey
     OR NEW.o_shippriority IS DISTINCT FROM OLD.o_shippriority
     OR NEW.o_orderdate IS DISTINCT FROM OLD.o_orderdate THEN
    INSERT INTO denorm_queue(kind,k1) VALUES ('ord', NEW.o_orderkey);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION enq_line() RETURNS trigger AS $$
BEGIN
  INSERT INTO denorm_queue(kind,k1,k2) VALUES ('line', NEW.l_orderkey, NEW.l_linenumber);
  RETURN NEW;
END $$ LANGUAGE plpgsql;

-- ── ワーカー: バッチを claim し、真の値を読み直して上書きする ──
-- **他の実習が残した同名の関数を先に削除する。**
-- t9-notify-vs-poll.sh は denorm_drain を (OUT applied, OUT depth) で定義する —
-- 戻り値型が record なので、ここの INT 版は CREATE OR REPLACE で**上書きされない**:
--   ERROR: cannot change return type of existing function
-- ところがこの heredoc は 2>/dev/null なのでそのエラーが握りつぶされる。すると他人の関数がそのまま
-- 生き残り、denorm_worker が n := denorm_drain(batch) で実行時に落ちる:
--   ERROR: invalid input syntax for type integer: "(0,0)"
-- ワーカーは何も消化できず**表はすべて 0ms と表示される** — 失敗が測定値に化ける。
-- 実際に notify-vs-poll を先に回した環境でその状態になった。
DROP FUNCTION IF EXISTS denorm_drain(INT);
CREATE OR REPLACE FUNCTION denorm_drain(batch INT DEFAULT 500) RETURNS INT AS $$
DECLARE ck BIGINT[]; ok BIGINT[]; lk BIGINT[]; ln INT[]; n INT; dk INT; lag NUMERIC;
BEGIN
  WITH claimed AS (
    DELETE FROM denorm_queue WHERE id IN (
      SELECT id FROM denorm_queue ORDER BY id LIMIT batch FOR UPDATE SKIP LOCKED)
    RETURNING kind,k1,k2,enq_at)
  SELECT count(*), count(DISTINCT (kind,k1,k2)),
         max(EXTRACT(epoch FROM clock_timestamp()-enq_at))*1000,
         array_agg(DISTINCT k1) FILTER (WHERE kind='cust'),
         array_agg(DISTINCT k1) FILTER (WHERE kind='ord'),
         array_agg(k1) FILTER (WHERE kind='line'), array_agg(k2) FILTER (WHERE kind='line')
    INTO n, dk, lag, ck, ok, lk, ln FROM claimed;
  IF n = 0 THEN RETURN 0; END IF;

  IF ck IS NOT NULL THEN
    UPDATE lineitem_denorm d SET c_mktsegment = cu.c_mktsegment
      FROM orders o JOIN customer cu ON o.o_custkey = cu.c_custkey
     WHERE d.l_orderkey = o.o_orderkey AND cu.c_custkey = ANY(ck)
       AND d.c_mktsegment IS DISTINCT FROM cu.c_mktsegment;
  END IF;
  IF ok IS NOT NULL THEN
    UPDATE lineitem_denorm d
       SET c_mktsegment=cu.c_mktsegment, o_orderdate=o.o_orderdate, o_shippriority=o.o_shippriority
      FROM orders o JOIN customer cu ON o.o_custkey = cu.c_custkey
     WHERE d.l_orderkey = o.o_orderkey AND o.o_orderkey = ANY(ok)
       AND (d.c_mktsegment,d.o_orderdate,d.o_shippriority)
           IS DISTINCT FROM (cu.c_mktsegment,o.o_orderdate,o.o_shippriority);
  END IF;
  IF lk IS NOT NULL THEN
    INSERT INTO lineitem_denorm
    SELECT DISTINCT ON (l.l_orderkey,l.l_linenumber)
           l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,l.l_shipdate,
           cu.c_mktsegment,o.o_orderdate,o.o_shippriority
      FROM unnest(lk,ln) AS q(qk,qn)
      JOIN lineitem l ON l.l_orderkey=q.qk AND l.l_linenumber=q.qn
      JOIN orders o ON o.o_orderkey=l.l_orderkey
      JOIN customer cu ON cu.c_custkey=o.o_custkey
    ON CONFLICT (l_orderkey,l_linenumber) DO UPDATE
      SET c_mktsegment=EXCLUDED.c_mktsegment, o_orderdate=EXCLUDED.o_orderdate,
          o_shippriority=EXCLUDED.o_shippriority;
  END IF;
  INSERT INTO denorm_stat(applied,distinct_keys,lag_ms) VALUES (n,dk,lag);
  RETURN n;
END $$ LANGUAGE plpgsql;

-- プロシージャでないとループ内で COMMIT できない。関数にすると全体が 1 トランザクションになり
-- 「非同期で漸進的に反映」という性質そのものが失われる。
CREATE OR REPLACE PROCEDURE denorm_worker(secs NUMERIC, batch INT DEFAULT 500) AS $$
DECLARE dl TIMESTAMPTZ := clock_timestamp() + (secs||' seconds')::interval; n INT;
BEGIN
  LOOP
    EXIT WHEN clock_timestamp() > dl;
    n := denorm_drain(batch);
    COMMIT;
    IF n = 0 THEN PERFORM pg_sleep(0.02); END IF;
  END LOOP;
END $$ LANGUAGE plpgsql;
EOSQL

# ── 準備が実際に効いたかを確認する ─────────────────────────────────
# **上の heredoc は 2>/dev/null なので失敗を握りつぶす。** 握りつぶされた失敗は 0ms の測定値に
# 化ける — ワーカーが回っていないのに表は普通に表示され、解釈文がその 0 を説明してしまう。
# 実際に t9-notify-vs-poll が残した record を返す denorm_drain のせいでその状態になった。
# だから作った後に**呼んでみる。** ここで落ちる方が 0ms の表を信じるよりましだ。
DRAIN_RET=$(sql "SELECT pg_get_function_result(oid) FROM pg_proc WHERE proname='denorm_drain'")
if [ "$DRAIN_RET" != "integer" ]; then
  echo "  [中断] denorm_drain の戻り値型が 'integer' ではなく '${DRAIN_RET:-なし}' である。"
  echo "         他の実習(t9-notify-vs-poll)が残した関数がそのまま生きているということだ。"
  echo "         CREATE OR REPLACE は戻り値型を変えられないので、黙って上書きされなかった。"
  echo "         このままだとワーカーが実行時に落ち、**表がすべて 0 と表示される。**"
  echo "         直すには:  psql -U tuner -d tpch -c 'DROP FUNCTION IF EXISTS denorm_drain(INT)'"
  exit 1
fi
CALL_ERR=$(PSQL -tAc "CALL denorm_worker(0.1, 10);" 2>&1 | grep -i "^ERROR" | head -1)
if [ -n "$CALL_ERR" ]; then
  echo "  [中断] ワーカーを呼んでみたら失敗する: $CALL_ERR"
  echo "         準備段階が正しく回らなかった。この状態の測定値はすべて 0 になる。"
  exit 1
fi


# ── ヘルパー ──────────────────────────────────────────────────────────────
mode(){   # off | naive | fs | queue
  sql "DROP TRIGGER IF EXISTS t_sync_cust ON customer; DROP TRIGGER IF EXISTS t_sync_ord ON orders;
       DROP TRIGGER IF EXISTS t_sync_li ON lineitem;   DROP TRIGGER IF EXISTS t_enq_cust ON customer;
       DROP TRIGGER IF EXISTS t_enq_ord ON orders;     DROP TRIGGER IF EXISTS t_enq_line ON lineitem;" >/dev/null 2>&1
  case "$1" in
    naive|fs)
      local s=naive; [ "$1" = fs ] && s=fs
      sql "CREATE TRIGGER t_sync_cust AFTER UPDATE ON customer FOR EACH ROW EXECUTE FUNCTION sync_cust_$s();
           CREATE TRIGGER t_sync_ord  AFTER UPDATE ON orders   FOR EACH ROW EXECUTE FUNCTION sync_ord_$s();
           CREATE TRIGGER t_sync_li   AFTER INSERT ON lineitem FOR EACH ROW EXECUTE FUNCTION sync_li_$s();" >/dev/null 2>&1;;
    queue)
      sql "CREATE TRIGGER t_enq_cust AFTER UPDATE ON customer FOR EACH ROW EXECUTE FUNCTION enq_cust();
           CREATE TRIGGER t_enq_ord  AFTER UPDATE ON orders   FOR EACH ROW EXECUTE FUNCTION enq_ord();
           CREATE TRIGGER t_enq_line AFTER INSERT ON lineitem FOR EACH ROW EXECUTE FUNCTION enq_line();" >/dev/null 2>&1;;
  esac
}
# ベンチが入れた合成行(l_linenumber>=90)を片付ける。TPC-H の元データは最大 7 である。
clean_synth(){ sql "DELETE FROM lineitem WHERE l_linenumber >= 90;" >/dev/null 2>&1; }
refill(){ sql "TRUNCATE lineitem_denorm; TRUNCATE denorm_queue; TRUNCATE denorm_stat;
  INSERT INTO lineitem_denorm SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,
         l.l_shipdate,c.c_mktsegment,o.o_orderdate,o.o_shippriority
  FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                  JOIN customer c ON o.o_custkey=c.c_custkey; ANALYZE lineitem_denorm;" >/dev/null 2>&1; }
natural(){ sql "UPDATE orders o SET o_custkey=b.o_custkey FROM orders_cust_bak b
                 WHERE o.o_orderkey=b.o_orderkey AND o.o_custkey IS DISTINCT FROM b.o_custkey;" >/dev/null 2>&1; }
setsize(){ natural; sql "UPDATE orders SET o_custkey=1 WHERE o_orderkey <= $1;" >/dev/null 2>&1; }
# ── ドリフト検査: 2 段階 ───────────────────────────────────────────────
# 以前はいきなり**双方向 EXCEPT** を投げていた。両側 6,000 万行をソート・ハッシュする仕事なので
# work_mem を超えた瞬間に線形から外れる — SF=10 でユーザーがこのクエリ 1 つに閉じ込められた
# (pg_stat_activity 上 wait_event なし = ロック待ち 0、純粋な仕事量だった)。
#
# 1 段階目: 行数 + チェックサム。**ソートがないので**それぞれ 1 回走査すれば終わる。
#        SF=0.5 の実測で EXCEPT 11.0 秒 vs チェックサム 6.1 秒、規模が大きくなるほど差が開く
#        (片方はソート、もう片方はスキャンなので)。同じなら 0 と確定して終える。
# 2 段階目: 異なるときだけ正確な件数を数える — ずれを確認したならコストを払う価値がある。
DRIFT_TRUTH="SELECT l.l_orderkey,l.l_linenumber,c.c_mktsegment,o.o_orderdate,o.o_shippriority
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
  sql "WITH truth AS ($DRIFT_TRUTH),
            d AS (SELECT l_orderkey,l_linenumber,c_mktsegment,o_orderdate,o_shippriority FROM lineitem_denorm)
       SELECT (SELECT count(*) FROM (SELECT * FROM truth EXCEPT SELECT * FROM d) x)
            + (SELECT count(*) FROM (SELECT * FROM d EXCEPT SELECT * FROM truth) y)"
}
mn(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|head -1; }

# ── ① 単一セッションの書き込み遅延 ─────────────────────────────────────────────
echo "── ① 書き込み経路の遅延: 顧客セグメント 1 件の変更にかかる時間 (5 回の最小値) ──"
one(){ PSQL -c "\timing on" -c "BEGIN; UPDATE customer SET c_mktsegment='S'||nextval('seg_seq')
                                WHERE c_custkey=1; ROLLBACK;" 2>/dev/null \
        | grep -m1 "^Time:" | grep -oE "[0-9]+\.[0-9]+"; }
printf "  %-9s %-10s %10s %11s %9s %10s\n" "注文数" "denorm行" "naive" "FOR SHARE" "キュー(ms)" "キュー/naive"
for N in 10 100 1000 5000; do
  setsize $N; refill
  LD=$(sql "SELECT count(*) FROM lineitem_denorm d JOIN orders o ON d.l_orderkey=o.o_orderkey WHERE o.o_custkey=1")
  R=()
  for M in naive fs queue; do
    mode $M; one >/dev/null; X=""
    for i in 1 2 3 4 5; do X="$X $(one)"; done
    R+=("$(mn "$X")")
  done
  printf "  %-9s %-10s %10s %11s %9s %10s\n" "$N" "$LD" "${R[0]}" "${R[1]}" "${R[2]}" \
    "$(awk -v x=${R[0]} -v y=${R[2]} 'BEGIN{printf "%.2f倍",y/x}')"
done
echo "  → 同期トリガーはファンアウトに比例して大きくなる。キューは 1 行の INSERT なので**大きさに関係なく定数**である。"
echo "  ※ ただし、この時点で派生テーブルはまだ直っていない。仕事が消えたのではなく、先送りされただけだ。"
echo

# ── ② 競合コスト ───────────────────────────────────────────────────────
echo "── ② 競合: 大口顧客(5,000 注文)のセグメント変更トランザクションが開いている間の無関係な UPDATE orders ──"
setsize 5000; refill
V=$(sql "SELECT o_orderkey FROM orders WHERE o_custkey=1 ORDER BY o_orderkey LIMIT 1")
for M in naive fs queue; do
  mode $M
  ( sql "BEGIN; UPDATE customer SET c_mktsegment='L'||nextval('seg_seq') WHERE c_custkey=1;
         SELECT pg_sleep(5); ROLLBACK;" >/dev/null 2>&1 ) &
  sleep 2.5
  s=$(date +%s%N); tsql 20 "UPDATE orders SET o_shippriority=7 WHERE o_orderkey=$V;" >/dev/null 2>&1; e=$(date +%s%N)
  printf "  %-10s 被害側の所要: %6d ms\n" "$M" $(( (e-s)/1000000 ))
  wait
done
echo "  → naive でもブロックされる。lineitem_denorm の行を更新する際に取った行ロックが sync_ord 経路と重なるため、"
echo "     FOR SHARE を使わなくても大口顧客ではどのみちブロックされる。"
echo "  ※ キューも 0 ではない。先行トランザクションが customer の行を掴んでおり、enq_ord はその行を読みは"
echo "     しないが、キューテーブル自体と共有リソースでわずかな競合が残る。それでも 1 桁倍の差である。"
echo

# ── ③ 処理量 ──────────────────────────────────────────────────────────
declare -A TPS
bench(){ PGBENCH -f "$(pg_stage "$1")" \
           -c "$CLIENTS" -j 4 -T "$SECS" -n tpch 2>&1 | grep -oP 'tps = \K[0-9.]+' | head -1; }
label(){ case $1 in off) echo "A. トリガーなし";; naive) echo "B. 同期 naive";;
                     fs) echo "C. 同期 FOR SHARE";; queue) echo "D. キュー (ワーカー OFF)";;
                     queue_w) echo "E. キュー (ワーカー ON)";; esac; }
throughput(){   # $1 = ワークロードファイル
  # **最初の構成を捨てるウォームアップが必要である。** ループの最初が A(トリガーなし)だが、
  # それが冷えたまま基準線になって「対比」列全体がずれた。証拠:
  #   ③-a  A 610 tps vs D(キュー+トリガー) 690 → D が 1.13 倍速い
  #   ③-b  A 524 tps vs D             697 → D が 1.33 倍速い
  # トリガーを**さらに**付ける構成がトリガーなしより速いことはあり得ない。順序が作った値である。
  clean_synth; refill; mode off; bench "$1" >/dev/null 2>&1
  printf "  %-20s %12s %8s %10s %10s\n" "構成" "tps" "対比" "キュー残量" "ドリフト"
  for M in off naive fs queue queue_w; do
    clean_synth; refill
    [ "$M" = queue_w ] && mode queue || mode $M
    WPID=""
    if [ "$M" = queue_w ]; then
      ( sql "CALL denorm_worker($((SECS+20)), 1000);" >/dev/null 2>&1 ) & WPID=$!
      sleep 0.3
    fi
    T=$(bench "$1"); TPS[$M]=$T
    if [ -n "$WPID" ]; then   # ワーカーがキューを空にするまで最大 60 秒待ってから最終状態を見る
      QW=0; until [ "$(sql "SELECT count(*) FROM denorm_queue")" -eq 0 ] || [ $QW -ge 600 ]; do
        sleep 0.1; QW=$((QW+1)); done
      kill $WPID 2>/dev/null; wait $WPID 2>/dev/null
    fi
    Q=$(sql "SELECT count(*) FROM denorm_queue")
    printf "  %-20s %12s %8s %10s %10s\n" "$(label $M)" "$T" \
      "$(awk -v a=${TPS[off]} -v b=$T 'BEGIN{printf "%.2f倍",a/b}')" "$Q" "$(drift)"
  done
  # トリガーを余計に付ける構成が基準線より速いのは物理的に不可能 — 残った偏りを伝える。
  for M in naive fs queue queue_w; do
    if awk -v a="${TPS[off]}" -v b="${TPS[$M]}" 'BEGIN{exit !(b>a*1.05)}'; then
      echo "  ⚠️ $(label $M) が「トリガーなし」より速く出た — **あり得ない値である。**"
      echo "     ウォームアップを入れたのに残った順序の偏りか、ノイズである。"
      echo "     **この表で A との比較を主張しないこと。** B・C の崩壊のように 1 桁倍を"
      echo "     超える差だけを読む(偏りのある実行での B 10 倍 · C 16 倍がその例)。"
      break
    fi
  done
}

cat > /tmp/t9_q_nat.sql <<'EOF'
\set cust random(1, 150)
\set ord  random(1, 600)
\set lnum random(90, 99)
\set seg  random(0, 100000)
BEGIN;
UPDATE customer SET c_mktsegment = 'S' || :seg WHERE c_custkey = :cust;
UPDATE orders   SET o_shippriority = :seg % 7 WHERE o_orderkey = :ord;
INSERT INTO lineitem (l_orderkey,l_partkey,l_suppkey,l_linenumber,l_quantity,l_extendedprice,
                      l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,
                      l_receiptdate,l_shipinstruct,l_shipmode,l_comment)
SELECT :ord,1,1,:lnum,1,100.00,0.05,0.05,'N','O',
       DATE '1995-01-01',DATE '1995-01-01',DATE '1995-01-01','DELIVER','AIR','q'
 WHERE EXISTS (SELECT 1 FROM orders WHERE o_orderkey = :ord)
ON CONFLICT DO NOTHING;
END;
EOF
cat > /tmp/t9_q_skew.sql <<'EOF'
\set r    random(1, 100)
\set ord  random(1, 5000)
\set lnum random(90, 99)
\set seg  random(0, 100000)
BEGIN;
\if :r <= 5
  UPDATE customer SET c_mktsegment = 'S' || :seg WHERE c_custkey = 1;
\endif
UPDATE orders SET o_shippriority = :seg % 7 WHERE o_orderkey = :ord;
INSERT INTO lineitem (l_orderkey,l_partkey,l_suppkey,l_linenumber,l_quantity,l_extendedprice,
                      l_discount,l_tax,l_returnflag,l_linestatus,l_shipdate,l_commitdate,
                      l_receiptdate,l_shipinstruct,l_shipmode,l_comment)
SELECT :ord,1,1,:lnum,1,100.00,0.05,0.05,'N','O',
       DATE '1995-01-01',DATE '1995-01-01',DATE '1995-01-01','DELIVER','AIR','q'
ON CONFLICT DO NOTHING;
END;
EOF

echo "── ③-a 処理量: 自然分布 (TPC-H 元データ、顧客あたり平均 10 注文) ──"
clean_synth; natural
throughput /tmp/t9_q_nat.sql
echo

echo "── ③-b 処理量: 偏り (注文 1~5,000 すべて顧客1 の所有、5% のトランザクションがその顧客のセグメントを変更) ──"
clean_synth; setsize 5000
throughput /tmp/t9_q_skew.sql
echo

# ── ④ 先送りされた仕事はどこへ行ったか ─────────────────────────────────────────
echo "── ④ 先送りされた仕事の行方: 遅延ウィンドウ · キューの滞留 · 合併効果 (偏りのあるワークロード) ──"
clean_synth; setsize 5000; refill; mode queue
( sql "CALL denorm_worker($((SECS+40)), 1000);" >/dev/null 2>&1 ) & WPID=$!
sleep 0.3
bench /tmp/t9_q_skew.sql >/dev/null
Q1=$(sql "SELECT count(*) FROM denorm_queue")
s=$(date +%s%N)
QW=0; until [ "$(sql "SELECT count(*) FROM denorm_queue")" -eq 0 ] || [ $QW -ge 600 ]; do sleep 0.1; QW=$((QW+1)); done
e=$(date +%s%N)
kill $WPID 2>/dev/null; wait $WPID 2>/dev/null
PSQL -c "SELECT count(*) AS バッチ数, sum(applied) AS キュー項目, sum(distinct_keys) AS 実作業キー,
                round(100.0*(1-sum(distinct_keys)::numeric/nullif(sum(applied),0)),1) AS 合併削減pct,
                round(avg(lag_ms)) AS 平均遅延ms, round(max(lag_ms)) AS 最大遅延ms
           FROM denorm_stat;"
echo "  負荷終了時点のキュー残量: $Q1 件 → 消化まで $(( (e-s)/1000000 )) ms"
echo "  最終ドリフト: $(drift)"
echo "  → キューはコストを消したのではなく**クリティカルパスの外へ移した。** 総仕事量はそのままである。"
echo "     変わったのは (a) ユーザーが待たない (b) ロックを長く握らない (c) バッチでまとめて仕事を減らす。"
echo "  ※ 合併削減pct は**キュー項目数基準**なので低く出る(ord/line キーはほとんど互いに異なる)。"
echo "     実際の削減は cust 経路に集中している。1 バッチの cust 項目数十件が配列要素 1 個に畳まれ、"
echo "     その 1 件が 2 万行の UPDATE を 1 回だけ回すようにする — 同期トリガーなら数十回回るところだ。"
echo

# ── ⑤ 整合性: 狙った競合で収束するか ──────────────────────────────
echo "── ⑤ 整合性: t9-concurrency.sh が捉えた H1 競合をキューで再現 ──"
clean_synth; setsize 5000; refill; mode queue
ORD=$(sql "SELECT o_orderkey FROM orders WHERE o_custkey=1 ORDER BY o_orderkey LIMIT 1")
( sql "BEGIN; UPDATE customer SET c_mktsegment='R'||nextval('seg_seq') WHERE c_custkey=1;
       SELECT pg_sleep(2); COMMIT;" >/dev/null 2>&1 ) &
sleep 0.7
sql "UPDATE orders SET o_shippriority=9 WHERE o_orderkey=$ORD;" >/dev/null 2>&1
wait
echo "  伝播前のドリフト: $(drift)   (キュー残量 $(sql "SELECT count(*) FROM denorm_queue"))"
sql "SELECT denorm_drain(5000); SELECT denorm_drain(5000);" >/dev/null 2>&1
echo "  伝播後のドリフト: $(drift)"
echo "  → キュー項目が見えるということはその変更がすでにコミットされて見えるということなので、ワーカーは古い値を"
echo "     読めない。naive 同期トリガーの競合(整合性の問題)が、キューでは遅延(可視性の問題)になる。"
echo

# ── ⑥ ワーカーが死んだら: 整合性バッチのコスト ─────────────────────────────────
echo "── ⑥ ワーカーが死ぬとドリフトは無期限に残る → 整合性バッチが必須 ──"
sql "UPDATE customer SET c_mktsegment='LOST' WHERE c_custkey BETWEEN 1 AND 50;" >/dev/null 2>&1
sql "TRUNCATE denorm_queue;" >/dev/null 2>&1     # キュー/ワーカー消失のシミュレーション
echo "  キュー消失後のドリフト: $(drift)  ← キューが空なのでワーカーは永遠に直せない"
RC=""
for i in 1 2 3; do
  s=$(date +%s%N)
  sql "WITH truth AS (SELECT l.l_orderkey,l.l_linenumber,c.c_mktsegment,o.o_orderdate,o.o_shippriority
       FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                       JOIN customer c ON o.o_custkey=c.c_custkey)
       UPDATE lineitem_denorm d SET c_mktsegment=t.c_mktsegment, o_orderdate=t.o_orderdate,
              o_shippriority=t.o_shippriority
         FROM truth t WHERE d.l_orderkey=t.l_orderkey AND d.l_linenumber=t.l_linenumber
          AND (d.c_mktsegment,d.o_orderdate,d.o_shippriority)
              IS DISTINCT FROM (t.c_mktsegment,t.o_orderdate,t.o_shippriority);" >/dev/null 2>&1
  e=$(date +%s%N); RC="$RC $(( (e-s)/1000000 ))"
done
echo "  全量突き合わせ(reconciliation)の所要: $(mn "$RC") ms (3 回の最小値、300 万行のフルスキャン)"
echo "  突き合わせ後のドリフト: $(drift)"
echo

echo "解釈:"
echo "  · キューが買ったもの: 書き込み遅延の定数化(ファンアウトに無関係)、被害半径の縮小、偏り下での処理量維持"
echo "  · 自然分布ではキュー(E)と FOR SHARE(C)の処理量はほぼ同じ。キューの利得は処理量ではなく"
echo "    **書き込み遅延と被害半径**である。処理量の差は偏りが生じて初めて開く。"
echo "  · キューが売ったもの: 遅延ウィンドウ、キュー/ワーカーという運用対象、突き合わせバッチの常時運用、"
echo "                そして「読む側が古い値に耐えられるか」という新たな要件"
echo "  · 総仕事量は減らない。移されただけだ — クリティカルパスの外へ、そしてバッチへ。"
echo "  · ファンアウト自体が手に負えなければキューでも救えない。遅延が無限に伸びるだけだ。"
echo "  → 選択基準は「整合性が重要か」ではなく「読む側の遅延予算がどれだけあるか」である。"
echo

# ── 後片付け ──────────────────────────────────────────────────────────────
# コマンドを表示するだけではいけない — トリガーは元データのすべての書き込みで発火し、残ったキュー/denorm
# テーブルは次の実習の数字を黙って変える。戻せるものは戻し、
# 戻せないものは何が残ったかを正確に伝える。
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — 残しておく。⚠️ トリガーが残るとその後のすべての書き込みで発火する。"
else
  sql "UPDATE orders o SET o_custkey=b.o_custkey FROM orders_cust_bak b
       WHERE o.o_orderkey=b.o_orderkey AND o.o_custkey IS DISTINCT FROM b.o_custkey;" >/dev/null 2>&1
  sql "DELETE FROM lineitem WHERE l_linenumber >= 90;" >/dev/null 2>&1
  # **t_enq_* も削除する。** 本スクリプトは同期トリガー(t_sync_*)とキュートリガー(t_enq_*)を
  # 両方作るのに、後片付けは t_sync_* しか削除していなかった。キューモードで終わると t_enq_* 3 個が
  # 残り、すぐ下の検査が「残ったトリガー 3」として捕まえた — 検査は正しく、後片付けが間違っていた。
  sql "DROP TRIGGER IF EXISTS t_sync_cust ON customer;
        DROP TRIGGER IF EXISTS t_sync_ord ON orders;
        DROP TRIGGER IF EXISTS t_sync_li ON lineitem;
        DROP TRIGGER IF EXISTS t_enq_cust ON customer;
        DROP TRIGGER IF EXISTS t_enq_ord ON orders;
        DROP TRIGGER IF EXISTS t_enq_line ON lineitem;
        DROP TABLE IF EXISTS lineitem_denorm, denorm_queue, denorm_stat, orders_cust_bak;" >/dev/null 2>&1
  LT=$(sql "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't\\_sync%' OR tgname LIKE 't\\_enq%'")
  LR=$(sql "SELECT count(*) FROM lineitem WHERE l_linenumber >= 90")
  echo "  トリガー・実験テーブル・合成行を削除し、orders.o_custkey を戻した。"
  echo "  残ったトリガー ${LT} / 合成 lineitem 行 ${LR}   (どちらも 0 であること)"
  echo "  ※ customer.c_mktsegment は測定中に変わったままである。ドキュメントの実測と合わせるには"
  echo "    ./scripts/restore-lab.sh --force-tpch で再ロードする。"
fi

# ここまで来たら本体の後片付けは終わっている — EXIT トラップが同じことを繰り返さないようにする。
LAB_DONE=1
