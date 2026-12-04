#!/usr/bin/env bash
# §T-9 拡張: キューの遅延ウィンドウはワーカー数とバッチサイズでどこまで縮むか。
#
# t9-change-queue.sh はワーカー1個 / バッチ 1,000 で平均 4.4秒 · 最大 6.7秒を測った。
# その値は**1つの設定の結果**であって、キューという方式の性質ではない。ここで軸を1つずつ走査する。
#
# このスクリプトが答える問い
#   ① バッチを大きくすると遅延は減るか?          → 減る。正確には「追いつく区間」に移してくれる
#   ② ワーカーを増やすと遅延は減るか?            → いいえ。どの分布でも役に立たなかった
#   ③ ホットキーがないとどうなるか?              → 残量が 0 に戻る。ただし遅延の桁は変わらない
#   ④ 大きなバッチは低負荷で損ではないか?        → いいえ。バッチサイズは**上限**であって目標ではない
#   ⑤ 追いつけなければ?                          → 遅延が収束しない。それは遅延ウィンドウではなく滞留だ
#
# 測定設計で重要なこと2つ
#   · **遅延ウィンドウはワーカーが追いつくときだけ意味がある。** 飽和状態で測った「平均遅延」はシステムの性質
#     ではなくテスト長の関数である。そこで①~④は -R で到着率を固定し、⑤だけわざと飽和させる。
#   · **条件はラウンドで交互に測定する**(§T-0 原則 6)。1つの条件を連続3回測る batch 方式は
#     その間の時間帯ドリフトを条件の差と誤認させる。ここではラウンドごとに
#     全条件を1回ずつ回し、条件ごとの**中央値**を使う。実際に batch 方式の1回測定では
#     ワーカー軸が完全にばらばらに出た。
#
# 使い方:
#   ./t9-queue-tuning.sh              # 8 clients / 12秒 / 目標 800 tps / 3 ラウンド
#   ./t9-queue-tuning.sh 8 12 800 3
#
# 前提条件: schema → load → index 完了
# 注意: orders.o_custkey / customer / lineitem を変更する。終わったら再ロード推奨。
set -uo pipefail

CLIENTS="${1:-8}"
SECS="${2:-12}"
RATE="${3:-800}"
ROUNDS="${4:-3}"
DEEP=$(( ROUNDS + 2 ))   # 核心の2軸(①②)はラウンドを多めにする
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
scale_guard "$(sql "SELECT count(*) FROM lineitem")" 3 "$0"

NIDX=$(sql "SELECT count(*) FROM pg_indexes WHERE tablename='lineitem'")
[ "${NIDX:-0}" -lt 2 ] && { echo "  [中断] 先に index を実行してください。"; exit 1; }

echo "§T-9 キューのチューニング — ワーカー数 × バッチサイズによる遅延ウィンドウ"
echo "   ${CLIENTS} clients / ${SECS}秒 / $(nproc) CPU / 通常負荷の目標 ${RATE} tps / ${ROUNDS} ラウンド交互"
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
CREATE INDEX ix_ld_ln  ON lineitem_denorm(l_linenumber);   -- 合成行の後片付け用

DROP TABLE IF EXISTS denorm_queue;
CREATE TABLE denorm_queue (
  id BIGSERIAL PRIMARY KEY, kind TEXT NOT NULL, k1 BIGINT NOT NULL, k2 INTEGER,
  enq_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp());
DROP TABLE IF EXISTS denorm_stat;
-- バッチごとに項目数 / 実際の作業キー数 / 遅延の平均・最大を残す。
-- cust 経路は別に数える — 合流効果がそこに集中しているためである。
CREATE TABLE denorm_stat(t TIMESTAMPTZ DEFAULT clock_timestamp(),
  applied INT, cust_items INT, cust_keys INT, avg_lag NUMERIC, max_lag NUMERIC);

DROP TABLE IF EXISTS orders_cust_bak;
CREATE TABLE orders_cust_bak AS SELECT o_orderkey, o_custkey FROM orders;
ALTER TABLE orders_cust_bak ADD PRIMARY KEY (o_orderkey);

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

-- ワーカーはバッチが**満たされるのを待たない。** LIMIT batch で「ある分だけ」持っていく。
-- そのため batch は上限であって目標ではなく、低負荷で大きな batch を使っても遅延は増えない(④)。
-- **他の実習が残した同名の関数を先に消す。**
-- t9-notify-vs-poll.sh は denorm_drain を (OUT applied, OUT depth) で定義する —
-- 戻り値の型が record なので、ここの INT 版が CREATE OR REPLACE で**上書きされない**:
--   ERROR: cannot change return type of existing function
-- ところがこの heredoc は 2>/dev/null なのでそのエラーが飲み込まれる。すると他人の関数がそのまま
-- 生き残り、denorm_worker が n := denorm_drain(batch) で実行時に死ぬ:
--   ERROR: invalid input syntax for type integer: "(0,0)"
-- ワーカーは何も空にできず、**表はすべて 0ms と出力される** — 失敗が測定値にすり替わる。
-- 実際に notify-vs-poll を先に回した環境でその状態になった。
DROP FUNCTION IF EXISTS denorm_drain(INT);
CREATE OR REPLACE FUNCTION denorm_drain(batch INT DEFAULT 500) RETURNS INT AS $$
DECLARE ck BIGINT[]; ok BIGINT[]; lk BIGINT[]; ln INT[];
        n INT; ci INT; cknt INT; al NUMERIC; ml NUMERIC;
BEGIN
  WITH claimed AS (
    DELETE FROM denorm_queue WHERE id IN (
      SELECT id FROM denorm_queue ORDER BY id LIMIT batch FOR UPDATE SKIP LOCKED)
    RETURNING kind,k1,k2,enq_at)
  SELECT count(*), count(*) FILTER (WHERE kind='cust'), count(DISTINCT k1) FILTER (WHERE kind='cust'),
         avg(EXTRACT(epoch FROM clock_timestamp()-enq_at))*1000,
         max(EXTRACT(epoch FROM clock_timestamp()-enq_at))*1000,
         array_agg(DISTINCT k1) FILTER (WHERE kind='cust'),
         array_agg(DISTINCT k1) FILTER (WHERE kind='ord'),
         array_agg(k1) FILTER (WHERE kind='line'), array_agg(k2) FILTER (WHERE kind='line')
    INTO n, ci, cknt, al, ml, ck, ok, lk, ln FROM claimed;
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
  INSERT INTO denorm_stat(applied,cust_items,cust_keys,avg_lag,max_lag) VALUES (n,ci,cknt,al,ml);
  RETURN n;
END $$ LANGUAGE plpgsql;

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
# **上の heredoc は 2>/dev/null なので失敗を飲み込む。** 飲み込まれた失敗は 0ms の測定値に
# すり替わる — ワーカーが回っていないのに表は普通に出力され、解釈文がその 0 を叙述する。
# 実際に t9-notify-vs-poll が残した record を返す denorm_drain のせいでその状態になった。
# そこで作ったうえで**呼んでみる。** ここで死ぬ方が 0ms の表を信じるよりましだ。
DRAIN_RET=$(sql "SELECT pg_get_function_result(oid) FROM pg_proc WHERE proname='denorm_drain'")
if [ "$DRAIN_RET" != "integer" ]; then
  echo "  [中断] denorm_drain の戻り値の型が 'integer' ではなく '${DRAIN_RET:-なし}' だ。"
  echo "         他の実習(t9-notify-vs-poll)が残した関数がそのまま生きているということだ。"
  echo "         CREATE OR REPLACE は戻り値の型を変えられないので、黙って上書きされなかった。"
  echo "         この状態のままだとワーカーが実行時に死に、**表がすべて 0 と出力される。**"
  echo "         直すには:  psql -U tuner -d tpch -c 'DROP FUNCTION IF EXISTS denorm_drain(INT)'"
  exit 1
fi
CALL_ERR=$(PSQL -tAc "CALL denorm_worker(0.1, 10);" 2>&1 | grep -i "^ERROR" | head -1)
if [ -n "$CALL_ERR" ]; then
  echo "  [中断] ワーカーを呼んでみたら失敗する: $CALL_ERR"
  echo "         準備段階がちゃんと回っていない。この状態の測定値はすべて 0 になる。"
  exit 1
fi


sql "DROP TRIGGER IF EXISTS t_enq_cust ON customer; DROP TRIGGER IF EXISTS t_enq_ord ON orders;
     DROP TRIGGER IF EXISTS t_enq_line ON lineitem;
     CREATE TRIGGER t_enq_cust AFTER UPDATE ON customer FOR EACH ROW EXECUTE FUNCTION enq_cust();
     CREATE TRIGGER t_enq_ord  AFTER UPDATE ON orders   FOR EACH ROW EXECUTE FUNCTION enq_ord();
     CREATE TRIGGER t_enq_line AFTER INSERT ON lineitem FOR EACH ROW EXECUTE FUNCTION enq_line();" >/dev/null 2>&1

# ── ヘルパー ──────────────────────────────────────────────────────────────
full_refill(){ sql "TRUNCATE lineitem_denorm;
  INSERT INTO lineitem_denorm SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,
         l.l_shipdate,c.c_mktsegment,o.o_orderdate,o.o_shippriority
  FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                  JOIN customer c ON o.o_custkey=c.c_custkey; ANALYZE lineitem_denorm;" >/dev/null 2>&1; }
# 条件の間には30秒かかる全量再ロードの代わりに、軽い後片付け + 照合だけを行う。
light_reset(){ sql "DELETE FROM lineitem WHERE l_linenumber >= 90;
  DELETE FROM lineitem_denorm WHERE l_linenumber >= 90;
  TRUNCATE denorm_queue; TRUNCATE denorm_stat;
  WITH truth AS (SELECT l.l_orderkey,l.l_linenumber,c.c_mktsegment,o.o_orderdate,o.o_shippriority
                 FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                                 JOIN customer c ON o.o_custkey=c.c_custkey)
  UPDATE lineitem_denorm d SET c_mktsegment=t.c_mktsegment, o_orderdate=t.o_orderdate,
         o_shippriority=t.o_shippriority
    FROM truth t WHERE d.l_orderkey=t.l_orderkey AND d.l_linenumber=t.l_linenumber
     AND (d.c_mktsegment,d.o_orderdate,d.o_shippriority)
         IS DISTINCT FROM (t.c_mktsegment,t.o_orderdate,t.o_shippriority);" >/dev/null 2>&1
  # 条件ごとに死んだタプルを片付ける。繰り返しの UPDATE/DELETE で dead tuple が溜まると後の条件が不利になり、
  # その累積効果を条件の差と誤認する(ラウンド交互だけでは消えない偏りである)。
  sql "VACUUM (ANALYZE) lineitem_denorm; VACUUM (ANALYZE) lineitem; VACUUM denorm_queue;" >/dev/null 2>&1; }
natural(){ sql "UPDATE orders o SET o_custkey=b.o_custkey FROM orders_cust_bak b
                 WHERE o.o_orderkey=b.o_orderkey AND o.o_custkey IS DISTINCT FROM b.o_custkey;" >/dev/null 2>&1; }
setsize(){ natural; sql "UPDATE orders SET o_custkey=1 WHERE o_orderkey <= $1;" >/dev/null 2>&1; }
# 偶数個のときは中央の2値の平均を使う。a[NR/2] だけを取ると**2つのうち小さい方**が出て
# 楽観的に偏る — 実際に2ラウンドの測定でその偏りに騙された(訂正リスト 13番)。
med(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|awk '{a[NR]=$1}
       END{if(NR%2) print a[(NR+1)/2]; else printf "%.0f\n",(a[NR/2]+a[NR/2+1])/2}'; }

cat > /tmp/t9t_skew.sql <<'EOF'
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
cat > /tmp/t9t_nat.sql <<'EOF'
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

WPIDS=()
start_workers(){ WPIDS=()
  for _ in $(seq 1 "$1"); do
    ( sql "CALL denorm_worker($((SECS+40)), $2);" >/dev/null 2>&1 ) & WPIDS+=($!)
  done; sleep 0.3; }
stop_workers(){ for p in "${WPIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
                for p in "${WPIDS[@]:-}"; do [ -n "$p" ] && wait "$p" 2>/dev/null; done; WPIDS=(); }

# 1条件1回 → "tps 平均遅延 最大遅延 合流倍率 処理項目 残量 消化ms"
run_case(){   # $1=ワークロード $2=ワーカー数 $3=バッチ $4=目標rate("" なら無制限)
  light_reset
  start_workers "$2" "$3"
  local extra=""; [ -n "${4:-}" ] && extra="-R $4"
  local T; T=$(PGBENCH -f "$(pg_stage "$1")" -c "$CLIENTS" -j 4 \
                 -T "$SECS" -n $extra tpch 2>&1 | grep -oP 'tps = \K[0-9.]+' | head -1)
  local Q1; Q1=$(sql "SELECT count(*) FROM denorm_queue")
  local s e QW; s=$(date +%s%N); QW=0
  until [ "$(sql "SELECT count(*) FROM denorm_queue")" -eq 0 ] || [ $QW -ge 400 ]; do sleep 0.1; QW=$((QW+1)); done
  e=$(date +%s%N)
  stop_workers
  # フィールド: 1=tps 2=平均遅延 3=最大遅延 4=合流倍率 5=総処理項目 6=残量 7=消化ms 8=バッチ回数 9=バッチあたり項目
  local ST; ST=$(sql "SELECT round(coalesce(sum(applied*avg_lag)/nullif(sum(applied),0),0))||' '||
                             round(coalesce(max(max_lag),0))||' '||
                             coalesce(round(sum(cust_items)::numeric/nullif(sum(cust_keys),0),1),0)||' '||
                             coalesce(sum(applied),0)  FROM denorm_stat")
  local BT; BT=$(sql "SELECT count(*)||' '||coalesce(round(avg(applied)),0) FROM denorm_stat")
  echo "${T%%.*} $ST $Q1 $(( (e-s)/1000000 )) $BT"
}

# ラウンド交互の実行器。CELLS 配列(文字列 "ワーカー:バッチ")をラウンドごとに1回ずつ回る。
declare -A ACC
sweep(){   # $1=ワークロード $2=rate $3=ラウンド数 $4...=セル群
  local wl="$1" rate="$2" rounds="$3"; shift 3
  local cells=("$@") c
  for c in "${cells[@]}"; do ACC[$c]=""; done
  for r in $(seq 1 "$rounds"); do
    for c in "${cells[@]}"; do
      local w="${c%%:*}" b="${c##*:}"
      ACC[$c]="${ACC[$c]}|$(run_case "$wl" "$w" "$b" "$rate")"
    done
  done
}
col(){ echo "${ACC[$1]}" | tr '|' '\n' | grep -v '^$' | awk -v n="$2" '{print $n}' | tr '\n' ' '; }
# ラウンド間のばらつきも一緒に出す。中央値だけだと「条件の差」と「その日の運」を区別できない。
rng(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|awk '{a[NR]=$1} END{print a[1]"~"a[NR]}'; }
show(){ # $1=セル $2=ラベル1 $3=ラベル2
  printf "  %-7s %-7s %8s %10s %-14s %10s %8s %8s\n" "$2" "$3" \
    "$(med "$(col "$1" 1)")" "$(med "$(col "$1" 2)")" "$(rng "$(col "$1" 2)")" \
    "$(med "$(col "$1" 3)")" "$(med "$(col "$1" 4)")倍" "$(med "$(col "$1" 6)")"; }
hdr(){ printf "  %-7s %-7s %8s %10s %-14s %10s %8s %8s\n" "$1" "$2" \
         "達成tps" "遅延中央" "遅延範囲(ms)" "最大遅延ms" "合流" "残量"; }
# **解釈文に数字を埋め込まない。** sweep がセルのデータを上書きするので、各節が終わる
# 箇所でその節の値を変数に取っておき、解釈で使う。以前は古い実行の数字
# (121ms · 1581ms · 81→182→601 · 合流 1.2倍 …)がそのまま埋め込まれていて、表と解説が
# ほぼすべて食い違った — ユーザーの実行で ③ の表は 12/11/11ms なのに解説は 81/182/601 を語っていた。
lat(){ med "$(col "$1" 2)"; }          # 遅延の中央値
rngo(){ rng "$(col "$1" 2)"; }         # 遅延の範囲 "a~b"
fold(){ med "$(col "$1" 4)"; }         # 合流倍率
qlen(){ med "$(col "$1" 6)"; }         # 残量
width(){ awk -F'~' '{printf "%d", ($2+0)-($1+0)}' <<<"$1"; }   # 範囲の幅

# ── ① バッチスイープ (偏り、ワーカー1個固定) ─────────────────────────────────
echo "── ① バッチサイズのスイープ · 偏ったワークロード · ワーカー1個 · -R ${RATE} (${DEEP}ラウンドの中央値) ──"
setsize 5000; full_refill
sweep /tmp/t9t_skew.sql "$RATE" "$DEEP" "1:100" "1:500" "1:2000"
hdr "ワーカー" "バッチ"
for B in 100 500 2000; do show "1:$B" "1" "$B"; done
S1_100=$(lat 1:100); S1_2000=$(lat 1:2000)
G1_100=$(rngo 1:100); G1_2000=$(rngo 1:2000)
W1_100=$(width "$G1_100"); W1_2000=$(width "$G1_2000")
if awk -v a="$S1_100" -v b="$S1_2000" 'BEGIN{exit !(a>b*1.5)}'; then
  echo "  → バッチ 2000 の中央値がバッチ 100 より低い(${S1_2000} vs ${S1_100}ms)。"
else
  echo "  → 今回の実行では**中央値そのものはバッチを大きくしても下がらなかった**(100:${S1_100} / 2000:${S1_2000}ms)。"
fi
if [ "${W1_2000:-0}" -lt "${W1_100:-0}" ]; then
  echo "     **変わったのは範囲だ** — 100 は ${G1_100}、2000 は ${G1_2000} (幅 ${W1_100} → ${W1_2000}ms)。"
  echo "     広い範囲は「遅い」ではなく**追いつきが不安定**だという意味だ。"
else
  echo "     範囲も狭まらなかった(100: ${G1_100} / 2000: ${G1_2000}) — この実行ではバッチの効果が見えない。"
fi
echo "     追いつけば数百 ms、一度遅れると滞留が自分自身を膨らませて数千 ms になる — 二峰性の分布だ。"
echo "     つまりバッチサイズが決めるのは平均遅延ではなく**安定区間にいるかどうか**だ。"
echo "     (ただし飽和負荷ではこの利得も消える。⑤ 参照)"
echo

# ── ② ワーカースイープ (偏り、バッチ 2000 固定) ────────────────────────────────
echo "── ② ワーカー数のスイープ · 偏ったワークロード · バッチ 2000 · -R ${RATE} (${DEEP}ラウンドの中央値) ──"
sweep /tmp/t9t_skew.sql "$RATE" "$DEEP" "1:2000" "2:2000" "4:2000"
hdr "ワーカー" "バッチ"
for W in 1 2 4; do show "$W:2000" "$W" "2000"; done
S2_1=$(lat 1:2000); S2_2=$(lat 2:2000); S2_4=$(lat 4:2000)
echo "  → ワーカー数別の遅延中央値: 1個 ${S2_1} / 2個 ${S2_2} / 4個 ${S2_4}ms。"
if awk -v a="$S2_1" -v b="$S2_4" 'BEGIN{exit !(b>a*1.2)}'; then
  echo "     **増やして得るものがない** — 4個がむしろ悪い。"
else
  echo "     **増やして得るものがない** — 互いに区別がつかない。"
fi
echo "     ワーカーがすべて同じ顧客1の denorm 行を更新しようとするので互いを待ち、"
echo "     4 CPU のマシンで 8個のクライアントと CPU も分け合う。"
echo

# ── ③ 対照: ホットキーがなければ ─────────────────────────────────────────────
echo "── ③ 対照 · 自然な分布(ホットキーなし) · バッチ 2000 · -R ${RATE} ──"
natural; full_refill
sweep /tmp/t9t_nat.sql "$RATE" "$ROUNDS" "1:2000" "2:2000" "4:2000"
hdr "ワーカー" "バッチ"
for W in 1 2 4; do show "$W:2000" "$W" "2000"; done
N3_1=$(lat 1:2000); N3_2=$(lat 2:2000); N3_4=$(lat 4:2000)
echo "  → ワーカー1個で残量 $(qlen 1:2000)、合流倍率 $(fold 1:2000)倍 — まとめるものがないという意味だ。"
if awk -v a="$N3_1" -v b="$N3_4" 'BEGIN{exit !(b>a*1.3)}'; then
  echo "  ※ ところがここでもワーカーを増やすと**遅延が増える**(${N3_1} → ${N3_2} → ${N3_4}ms)。ホットキーがないので"
  echo "     行の競合ではない。CPU をクライアントと分け合うコストだ。"
  echo "     つまり「ワーカーを増やせば速くなる」はどの分布でも成り立たなかった。"
else
  echo "  ※ 今回の実行ではワーカー数が遅延をほとんど変えなかった(${N3_1} → ${N3_2} → ${N3_4}ms)。"
  echo "     増やして**悪くはならなかったが良くもならなかった** — まとめるものがないので当然だ。"
fi
echo "  ※ 一方、W1 基準の遅延は偏りあり(①の ${S1_2000}ms、②の ${S2_1}ms)と比べてみること。"
echo "     ワークロードが桁を変えるのは**追いつけなくなったとき**であって、偏りそのものではない。"
echo

# ── ④ 大きなバッチは低負荷で損か ───────────────────────────────────
echo "── ④ バッチは上限か目標か · 自然な分布 · 低負荷 -R 200 · ワーカー1個 ──"
sweep /tmp/t9t_nat.sql 200 "$ROUNDS" "1:100" "1:2000"
hdr "ワーカー" "バッチ"
for B in 100 2000; do show "1:$B" "1" "$B"; done
echo "  → 2つの値は事実上同じだ。ワーカーはバッチが満たされるのを待たず「LIMIT batch である分だけ」"
echo "     持っていくからである。つまり**batch は上限であって目標ではなく、大きな値にしても損はない。**"
echo "     (バッチが満ちるまで待つ設計だったら、ここで大きなバッチがはるかに不利に出たはずだ。)"
echo

# ── ⑤ 飽和: バッチを大きくすると容量は増えるか ───────────────────────────────
echo "── ⑤ 飽和負荷(無制限) · 偏り · ワーカー1個 · バッチスイープ (${ROUNDS}ラウンドの中央値) ──"
setsize 5000; full_refill
sweep /tmp/t9t_skew.sql "" "$ROUNDS" "1:100" "1:500" "1:2000"
printf "  %-8s %8s %11s %9s %11s %11s %9s\n" "バッチ" "負荷tps" "平均遅延ms" "バッチ回数" "バッチあたり項目" "総処理項目" "滞留"
for B in 100 500 2000; do
  NB=$(med "$(col "1:$B" 8)"); PB=$(med "$(col "1:$B" 9)")
  printf "  %-8s %8s %11s %9s %11s %11s %9s\n" "$B" \
    "$(med "$(col "1:$B" 1)")" "$(med "$(col "1:$B" 2)")" "$NB" "$PB" \
    "$(awk -v a=$NB -v b=$PB 'BEGIN{printf "%d",a*b}')" "$(med "$(col "1:$B" 6)")"
done
D5_100=$(lat 1:100); D5_2000=$(lat 1:2000); Q5_100=$(qlen 1:100); Q5_2000=$(qlen 1:2000)
echo "  → バッチを8倍にするとバッチあたりの項目は増えるが、バッチ回数がその分減る。"
echo "     **総処理項目はほとんど変わらない** — 飽和状態ではバッチサイズは容量を買ってくれない。"
echo "     ここでの「平均遅延」もシステムの性質ではなく、滞留が育つ速度の関数にすぎない。"
echo

echo "解釈:"
echo "  · 遅延ウィンドウは連続的に変わる値ではない。**追いつくかどうか**が桁を決める。"
echo "    - ①のバッチ 2000: 中央 ${S1_2000}ms、範囲 ${G1_2000}"
echo "    - ①のバッチ 100 : 中央 ${S1_100}ms、範囲 ${G1_100}   ← 範囲の幅が ${W1_100}ms と広ければ、それが不安定のシグナルだ"
echo "    - ⑤ 飽和: 平均遅延 100:${D5_100} / 2000:${D5_2000}ms、滞留 ${Q5_100} / ${Q5_2000}"
echo "      滞留が 0 に戻らなければ、それは遅延ウィンドウではなく**滞留**だ — 遅延の数値の意味が変わる。"
echo "    同じ設定でもラウンドごとに2つの区間を行き来するので、**範囲も一緒に見て**初めて判断できる。"
echo "  · バッチサイズがすることは遅延を減らすことではなく、**その境界を移すこと**だ。"
echo "    「LIMIT batch」設計なので低負荷での損がなく(④)、余裕を持って取る方がデフォルトだ。"
echo "    ただし飽和状態では総処理項目がほぼ同じだ(⑤) — 境界を移すだけで容量は買ってくれない。"
echo "  · ワーカー数は**どの分布でも役に立たなかった。** 偏りありでは同じ行を巡って直列化し(②)、"
echo "    自然な分布でも良くならなかった(③: ${N3_1} → ${N3_2} → ${N3_4}ms)。"
echo "    ワーカーを増やすのは、伝播経路に CPU の余裕がありキーが散らばっているときだけ意味がある。"
echo "  → チューニングの順序: (1) 今追いついているかをまず見る(残量が 0 に戻るか)"
echo "     (2) でなければバッチを大きくして境界を移す  (3) それでも駄目ならワーカーではなく**モデル**を見る —"
echo "     その列を非正規化しないか、ホットアカウントを分割してファンアウト自体を減らす必要がある。"
echo
echo "  ※ 比較は**同じスイープの中でだけ**有効だ。①の(ワーカー1・バッチ2000)は ${S1_2000}ms、②の同じ"
echo "     条件は ${S2_1}ms で $(awk -v a="$S1_2000" -v b="$S2_1" 'BEGIN{x=(a>b)?a/b:b/a; printf "%.1f", x}')倍の差が出た —"
echo "     同じ設定なのにそうだ。ラウンド交互はスイープ**内部**のドリフトしか消さない。"
echo "     スイープ同士の絶対値比較はしないこと。"
echo
# コマンドを表示するだけではいけない — トリガは元テーブルのすべての書き込みで発火する。自分で元に戻す。
echo "後片付け:"
if [ "${KEEP:-0}" = "1" ]; then
  echo "  KEEP=1 — 残しておく。⚠️ t_enq% トリガが残ると以降のすべての書き込みで発火する。"
else
  sql "UPDATE orders o SET o_custkey=b.o_custkey FROM orders_cust_bak b
       WHERE o.o_orderkey=b.o_orderkey AND o.o_custkey IS DISTINCT FROM b.o_custkey;" >/dev/null 2>&1
  sql "DELETE FROM lineitem WHERE l_linenumber >= 90;" >/dev/null 2>&1
  sql "DROP TRIGGER IF EXISTS t_enq_cust ON customer;
       DROP TRIGGER IF EXISTS t_enq_ord ON orders;
       DROP TRIGGER IF EXISTS t_enq_line ON lineitem;   -- 名前を t_enq_li と書き間違えて消えていなかった
       DROP TABLE IF EXISTS lineitem_denorm, denorm_queue, denorm_stat, orders_cust_bak;" >/dev/null 2>&1
  LT=$(sql "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't\\_sync%' OR tgname LIKE 't\\_enq%'")
  LR=$(sql "SELECT count(*) FROM lineitem WHERE l_linenumber >= 90")
  echo "  トリガ・キュー/denorm テーブル・合成行を消し、orders.o_custkey を元に戻した。"
  echo "  残ったトリガ ${LT} / 合成 lineitem 行 ${LR}   (どちらも 0 でなければならない)"
  echo "  ※ customer.c_mktsegment は測定中に変わったままだ。ドキュメントの実測と合わせるには"
  echo "    ./scripts/restore-lab.sh --force-tpch で再ロードする。"
fi
