#!/usr/bin/env bash
# §T-9 拡張: ワーカーをどう起こすか — NOTIFY / 固定ウィンドウ / 適応型(時間) / 適応型(キュー深さ)。
#
# t9-queue-tuning.sh は低負荷(-R 200)でバッチ 100/2000 のどちらも 57~59ms が出た。
# バッチと無関係に床が決まっているということで、有力な容疑者はワーカーの**20ms 固定 sleep** だ。
# ここでその仮説を検証する。
#
# このスクリプトが答える問い
#   ① 低負荷の遅延の床は本当に sleep か?          → sleep 間隔を変えて床がそれに追従して動くかを見る
#   ② NOTIFY で起こすとその床は消えるか?
#      書き込みが頻繁になると、NOTIFY がトランザクションごとに起きてビジーポーリングに退化するか?
#      そうなら**デバウンス**(最初の通知の後ウィンドウの間さらに溜めて一度に処理)がそれを元に戻すか?
#      固定ウィンドウは閑散時に純損だった — **適応型ウィンドウ**(待ち時間をその都度計算)がそれをなくすか?
#      適応型は時間しか見ないので、仕事が溜まっていても待つ — **キュー深さのシグナル**がそれをなくすか?
#   ③ NOTIFY はタダか?                             → いいえ。書き込み経路に数倍が乗る
#      (倍率はマシン・負荷ごとに違う。このラボで 1.6倍も 3.97倍も見た — ③がその都度測る)
#
# 5つの方式が競う点
#   ポーリング    : 遅延の下限 = 間隔/2。間隔を縮めると遅延は減るが、空振りの往復が爆増する
#   NOTIFY        : 遅延の下限が消える。代わりに**書き込みトランザクションの数だけ**起きる
#   固定ウィンドウ: 通知で起こしつつウィンドウを置き、複数の通知を一度にまとめる。
#              忙しいときは往復が減るが、閑散時は溜めるものがなく遅延だけが付く
#   適応型(時間): ウィンドウの代わりに**drain 間の最小間隔**を保証する。待ち時間を計算するので
#              閑散時は 0 を待ち(=NOTIFY)、忙しいときは自動的に溜める(=固定ウィンドウ)。
#              弱点は時間しか見ないこと — 仕事が溜まっていても間隔を待つ
#   適応型(キュー深さ): 残り深さ >= 閾値ならペーシングを飛ばして即座に次のバッチへ行く。
#              深さは drain が一緒に返すので**追加の往復がない**。
#              「待ってもそれ以上溜まるものがないときだけ待つ」が目的である
#
# 滞留区間(ワーカーが追いつけない状態)での比較は**このスクリプトでは再現できなかった。**
# 偏ったワークロードで滞留を作ろうとしたが、ワーカーがバッチを一度も適用できないままキューが空になる
# 状態が出て解釈不能だった(原因未解明)。その区間の結論は t9-queue-tuning.sh ⑤ を参照 —
# 滞留が支配し、バッチサイズさえ総処理量を変えられない。ここでの再現は残された課題である。
#
# 公平性のための設計
#   · すべての方式が**同じクライアント(t9_worker.py)**で回る。plpgsql vs Python を比較すると
#     起こし方ではなく言語と往復コストを比較することになる。
#   · ①② は**すべて NOTIFY を発行するトリガ**で回る(poll ワーカーは無視するだけ)。
#     そうすることで書き込み経路が同一になり、遅延の差だけが残る。NOTIFY の書き込みコストは③で別に測る。
#
# 使い方:
#   ./t9-notify-vs-poll.sh              # 8 clients / 12秒 / 3 ラウンド
#   ./t9-notify-vs-poll.sh 8 12 3
#
# 前提条件: schema → load → index 完了、そして psycopg2 (pip install psycopg2-binary)
set -uo pipefail

CLIENTS="${1:-8}"
SECS="${2:-12}"
ROUNDS="${3:-3}"
# どの節を回すか。⑤(境界探し)は rate を走査するので時間がかかるが、デフォルトに入れて最後に置く。
ONLY="${ONLY:-123456}"
want() { case "$ONLY" in *"$1"*) return 0;; *) return 1;; esac; }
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

HERE="$(cd "$(dirname "$0")" && pwd)"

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

NIDX=$(sql "SELECT count(*) FROM pg_indexes WHERE tablename='lineitem'")
[ "${NIDX:-0}" -lt 2 ] && { echo "  [中断] 先に index を実行してください。"; exit 1; }
python3 -c "import psycopg2" 2>/dev/null || { echo "  [中断] pip install psycopg2-binary"; exit 1; }

echo "§T-9 ワーカーの起こし方の比較 — ${CLIENTS} clients / ${SECS}秒 / $(nproc) CPU / ${ROUNDS}ラウンド交互"
echo

# ── スキーマ (t9-queue-tuning.sh と同一 + NOTIFY 版) ───────────────────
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
CREATE INDEX ix_ld_ln  ON lineitem_denorm(l_linenumber);

DROP TABLE IF EXISTS denorm_queue;
CREATE TABLE denorm_queue (
  id BIGSERIAL PRIMARY KEY, kind TEXT NOT NULL, k1 BIGINT NOT NULL, k2 INTEGER,
  enq_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp());
DROP TABLE IF EXISTS denorm_stat;
CREATE TABLE denorm_stat(t TIMESTAMPTZ DEFAULT clock_timestamp(),
  applied INT, cust_items INT, cust_keys INT, avg_lag NUMERIC, max_lag NUMERIC);

DROP TABLE IF EXISTS orders_cust_bak;
CREATE TABLE orders_cust_bak AS SELECT o_orderkey, o_custkey FROM orders;
ALTER TABLE orders_cust_bak ADD PRIMARY KEY (o_orderkey);

-- 通知なし版(③の基準線)
CREATE OR REPLACE FUNCTION enq_cust() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    INSERT INTO denorm_queue(kind,k1) VALUES ('cust', NEW.c_custkey);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION enq_ord() RETURNS trigger AS $$
BEGIN
  IF NEW.o_shippriority IS DISTINCT FROM OLD.o_shippriority
     OR NEW.o_custkey IS DISTINCT FROM OLD.o_custkey
     OR NEW.o_orderdate IS DISTINCT FROM OLD.o_orderdate THEN
    INSERT INTO denorm_queue(kind,k1) VALUES ('ord', NEW.o_orderkey);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION enq_line() RETURNS trigger AS $$
BEGIN
  INSERT INTO denorm_queue(kind,k1,k2) VALUES ('line', NEW.l_orderkey, NEW.l_linenumber);
  RETURN NEW;
END $$ LANGUAGE plpgsql;

-- 通知付き版。payload を空にしておくと PostgreSQL が1トランザクション内の同一通知を
-- 1つにまとめるので、行数と無関係にトランザクションあたり1件だけ送られる。
CREATE OR REPLACE FUNCTION enq_cust_n() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    INSERT INTO denorm_queue(kind,k1) VALUES ('cust', NEW.c_custkey);
    PERFORM pg_notify('denorm_q','');
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION enq_ord_n() RETURNS trigger AS $$
BEGIN
  IF NEW.o_shippriority IS DISTINCT FROM OLD.o_shippriority
     OR NEW.o_custkey IS DISTINCT FROM OLD.o_custkey
     OR NEW.o_orderdate IS DISTINCT FROM OLD.o_orderdate THEN
    INSERT INTO denorm_queue(kind,k1) VALUES ('ord', NEW.o_orderkey);
    PERFORM pg_notify('denorm_q','');
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION enq_line_n() RETURNS trigger AS $$
BEGIN
  INSERT INTO denorm_queue(kind,k1,k2) VALUES ('line', NEW.l_orderkey, NEW.l_linenumber);
  PERFORM pg_notify('denorm_q','');
  RETURN NEW;
END $$ LANGUAGE plpgsql;

-- 戻り値の型が int → record に変わった。CREATE OR REPLACE は**戻り値の型を変えられないので**
-- 明示的に DROP する必要がある。最初これを忘れたが、heredoc が 2>/dev/null なのでエラーが
-- 黙って飲み込まれ、古い関数がそのまま残ってワーカーが毎ループ失敗した(全指標 0 — 訂正リスト 15番)。
DROP FUNCTION IF EXISTS denorm_drain(INT);

-- applied と一緒に**残りのキュー深さ**を返す。深さを別に問い合わせると往復が1つ増えるが、
-- そうなると「往復を減らすための制御」が自ら往復を作る自己矛盾になる。
-- 深さを使わないモードも同じ関数を呼ぶので、この追加コストはすべてのモードが等しく払う。
CREATE OR REPLACE FUNCTION denorm_drain(batch INT DEFAULT 500,
                                        OUT applied INT, OUT depth INT) AS $$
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
  IF n = 0 THEN applied := 0; depth := 0; RETURN; END IF;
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
  applied := n;
  depth := (SELECT count(*) FROM denorm_queue);
END $$ LANGUAGE plpgsql;
EOSQL

trg(){   # plain | notify
  local s=""; [ "$1" = notify ] && s="_n"
  sql "DROP TRIGGER IF EXISTS t_enq_cust ON customer; DROP TRIGGER IF EXISTS t_enq_ord ON orders;
       DROP TRIGGER IF EXISTS t_enq_line ON lineitem;
       CREATE TRIGGER t_enq_cust AFTER UPDATE ON customer FOR EACH ROW EXECUTE FUNCTION enq_cust$s();
       CREATE TRIGGER t_enq_ord  AFTER UPDATE ON orders   FOR EACH ROW EXECUTE FUNCTION enq_ord$s();
       CREATE TRIGGER t_enq_line AFTER INSERT ON lineitem FOR EACH ROW EXECUTE FUNCTION enq_line$s();" >/dev/null 2>&1; }

full_refill(){ sql "TRUNCATE lineitem_denorm;
  INSERT INTO lineitem_denorm SELECT l.l_orderkey,l.l_linenumber,l.l_extendedprice,l.l_discount,
         l.l_shipdate,c.c_mktsegment,o.o_orderdate,o.o_shippriority
  FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                  JOIN customer c ON o.o_custkey=c.c_custkey; ANALYZE lineitem_denorm;" >/dev/null 2>&1; }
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
  sql "VACUUM (ANALYZE) lineitem_denorm; VACUUM (ANALYZE) lineitem; VACUUM denorm_queue;" >/dev/null 2>&1; }
med(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|awk '{a[NR]=$1}
       END{if(NR%2) print a[(NR+1)/2]; else printf "%.0f\n",(a[NR/2]+a[NR/2+1])/2}'; }
rng(){ echo "$1"|tr ' ' '\n'|grep -v '^$'|sort -g|awk '{a[NR]=$1} END{print a[1]"~"a[NR]}'; }

cat > /tmp/t9n_nat.sql <<'EOF'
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

# **END; を忘れないこと。** BEGIN だけでコミットがないと、毎回の繰り返しの書き込みが接続終了時に
# 丸ごとロールバックされる — それなのに pgbench は "failed 0" と報告し、tps も正常に出力する。
# するとキューが空でワーカーが何もしていないのに、出力は「遅延 0 / 往復 2」なので故障ではなく
# 結果のように見える。この1行がなかったせいで、滞留区間の節を原因もわからないまま丸ごと消したことがある。
cat > /tmp/t9n_skew.sql <<'EOF'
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

# 1条件1回 → "tps 平均遅延 最大遅延 バッチ数 空ポーリング 処理項目 残量"
run_case(){   # $1=モード指定("poll:20"|"notify") $2=目標rate("" なら無制限) $3=ワークロードファイル
  light_reset
  local m="${1%%:*}" v="${1##*:}"; [ "$m" = notify ] && v=0
  rm -f /tmp/t9n_w.txt
  python3 "$HERE/t9_worker.py" --mode "$m" --sleep-ms "$v" --debounce-ms "$v" \
      --min-interval-ms "$v" --depth-threshold 500 --batch 2000 \
      --secs $((SECS+25)) --host "$PGHOST_" --port "$PGPORT_" --stats /tmp/t9n_w.txt \
      >/dev/null 2>&1 & local WP=$!
  sleep 0.4
  local extra=""; [ -n "${2:-}" ] && extra="-R $2"
  local T; T=$(PGBENCH -f "$(pg_stage "${3:-/tmp/t9n_nat.sql}")" \
                 -c "$CLIENTS" -j 4 -T "$SECS" -n $extra tpch 2>&1 \
               | grep -oP 'tps = \K[0-9.]+' | head -1)
  # 負荷終了直後の残量がそのまま「追いついていたか」の指標だ。ここで 0 になるのを
  # 待ってしまうと、滞留区間を作っておきながら残量 0 と報告することになる(実際にそのミスをした)。
  local Q1; Q1=$(sql "SELECT count(*) FROM denorm_queue")
  kill $WP 2>/dev/null; wait $WP 2>/dev/null
  local ST; ST=$(sql "SELECT round(coalesce(sum(applied*avg_lag)/nullif(sum(applied),0),0))||' '||
                             round(coalesce(max(max_lag),0)) FROM denorm_stat")
  local WS="0 0 0"; [ -s /tmp/t9n_w.txt ] && WS=$(cat /tmp/t9n_w.txt)
  # 往復 = 処理バッチ数 + 空ポーリング = ワーカーが DB を叩いた総回数
  local TRIPS; TRIPS=$(echo "$WS" | awk '{print $1+$2}')
  local PERB;  PERB=$(echo "$WS" | awk '{printf "%.1f", ($1>0)?$3/$1:0}')
  echo "${T%%.*} $ST $WS $Q1 $TRIPS $PERB"
}

declare -A ACC
sweep(){   # $1=rate $2=ラウンド $3=ワークロード $4...=モード群
  local rate="$1" rounds="$2" wl="$3"; shift 3
  local modes=("$@") m
  for m in "${modes[@]}"; do ACC[$m]=""; done
  for r in $(seq 1 "$rounds"); do
    for m in "${modes[@]}"; do ACC[$m]="${ACC[$m]}|$(run_case "$m" "$rate" "$wl")"; done
  done
}
col(){ echo "${ACC[$1]}" | tr '|' '\n' | grep -v '^$' | awk -v n="$2" '{print $n}' | tr '\n' ' '; }
# 残量列がないと、**処理を減らして得た低い遅延**を良い結果と読んでしまう。
# 実際にバッチあたりの項目が方式ごとに3倍ずつ分かれる実行が出たが、残量がないので
# それが「うまく溜めた」のか「後ろに積んでおいた」のか、表だけでは判別できなかった。
hdr(){ printf "  %-16s %7s %8s %-12s %8s %8s %8s %9s %7s\n" \
        "起こし方" "達成tps" "遅延中央" "遅延範囲(ms)" "最大遅延" "往復" "空ポーリング" "バッチあたり項目" "残量"; }
show(){ printf "  %-16s %7s %8s %-12s %8s %8s %8s %9s %7s\n" "$2" \
        "$(med "$(col "$1" 1)")" "$(med "$(col "$1" 2)")" "$(rng "$(col "$1" 2)")" \
        "$(med "$(col "$1" 3)")" "$(med "$(col "$1" 8)")" "$(med "$(col "$1" 5)")" \
        "$(med "$(col "$1" 9)")" "$(med "$(col "$1" 7)")"; }
vrem(){ med "$(col "$1" 7)"; }   # 残量 — 追いついていたか

MODES=("notify" "debounce:20" "adaptive:5" "adaptive:20" "qdepth:5" "qdepth:20")
lbl(){ case $1 in poll:200) echo "ポーリング 200ms";; poll:20) echo "ポーリング 20ms";;
                  poll:1) echo "ポーリング 1ms";; notify) echo "NOTIFY";;
                  debounce:5) echo "固定ウィンドウ 5ms";; debounce:20) echo "固定ウィンドウ 20ms";;
                  debounce:50) echo "固定ウィンドウ 50ms";;
                  adaptive:5) echo "適応型 5ms";; adaptive:20) echo "適応型 20ms";;
                  qdepth:5) echo "キュー深さ 5ms";; qdepth:20) echo "キュー深さ 20ms";;
                  poll:20) echo "ポーリング 20ms";; adaptive:5) echo "適応型 5ms";; esac; }

# ── 解釈文が使う値を取り出すヘルパー ──────────────────────────────────────
# sweep が ACC を丸ごと上書きする。そのため**各節が終わる箇所で**値を変数に
# 取り出しておく必要がある。これをしなかったせいで、このスクリプトの解釈文がずっと前の実行の数字をそのまま
# 抱えていた — 表には 986 が出力されているのに、文は「NOTIFY が 7,078 で圧倒的」と言っていた。
# 表と文が違えば、読む人は文を信じる。だから文を表から作る。
vlat(){  med "$(col "$1" 2)"; }   # 遅延の中央値(ms)
vtrip(){ med "$(col "$1" 8)"; }   # 往復 = 処理バッチ + 空ポーリング
vemp(){  med "$(col "$1" 5)"; }   # 空ポーリング
vper(){  med "$(col "$1" 9)"; }   # バッチあたり項目
# 空値を 0 と読んで「勝った」ことになってはいけない — 両方に値があるときだけ比較する。
lt(){ [ -n "${1:-}" ] && [ -n "${2:-}" ] && awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0<b+0)}'; }
rat(){ awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN{if(b+0==0)print "?";else printf "%.2f",a/b}'; }
# 2つの値が 15% 以内なら「事実上同じ」とみなす。ノイズを発見と読まないためである。
near(){ [ -n "${1:-}" ] && [ -n "${2:-}" ] && \
        awk -v a="$1" -v b="$2" 'BEGIN{exit !(b+0>0 && (a+0)<(b+0)*1.15 && (a+0)>(b+0)*0.85)}'; }
# 与えられたモードのうち、$1 列が最大/最小のモードのラベルと値を "ラベル|値" で返す。
pick(){ local want="$1" cmp="$2"; shift 2
        local bl="" bv="" m v
        for m in "$@"; do v=$(vtrip "$m"); [ "$want" = lat ] && v=$(vlat "$m")
          [ -z "$v" ] && continue
          if [ -z "$bv" ] || awk -v a="$v" -v b="$bv" -v c="$cmp" \
               'BEGIN{exit !(c=="max" ? a+0>b+0 : a+0<b+0)}'; then bv=$v; bl=$(lbl $m); fi
        done; echo "$bl|$bv"; }

if want 1; then
# ── ① ごく低い負荷 ──────────────────────────────────────────────────
echo "── ① 低負荷(-R 50) · 自然な分布 · バッチ 2000 (${ROUNDS}ラウンドの中央値) ──"
sql "UPDATE orders o SET o_custkey=b.o_custkey FROM orders_cust_bak b
      WHERE o.o_orderkey=b.o_orderkey AND o.o_custkey IS DISTINCT FROM b.o_custkey;" >/dev/null 2>&1
full_refill; trg notify
sweep 50 "$ROUNDS" /tmp/t9n_nat.sql "${MODES[@]}"
hdr; for m in "${MODES[@]}"; do show "$m" "$(lbl $m)"; done
# 値を今取り出しておく — 次の sweep が ACC を上書きする。
LO_NOT=$(vlat notify);      TO_NOT=$(vtrip notify);      EO_NOT=$(vemp notify)
LO_D20=$(vlat debounce:20); TO_D20=$(vtrip debounce:20); EO_D20=$(vemp debounce:20)
LO_A20=$(vlat adaptive:20); TO_A20=$(vtrip adaptive:20); EO_A20=$(vemp adaptive:20)
LO_A5=$(vlat adaptive:5);   TO_A5=$(vtrip adaptive:5)
LO_Q20=$(vlat qdepth:20);   TO_Q20=$(vtrip qdepth:20)
echo "  → ポーリング間隔が遅延の床をそのまま決める。キューが空の時間がほとんどなので"
echo "     「いつ起きるか」がそのまま「いつ反映されるか」だ。"
IFS='|' read -r BL BV <<<"$(pick lat min "${MODES[@]}")"
IFS='|' read -r WL WV <<<"$(pick lat max "${MODES[@]}")"
# **順位を付ける前に、区別できるかをまず見る。** 6つの値が 16~24ms に収まり
# 範囲同士が重なる実行で「最低はキュー深さ 5ms」と書くのは、ノイズを発見と読むことだ。
if awk -v a="$WV" -v b="$BV" 'BEGIN{exit !(b+0>0 && (a+0) < (b+0)*1.5+3)}'; then
  echo "  ※ この負荷では**遅延で方式を区別できない** — 最低 ${BV}ms、最高 ${WV}ms で"
  echo "     範囲同士が重なる。順位を付けるな。①のシグナルは遅延ではなく右の2列だ。"
elif [ "$BL" = "NOTIFY" ]; then
  echo "  ★ NOTIFY が遅延最低だ(${LO_NOT}ms) — 待つウィンドウがまったくないので床もない。"
else
  echo "  ※ 今回の実行の遅延最低は NOTIFY(${LO_NOT}ms)ではなく ${BL}(${BV}ms)だ。"
fi
IFS='|' read -r TL TV <<<"$(pick trip max "${MODES[@]}")"
echo "     代わりに往復は ${TL} が最も多い(${TV}) — コミットごとに起きる代償だ。"
echo "  ※ ここでは空ポーリングの差が大きく開く: NOTIFY ${EO_NOT} / 固定ウィンドウ20 ${EO_D20} / 適応型20 ${EO_A20}。"
echo "     キューが空の時間が長く、「起きたのにやることがない」往復がそのまま積み上がるからだ。"
if lt "$LO_NOT" "$LO_D20"; then
  echo "  ※ 固定ウィンドウはここでは損だ。閑散時はウィンドウ内に溜まるものがなく、ウィンドウがただの待ちになる"
  echo "     — 固定ウィンドウ 20ms の遅延 ${LO_D20}ms が NOTIFY(${LO_NOT}ms)より高い。"
else
  echo "  ※ 今回の実行では固定ウィンドウ 20ms(${LO_D20}ms)が NOTIFY(${LO_NOT}ms)より低かった —"
  echo "     「閑散時はウィンドウが損」が再現しなかった。"
fi
if lt "$LO_A20" "$LO_D20" && lt "$TO_A20" "$TO_D20"; then
  echo "  ★ 適応型ウィンドウはその損を減らす。**同じ 20ms で固定ウィンドウに両軸とも勝つ** —"
  echo "     遅延 ${LO_D20}→${LO_A20}ms、往復 ${TO_D20}→${TO_A20}。"
  echo "     待つ時間を計算するので、直前の drain から既に経った分は待たないからだ。"
else
  echo "  ※ 今回の実行で適応型は固定ウィンドウに両軸とも勝つことはできなかった"
  echo "     (遅延 ${LO_D20}→${LO_A20}ms / 往復 ${TO_D20}→${TO_A20})。"
fi
echo

fi

if want 2; then
# ── ② 中程度の負荷 ───────────────────────────────────────────────────────
echo "── ② 中負荷(-R 800) · 自然な分布 · バッチ 2000 (${ROUNDS}ラウンドの中央値) ──"
sweep 800 "$ROUNDS" /tmp/t9n_nat.sql "${MODES[@]}"
hdr; for m in "${MODES[@]}"; do show "$m" "$(lbl $m)"; done
MD_NOT=$(vlat notify);      TD_NOT=$(vtrip notify);      ED_NOT=$(vemp notify);      PD_NOT=$(vper notify)
MD_D20=$(vlat debounce:20); TD_D20=$(vtrip debounce:20)
MD_A5=$(vlat adaptive:5);   TD_A5=$(vtrip adaptive:5);    PD_A5=$(vper adaptive:5)
MD_A20=$(vlat adaptive:20); TD_A20=$(vtrip adaptive:20);  ED_A20=$(vemp adaptive:20); PD_A20=$(vper adaptive:20)
MD_Q20=$(vlat qdepth:20);   TD_Q20=$(vtrip qdepth:20);    PD_Q20=$(vper qdepth:20)
# ①の順位をそのまま引き継いで「順序はそのままだ」と書いていた箇所。実際には①で3位だった
# NOTIFY が②で最下位に落ちた実行が出た。順位が変わること自体がこの節の発見なので、
# 引き継がずに**ここで改めて決める。**
IFS='|' read -r WL WV <<<"$(pick lat max "${MODES[@]}")"
IFS='|' read -r BL BV <<<"$(pick lat min "${MODES[@]}")"
echo "  → 負荷が上がると遅延が分かれる — 最低 ${BL}(${BV}ms)、最高 ${WL}(${WV}ms) で $(rat "$WV" "$BV")倍の差だ。"
if [ -n "${LO_NOT:-}" ] && lt "$LO_NOT" "$LO_D20" && [ "$WL" = "NOTIFY" ]; then
  echo "  ★ **順位が逆転した。** ①(低負荷)では NOTIFY は固定ウィンドウより遅延が低かったが"
  echo "     (${LO_NOT} vs ${LO_D20}ms)、ここでは NOTIFY が最も高い(${MD_NOT}ms)。"
  echo "     コミットごとに起きるせいで**溜める機会を得られないからだ** — バッチあたり項目を見よ。"
else
  echo "     ワーカーが追いついている限りキューは頻繁に空になるので、ここでも「いつ起きるか」が遅延を支配する。"
fi
# 以前は「NOTIFY が 7,078 で圧倒的」と埋め込んでいた。実測は 986 対 922 だった —
# **1.07倍を「圧倒的」と書いたのだ。** そこで最大・最小を探して述べ、差も一緒に出力する。
IFS='|' read -r TL TV <<<"$(pick trip max "${MODES[@]}")"
IFS='|' read -r NL NV <<<"$(pick trip min "${MODES[@]}")"
echo "  ★ 往復の列では順序が変わる — 最も多いのが **${TL}(${TV})**、最も少ないのが ${NL}(${NV}) だ。"
if [ "$TL" = "NOTIFY" ]; then
  echo "     NOTIFY が一番上に来たのは、トランザクションごとに通知が1つずつ送られるからだ —"
  echo "     通知ベースが**トランザクション速度のポーリングに退化**する方向だ。"
  echo "     ただしこの実行の差は $(rat "$TV" "$NV")倍だ。「圧倒的」か「ようやく先行した」かは"
  echo "     その倍率で判断せよ — 境界そのものは⑤で書き込み率を走査して探す。"
else
  echo "     今回の実行で NOTIFY(${TD_NOT})は往復最大ではない — この負荷ではまだ退化が見えない。"
fi
if lt "$ED_NOT" 20 && lt "$ED_A20" 20; then
  echo "  ※ 空ポーリングはここではどの方式でも事実上 0 だ(NOTIFY ${ED_NOT} / 適応型20 ${ED_A20})。"
  echo "     キューが常に満ちていて空振りの往復が生じる隙がない。**空ポーリングの差は①(低負荷)でしか見えない。**"
else
  echo "  ★ 適応型は空ポーリングを減らす(NOTIFY ${ED_NOT} → 適応型20 ${ED_A20})。"
  echo "     ペーシングのおかげで、起きたときには既に仕事が溜まっていて空振りの往復が消えるからだ。"
fi
# 「A → B → C と大きくなる」と書くには、実際に大きくならなければならない。2回食い違った:
#   40.3 → 137.8 → 117.8 (最後が小さい)  /  180 → 55 → 119 (NOTIFY が最も大きい)
# 2回目は代替の文(「ペーシングを置くと NOTIFY に比べて大きくなる」)まで間違っていたケースだ。
# そこで NOTIFY に比べて大きくなったかをまず確認し、そうでなければその事実をそのまま述べる。
RD_NOT=$(vrem notify); RD_A5=$(vrem adaptive:5); RD_A20=$(vrem adaptive:20)
if lt "$PD_NOT" "$PD_A5" && lt "$PD_A5" "$PD_A20"; then
  echo "  ★ 実際に変わるのは**一度にどれだけ溜めて持っていくか**だ —"
  echo "     バッチあたり項目が NOTIFY ${PD_NOT} → 適応型5ms ${PD_A5} → 適応型20ms ${PD_A20} と大きくなる。"
  echo "     同じ仕事を細かく分けて何度も行くか、まとめて数回行くかの違いだ。"
elif lt "$PD_NOT" "$PD_A5" || lt "$PD_NOT" "$PD_A20"; then
  echo "  ★ ペーシングを置くと一度により多く溜めて持っていく —"
  echo "     バッチあたり項目 NOTIFY ${PD_NOT} / 適応型5ms ${PD_A5} / 適応型20ms ${PD_A20}。"
  echo "     ただし 5ms と 20ms の大小はこの実行では単調ではない — 到着率が揺れると順序が入れ替わる。"
else
  echo "  ※ **この実行では NOTIFY の方がむしろ1バッチにより多く溜めた**"
  echo "     (NOTIFY ${PD_NOT} / 適応型5ms ${PD_A5} / 適応型20ms ${PD_A20})。"
  echo "     「溜めて持っていく」と読む前に**残量列を見よ**(NOTIFY ${RD_NOT} / 5ms ${RD_A5} / 20ms ${RD_A20}) —"
  echo "     バッチあたり項目が大きいのは、うまく溜めたという意味かもしれないし、後ろに積んでおいてまとめて"
  echo "     汲み出したという意味かもしれない。残量が大きい方なら後者だ。"
fi
if lt "$MD_A5" "$MD_D20" && lt "$TD_A5" "$TD_D20"; then
  echo "  ★ 適応型 5ms(${MD_A5}ms/${TD_A5})が固定ウィンドウ 20ms(${MD_D20}ms/${TD_D20})に両軸とも勝つ"
  echo "     — より短いパラメータで、より少なく叩きながら、より速く反映する。"
else
  echo "  ※ 適応型 5ms(${MD_A5}ms/${TD_A5})と固定ウィンドウ 20ms(${MD_D20}ms/${TD_D20})の間で"
  echo "     両軸とも勝つ方は今回の実行にはなかった。"
fi
echo

fi

if want 4; then
# ── ④ バースト消化: キュー深さのシグナルが発火する唯一の区間 ─────────────────
echo "── ④ バースト消化 · ワーカー停止中に2万件滞留 → 起動後の消化時間 (3回) ──"
declare -A BURST
trg notify
for MODE in adaptive qdepth; do
  T=""
  for i in 1 2 3; do
    sql "TRUNCATE denorm_queue; TRUNCATE denorm_stat;" >/dev/null 2>&1
    sql "UPDATE orders SET o_shippriority=(o_shippriority+1)%7 WHERE o_orderkey<=20000;" >/dev/null 2>&1
    python3 "$HERE/t9_worker.py" --mode $MODE --min-interval-ms 20 --depth-threshold 500 \
        --batch 2000 --secs 30 --stats /tmp/t9n_bw.txt >/dev/null 2>&1 & WP=$!
    s=$(date +%s%N)
    until [ "$(sql 'SELECT count(*) FROM denorm_queue')" -eq 0 ]; do sleep 0.05; done
    e=$(date +%s%N)
    kill $WP 2>/dev/null; wait $WP 2>/dev/null
    T="$T $(( (e-s)/1000000 ))"
  done
  BURST[$MODE]=$(med "$T")
  printf "  %-14s 消化: %s ms (中央 %s)\n" "$(lbl ${MODE}:20 2>/dev/null || echo $MODE)" "$T" "${BURST[$MODE]}"
done
BA="${BURST[adaptive]:-}"; BQ="${BURST[qdepth]:-}"
echo "  → 理論上はキュー深さがペーシング(20ms × バッチ 10回 ≈ 200ms)を節約するはずの区間だ。"
if lt "$BQ" "$BA"; then
  echo "     実測でもキュー深さの方が速かった — ${BQ} vs ${BA}ms (差 $((BA-BQ))ms)。"
  echo "     ただしこの差がペーシングの節約分と同じ大きさかは、この測定だけでは判別できない。"
else
  echo "     ところが実測はその逆だ — キュー深さ ${BQ}ms / 適応型 ${BA}ms。"
  echo "     節約するはずの 200ms が消化時間そのもの(${BA}~${BQ}ms)に埋もれて区別できない。"
  echo "     **理論上の利得が実測で見えないなら、見えない方が答えだ。**"
fi
echo

fi

if want 3; then
# ── ③ NOTIFY 自体の書き込みコスト ─────────────────────────────────────────
echo "── ③ NOTIFY はタダか · 飽和負荷 · ワーカーなし(書き込み経路のみ) (${ROUNDS}ラウンドの中央値) ──"
NOTPS=""; PLTPS=""
for r in $(seq 1 "$ROUNDS"); do
  for t in plain notify; do
    light_reset; trg $t
    v=$(PGBENCH -f "$(pg_stage /tmp/t9n_nat.sql)" \
          -c "$CLIENTS" -j 4 -T "$SECS" -n tpch 2>&1 | grep -oP 'tps = \K[0-9.]+' | head -1)
    [ "$t" = plain ] && PLTPS="$PLTPS ${v%%.*}" || NOTPS="$NOTPS ${v%%.*}"
  done
done
P=$(med "$PLTPS"); N=$(med "$NOTPS")
printf "  %-22s %10s tps  (範囲 %s)\n" "キュー INSERT のみ" "$P" "$(rng "$PLTPS")"
printf "  %-22s %10s tps  (範囲 %s)\n" "キュー INSERT + NOTIFY" "$N" "$(rng "$NOTPS")"
W3=$(awk -v a=$P -v b=$N 'BEGIN{printf "%.2f",a/b}')
printf "  %-22s %10s\n" "書き込み経路のコスト" "${W3}倍"
echo "  ※ payload を空にしておくと1トランザクションの同一通知が1つにまとめられるので、"
echo "     行単位トリガで3回呼んでも実際に送られる通知はトランザクションあたり1件だ。"
echo

echo "解釈:"
echo "  · 遅延の床を決めるのはバッチでもワーカー数でもなく**起こす間隔**だった。"
echo "    前の実習(t9-queue-tuning.sh ④)でバッチ 100/2000 が同じく 57~59ms と出た理由がこれだ。"
echo "    バッチを20倍変えても動かなかった値が、sleep を 200→1ms に変えるとそのまま追従して動いた。"
echo "  · これらの実習を合わせると、遅延ウィンドウの支配要因が区間ごとに分かれる:"
echo "      - 追いつく区間(健全)  → **起こす間隔**が支配。バッチ・ワーカーはほぼ無関係"
echo "      - 滞留区間(不健全)    → **処理容量**が支配 (t9-queue-tuning.sh ⑤)"
echo "    つまり2つのハンドルは競合関係ではなく、**別々の区間のハンドル**だ。"
if [ -n "${LO_D20:-}" ] && [ -n "${MD_D20:-}" ]; then
  if lt "$LO_NOT" "$LO_D20" && lt "$MD_D20" "$MD_NOT"; then
    echo "  · 固定ウィンドウは負荷区間ごとに答えが分かれる — 閑散時は損(①: 固定ウィンドウ ${LO_D20} vs NOTIFY ${LO_NOT}ms)、"
    echo "    忙しいときは得(②: ${MD_D20} vs ${MD_NOT}ms)。だから**1つの値で両方の区間をまかなえない。**"
    echo "    負荷が上下するシステムでは、どの値を選んでも片方の区間で誤った値になる。"
  else
    echo "  · 固定ウィンドウは今回の実行で**両方の区間とも NOTIFY より損だった**"
    echo "    (①: ${LO_D20} vs ${LO_NOT}ms / ②: ${MD_D20} vs ${MD_NOT}ms)."
    echo "    「忙しければ固定ウィンドウが得」はこのマシン・この負荷範囲では再現しなかった —"
    echo "    そのためにはコミット率がウィンドウ周期を超える必要があるが、ここではそこまで行かなかった(⑤の達成tps を見よ)。"
  fi
fi
echo "  · 適応型はそのジレンマをなくす。待ち時間を**計算する**ので、閑散時はほとんど待たず"
echo "    (低負荷で固定ウィンドウに両軸とも勝つ)、忙しくなると自動的に溜める"
echo "    (高負荷で空ポーリングが 0 に収束する)。パラメータの意味もより正直だ —"
echo "    「どれだけ待つか」ではなく**「毎秒何回まで DB を叩くか」**だ。"
echo "  · ただし適応型もタダではない。負荷が高いとペーシングがそのまま遅延になる —"
if [ -n "${LO_A5:-}" ] && [ -n "${MD_A5:-}" ]; then
  echo "    ①→② で適応型 5ms の遅延が ${LO_A5}→${MD_A5}ms、20ms が ${LO_A20}→${MD_A20}ms に上がる。"
fi
echo "    だから値は**許容遅延**を見て決めるべきだ。"
if near "${MD_Q20:-}" "${MD_A20:-}"; then
  echo "  · **キュー深さのシグナルは測ったどの区間でも利得がなかった。**"
  echo "      - 通常区間: ペーシング間隔(5~20ms)の間に溜まる項目が閾値(500)にはるかに届かず"
  echo "        シグナルが発火しない — 適応型と数値が事実上同じだ(②: ${MD_Q20} vs ${MD_A20}ms)"
else
  echo "  · キュー深さのシグナルは②で適応型と値が分かれた(${MD_Q20} vs ${MD_A20}ms)。"
  echo "      - 閾値(500)が実際に発火したかを、バッチあたり項目の列で確認せよ"
  echo "        (${PD_Q20:-?} vs ${PD_A20:-?}) — 近ければ発火していない"
fi
echo "      - バースト消化(④): 発火するが、節約分が消化時間に埋もれる(④の2つの値を見よ)"
echo "    「ペーシングがそのまま遅延」を深さシグナルで避けるには、閾値をペーシングあたりの到着量(~4件)まで"
echo "    下げる必要があるが、それは NOTIFY に戻ることだ。**合流は待つことそのものだ —**"
echo "    **待つことを飛ばせば合流も一緒に消える。** シグナルを増やすのではなく、許容遅延で"
echo "    ペーシング値を決めるのが正しい。"
echo "  · 負荷が高いと「ウィンドウを置いて溜めること」と「定期的に走査すること」が同じ動作に収束する —"
echo "    ウィンドウが満ちる前に既に仕事が溜まっていれば、ウィンドウはただの周期になるからだ。"
echo "    (②の表にポーリング 20ms の列はない。直接比べるには MODES に poll:20 を入れる必要がある —"
echo "     **ない列を根拠に挙げた文が長く残っていた。**)"
echo "  · だから NOTIFY はスループット対策ではなく**応答性対策**であり、しかもスループットを削る。"
echo "    書き込み経路に ${W3:-?}倍が乗るので(③)、滞留が問題の状況で付けるとかえって悪化する。"
echo "  → 実務の組み合わせ: NOTIFY で起こしつつ、**タイムアウトポーリングを安全装置として一緒に**置く。"
echo "     NOTIFY は保存されない — ワーカーが死んでいる間に発行された通知は消える。"
echo "     通知だけを信じると、再起動直後に残ったキューを永遠に拾えない。キューテーブルが真実で"
echo "     通知はヒントにすぎないという原則(このスクリプトのワーカーもそう書かれている)を守る必要がある。"
echo
fi

# ── ⑤ NOTIFY がポーリングより悪くなる境界の書き込み率 ─────────────────────────
if want 5; then
echo "── ⑤ NOTIFY 退化の境界はどこか · 書き込み率を走査する (1ラウンド) ──"
echo
# 前の節の結論を引き継いで「②は NOTIFY の往復が一番多いと言った」と書いていた。
# ところが②で往復最大が固定ウィンドウ 20ms と出る実行がある — **前の節が実際に
# 何を出力したかを受け取って**述べる。引き継いだ前提は黙って間違う。
if [ -n "${TD_NOT:-}" ]; then
  echo "  ①(-R 50)で NOTIFY の往復は ${TO_NOT:-?}、②(-R 800)では ${TD_NOT} だった。"
  echo "  コミットが増えると NOTIFY の往復も一緒に増える。**どこでポーリングを上回るか**を探す。"
else
  echo "  NOTIFY の往復はコミット数に追従する。**どこでポーリングを上回るか**を探す。"
fi
echo "  比較相手はポーリング 1ms だ — 遅延の床が最も低い、つまり最も攻撃的なポーリングだ。"
echo "  適応型 5ms も一緒に置く(②でその退化を直した方式)。"
echo
# **この節だけを単独で回せる必要があるので、準備を自分で行う。**
# ①がやっていた trg/full_refill に頼ると、ONLY=5 で回したときに enqueue トリガがまったくなく
# キューが満たされずワーカーが何もできない — それなのに出力は「往復 21、遅延 0」なので
# **故障ではなく結果のように見える。** 実際に最初はそう出た。
trg notify; full_refill
# **繰り返し実行が積み上げた膨張を取り除く。** この実習は lineitem に行を入れては消すことを
# 数万回繰り返すので、何度も回すと drain がだんだん遅くなり、低い書き込み率でも残量が付く。
# すると⑤の絶対値が回ごとに変わる — 測定ではなく累積状態を測ることになる。
sql "VACUUM (ANALYZE) lineitem_denorm" >/dev/null 2>&1
sql "VACUUM (ANALYZE) denorm_queue" >/dev/null 2>&1
sql "VACUUM (ANALYZE) lineitem" >/dev/null 2>&1
NTRG=$(sql "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't_enq%'")
if [ "${NTRG:-0}" -lt 3 ]; then
  echo "  [中断] enqueue トリガが ${NTRG}個しかない(3個でなければならない)。キューが満たされない。"
  exit 1
fi
# 目標 rate を実際に達成したかも一緒に出力する — マシンが追いつかなければ「-R 3200」が実は
# -R 900 で、そこで見つけた境界はその rate の境界ではない。
printf "  %-8s %8s | %-22s | %-22s | %-22s %s\n" "目標" "達成tps" "NOTIFY (遅延ms/往復)" "ポーリング1ms (遅延ms/往復)" "適応型5ms (遅延ms/往復)" "残量"
printf "  %s\n" "------------------------------------------------------------------------------------------------------------"
CROSS=""; FLIP=""; BACK=0; ABOVE=0; Q5MAX=0   # set -u 対策 — ループ内で初めて使うと死ぬ
for R in 50 100 200 400 800 1600 3200; do
  N=$(run_case notify   "$R" /tmp/t9n_nat.sql)
  P=$(run_case poll:1   "$R" /tmp/t9n_nat.sql)
  A=$(run_case adaptive:5 "$R" /tmp/t9n_nat.sql)
  NL=$(echo "$N"|awk '{print $2}'); NT=$(echo "$N"|awk '{print $8}')
  PL=$(echo "$P"|awk '{print $2}'); PT=$(echo "$P"|awk '{print $8}')
  AL=$(echo "$A"|awk '{print $2}'); AT=$(echo "$A"|awk '{print $8}')
  # 処理した項目が 0 ならキューが満たされていない — その行は結果ではなく故障だ。
  NAPP=$(echo "$N"|awk '{print $6}')
  if [ "${NAPP:-0}" -lt 1 ]; then
    printf "  %-8s | %s\n" "-R $R" "[測定失敗] ワーカーが処理した項目が 0 だ — キューが満たされていない。"
    continue
  fi
  # ⑥が「⑤までは残量が 0 だった」と断定していた箇所の根拠。実際に -R 800 で
  # 残量 813 が付く実行が出た — 前の節の事実を引き継がず、測って渡す。
  QN=$(echo "$N"|awk '{print $7}'); [ "${QN:-0}" -gt "${Q5MAX:-0}" ] && Q5MAX="$QN"
  # 2つの値が 5% 以内なら「互角」とみなす。回ごとに順序が入れ替わる地点を「逆転した」と書くのは
  # ノイズを発見と読むことだ — 実際に2回回して、1回は逆転し1回は逆転しなかった。
  MARK=""
  if [ -z "$CROSS" ] && awk -v a="${NT:-0}" -v b="${PT:-0}" 'BEGIN{exit !(a > b*0.95)}'; then
    CROSS="$R"
    awk -v a="${NT:-0}" -v b="${PT:-0}" 'BEGIN{exit !(a > b*1.05)}' \
      && { MARK="  ← NOTIFY の方が多くなる"; FLIP="$R"; } || MARK="  ← 互角になる地点"
  fi
  # **境界は「1行」ではなく「その上でも維持されるか」だ。** 以前は1行だけを見て
  # 「-R 400 で退化した」と断定したが、その上の3行で NOTIFY の往復が再び少なかった。
  # 1行だけの交差はノイズだ。そこで交差以降に戻った行を数える。
  if [ -n "$CROSS" ] && [ "$R" != "$CROSS" ] \
     && awk -v a="${NT:-0}" -v b="${PT:-0}" 'BEGIN{exit !(a < b*0.95)}'; then
    BACK=$((BACK+1))
  fi
  [ -n "$CROSS" ] && [ "$R" != "$CROSS" ] && ABOVE=$((ABOVE+1))
  # 残量(負荷終了直後にキューに残った項目) = ワーカーが追いついていたか。0 でなければ滞留区間だ。
  printf "  %-8s %8s | %9s / %-10s | %9s / %-10s | %9s / %-10s %6s%s\n" \
    "-R $R" "$(echo "$N"|awk '{print $1}')" "$NL" "$NT" "$PL" "$PT" "$AL" "$AT" \
    "$(echo "$N"|awk '{print $7}')" "$MARK"
done
echo
if [ -n "$CROSS" ] && [ -n "$FLIP" ] && [ "$BACK" -eq 0 ]; then
  echo "  → **境界は -R ${CROSS} 付近だ。** それより下では NOTIFY の往復の方が少ない。"
  echo "    それより上ではトランザクションごとに通知が送られ、**NOTIFY が 1ms ポーリングよりも頻繁に起き、**"
  echo "    **その状態が上の ${ABOVE}行で維持される** — 通知ベースが「最も攻撃的なポーリングよりも"
  echo "    忙しいポーリング」に退化したのだ。"
elif [ -n "$CROSS" ]; then
  # 交差が1行だけ現れ、上の方で戻る場合。これを「境界」と書くのは
  # ノイズを発見と読むことだ — 実際に表が「互角」と出力している間に
  # 文だけが「退化した地点だ」と断定していたバグがあった。
  echo "  → **境界に届かなかった。** -R ${CROSS} で一度互角になるが、"
  echo "    その上の ${ABOVE}行のうち ${BACK}行で NOTIFY の往復が再び少なくなる。"
  [ -z "$FLIP" ] && echo "    5% を超える逆転はどの行にもなかった。"
  echo "    **1行だけの交差は境界ではない。** 境界ならその上でも維持されなければならない。"
  echo "    達成tps 列を見よ — 目標 rate に追いついていないなら、さらに上げても無駄だ。"
else
  echo "  → この区間では逆転しなかった。**達成tps 列を見よ** — 目標 rate に追いついていないなら"
  echo "    さらに上げても無駄だ。そのマシンでは NOTIFY が 1ms ポーリングを上回るほどコミットできないのであり、"
  echo "    それ自体が答えだ: **このマシンのワークロード範囲内では NOTIFY の方が常に往復が少ない。**"
fi
echo
echo "  境界の正体は単純だ。ポーリングの往復は**時間**が決め(毎秒1000回、負荷と無関係)、"
echo "  NOTIFY の往復は**トランザクション数**が決める。だからコミット速度がポーリング周期を上回る"
echo "  瞬間に逆転する。つまり**境界は設定ではなくワークロードが決め、マシンが速くなると前倒しになる。**"
echo "  適応型の列がほぼ平らなら、その方式がこの境界そのものをなくすということだ(②の結論)。"
echo
echo "  **予測と合うか確認せよ。** 理論上の境界は「毎秒のコミット数 = ポーリングの毎秒往復数」だ。"
echo "  ポーリング 1ms の往復列を測定時間で割るとその値が出る(間隔が 1ms だからといって毎秒1000回に"
echo "  なるわけではない — 往復自体に時間がかかる)。達成tps がその値を上回る行で"
echo "  逆転すれば予測が当たったということだ。つまり**境界はポーリング間隔ではなく、ポーリングの実際の往復率が決める。**"
echo
echo "  高い書き込み率で NOTIFY の往復が再び**減る**ことも見よ。逆説ではない —"
echo "  コミットが速くなると、1回起きる間に通知が複数溜まって自然にまとめられる。"
echo "  **残量列が 0 ならワーカーはまだ追いついている** — 滞留ではなく合流だ。"
echo "  残量が付く区間(滞留)は性質が違い、⑥で別に作る。"
echo
fi

# ── ⑥ 滞留区間 — 起こし方は意味を失うか ────────────────────────
if want 6; then
echo "── ⑥ 滞留区間 · 大口顧客への偏りでワーカーが追いつけないようにする (1ラウンド) ──"
echo
if [ "${Q5MAX:-0}" -eq 0 ]; then
  echo "  ⑤までは残量が 0 だった。ワーカーがずっと追いついていたということで、その区間では"
  echo "  「いつ起きるか」が遅延を支配する。**ワーカーが追いつけなければその結論が覆るか**を見る。"
else
  echo "  ⑤で既に残量が最大 ${Q5MAX} まで付いた — このマシンでは書き込み率だけでも"
  echo "  ワーカーが遅れ始めるということだ。ここでは**項目1つを高価に**して"
  echo "  確実な滞留を作り、その区間で結論が覆るかを見る。"
fi
echo
echo "  滞留は書き込み率を上げるだけでは作れない — このマシンの pgbench が出せる速度では"
echo "  ワーカーに確実には勝てない(⑤の残量最大 ${Q5MAX:-?})。**項目1つを高価に**する:"
echo "  注文を1人の顧客に集めておくと、その顧客の区分変更1件が denorm 数万行の更新になる。"
echo
BIG="${BIG:-5000}"
# 前の節が入れておいた実験用 lineitem を先に消す。さもないと繰り返し実行のたびに顧客1の
# 派生行数(=項目あたりのコスト)が膨らみ、**絶対値が回ごとに変わる。**
sql "DELETE FROM lineitem WHERE l_linenumber >= 90;
     DELETE FROM lineitem_denorm WHERE l_linenumber >= 90;" >/dev/null 2>&1
sql "VACUUM (ANALYZE) lineitem_denorm" >/dev/null 2>&1
sql "UPDATE orders SET o_custkey=1 WHERE o_orderkey<=$BIG;" >/dev/null 2>&1
full_refill; trg notify
FAN=$(sql "SELECT count(*) FROM lineitem_denorm d JOIN orders o ON d.l_orderkey=o.o_orderkey
            WHERE o.o_custkey=1")
echo "  顧客1 に注文 ${BIG}件 → 区分変更1件あたり派生 ${FAN}行を更新"
echo
# **交互に測定する。** ⑥を最初に作ったときは3方式を固定順序で1回ずつ測り、
# 常に先頭にいた NOTIFY が遅延 123~135ms でひとりだけ悪く見えた。3ラウンド交互で測り直すと
# 45~57ms で**区別できない** — 順序が作った値だった(§T-0 原則 6、このラボが既に一度経験したミス)。
printf "  %s\n" "  起こし方          達成tps  遅延中央  最大遅延      往復      残量 | custバッチ  cust合計ms"
printf "  %s\n" "  -------------------------------------------------------------------------------------"
declare -A B_T B_L B_M B_R B_Q B_CB B_CM B_TOT
MODES6=("notify" "poll:20" "adaptive:5")
for m in "${MODES6[@]}"; do B_L[$m]=""; done
for r in $(seq 1 "$ROUNDS"); do
  for m in "${MODES6[@]}"; do
    R=$(run_case "$m" 400 /tmp/t9n_skew.sql)
    # denorm_stat は run_case の開始時にしか空にしないので、終了直後にそのまま読める。
    # **ワーカーに触れずに**「高価なバッチが何回あったか / そこに何 ms 使ったか」を得る。
    G=$(sql "WITH g AS (SELECT cust_items, EXTRACT(epoch FROM t - lag(t) OVER (ORDER BY t))*1000 AS gap
                          FROM denorm_stat)
             SELECT count(*) FILTER (WHERE cust_items>0) || '|' ||
                    coalesce(round(sum(gap) FILTER (WHERE cust_items>0))::text,'-') || '|' ||
                    coalesce(round(sum(gap))::text,'-') FROM g")
    B_L[$m]="${B_L[$m]} $(echo "$R"|awk '{print $2}')"
    B_T[$m]="$(echo "$R"|awk '{print $1}')"; B_M[$m]="$(echo "$R"|awk '{print $3}')"
    B_R[$m]="$(echo "$R"|awk '{print $8}')"; B_Q[$m]="$(echo "$R"|awk '{print $7}')"
    B_CB[$m]="${G%%|*}"; B_CM[$m]="$(echo "$G"|cut -d'|' -f2)"; B_TOT[$m]="${G##*|}"
  done
done
for m in "${MODES6[@]}"; do
  printf "  %s%9s %9s %9s %9s %9s | %8s %9s\n" "$(printf '%-16s' "$(lbl $m)")" \
    "${B_T[$m]}" "$(med "${B_L[$m]}")" "${B_M[$m]}" "${B_R[$m]}" "${B_Q[$m]}" "${B_CB[$m]}" "${B_CM[$m]}"
done
echo
echo "  (遅延中央は ${ROUNDS}ラウンドの中央値、残りは最終ラウンドの値だ。)"
echo
echo "  **メカニズム — 右の2列が答えだ。**"
PERC=$(awk -v a="${B_CM[adaptive:5]:-0}" -v b="${B_CB[adaptive:5]:-0}" 'BEGIN{ if(b>0) printf "%.0f", a/b; else printf "?" }')
echo "   このワークロードで高価な仕事はただ1つ、「顧客1の区分の伝播」UPDATE だ —"
echo "   派生 ${FAN}行を更新し、上の表から計算すると**1回あたり約 ${PERC}ms** だ(cust合計ms ÷ custバッチ)。"
echo "   drain は1バッチ内の同じ顧客を**DISTINCT でまとめ**、UPDATE を1回だけ行う。"
echo "   だから総コスト = **(cust 項目が入っていたバッチ数) × 1回あたりのコスト** であり、バッチ内にその顧客が"
echo "   1件あっても10件あっても値は同じだ。"
# 以前は「drain 時間の約 97%」と埋め込んでいた。その値はこの表のどこにもなかった —
# 別の実行で個別に計測した数字で、だから表と合っているか誰も確認できなかった。
# 今は同じ denorm_stat から全体の drain 時間も一緒に受け取り、**ここで計算する。**
SHARE=$(awk -v a="${B_CM[adaptive:5]:-0}" -v b="${B_TOT[adaptive:5]:-0}" \
        'BEGIN{ if(b+0>0) printf "%.0f", a*100/b; else printf "?" }')
echo "   その1文が drain 時間に占める割合は**${SHARE}%** だ"
echo "   (適応型5ms 基準で cust合計 ${B_CM[adaptive:5]:-?}ms / 全体 ${B_TOT[adaptive:5]:-?}ms)。"
echo "   claim / ord / line / depth をすべて合わせたものが残りだ。"
echo
# 「3方式の custバッチ・cust合計ms がほぼ同じだ」と埋め込んでいた。実測は 47/79/88 と
# 2887/4790/5629 — 1.9倍の差だ。総量が違う理由は**達成tps が違うから**であり、
# 方式が同じ仕事をしている証拠は総量ではなく**1回あたりのコスト**にある。
echo "   3方式の1回あたりのコストを並べて見ると(cust合計ms ÷ custバッチ):"
for m in "${MODES6[@]}"; do
  printf "     %-12s %s回 · %sms → 1回あたり %sms  (達成 %s tps)\n" "$(lbl $m)" \
    "${B_CB[$m]:-?}" "${B_CM[$m]:-?}" \
    "$(awk -v a="${B_CM[$m]:-0}" -v b="${B_CB[$m]:-0}" 'BEGIN{if(b>0)printf "%.0f",a/b;else printf "?"}')" \
    "${B_T[$m]:-?}"
done
PCHI=""; PCLO=""
for m in "${MODES6[@]}"; do
  pc=$(awk -v a="${B_CM[$m]:-0}" -v b="${B_CB[$m]:-0}" 'BEGIN{if(b>0)printf "%.0f",a/b;else print ""}')
  [ -z "$pc" ] && continue
  { [ -z "$PCHI" ] || lt "$PCHI" "$pc"; } && PCHI=$pc
  { [ -z "$PCLO" ] || lt "$pc" "$PCLO"; } && PCLO=$pc
done
if near "$PCHI" "$PCLO"; then
  echo "   **1回あたりのコストが方式と無関係に同じだ**(${PCLO}~${PCHI}ms) — つまり3方式が同じ仕事をしている。"
  echo "   総量(custバッチ・cust合計ms)が分かれるのは達成tps が分かれるからで、方式のせいではない。"
else
  echo "   1回あたりのコストが ${PCLO}~${PCHI}ms と $(rat "$PCHI" "$PCLO")倍開いた —"
  echo "   「3方式が同じ仕事をしている」をこの実行だけで言うには幅が広い。ラウンドを増やして見直せ。"
fi
# 飽和かどうかを言葉でごまかさない。測定時間に対して何%を高価な文に使ったかで判別する。
BUSY=$(awk -v a="${B_CM[adaptive:5]:-0}" -v s="${SECS:-0}" \
       'BEGIN{ if(s+0>0) printf "%.0f", a*100/(s*1000); else printf "?" }')
echo "   高価な文に使った時間は測定時間 ${SECS}秒の**${BUSY}%** だ。"
# 100% を超える値が出る。バグではない — 負荷が終わった後もワーカーが残ったキューを
# 空にし続けるので、drain 時間が pgbench の区間より長くなる。超えればそれ自体が飽和のシグナルだ。
awk -v b="${BUSY:-0}" 'BEGIN{exit !(b+0>100)}' && \
  echo "   (100% を超えるのは、負荷が終わった後も消化が続いたということだ — 飽和のシグナルだ。)"
# 残量が実際に付いたか — これが「滞留区間を作ったか」の唯一の証拠だ。
QMAX=0; for m in "${MODES6[@]}"; do [ "${B_Q[$m]:-0}" -gt "$QMAX" ] && QMAX="${B_Q[$m]}"; done
echo
if [ "$QMAX" -gt 100 ] || awk -v b="${BUSY:-0}" 'BEGIN{exit !(b+0>=80)}'; then
  echo "  → **滞留区間を作り出し、そこでは起こし方が意味を失う。**"
  echo "    ワーカーが飽和なら、残量は起こし方ではなく**高価な項目の到着率 × 項目あたりのコスト**が"
  echo "    決める。起こし方では手を出せない値だ。"
else
  echo "  → **注意: 今回の実行は滞留区間まで行かなかった。** 残量最大 ${QMAX}、ワーカー占有 ${BUSY}%。"
  echo "    項目1つを ${FAN}行分に高価にしたのに、ワーカーが追いついたということだ。"
  echo "    それでも**3方式の custバッチ・cust合計ms が同じだ**という事実はそのままだ —"
  echo "    高価な項目が支配し始めると起こし方の差が埋もれる、という方向は見える。"
  echo "    ただし「滞留区間で意味を失う」をこの実行で断定はするな。"
  echo "    断定するには、残量が溜まり続ける条件(顧客1の注文数をさらに増やすか -R を上げる)が必要だ。"
fi
echo
echo "  ※ この節は以前「NOTIFY が最悪だ」と一度逆に書かれ、誤りだと判明した。"
echo "    固定順序1回の測定が作った値で、${ROUNDS}ラウンド交互で消えた。"
echo "    **このラボが §T-0 に書いておいた原則を自ら破って生じた誤答だ。**"
echo
echo "  → 実務の規則: 遅れ始めたら**起こし方を変えるのは答えではない。**"
echo "    手を入れるべきは項目あたりのコスト(ファンアウトの大きい伝播を分割するか増分化)か、到着率だ。"
echo "    ①②(追いつく区間)で起こし方が遅延を支配していたのと正反対だ —"
echo "    **同じハンドルが区間によってすべてでもあり、何でもなくもある。**"
echo
# 復元 — 注文の所有者を元に戻し、**派生テーブルも作り直す。**
# 所有者だけ戻すと lineitem_denorm が偏った状態のまま残り、以降のすべての drain が
# 「違う値を探して直す」矯正作業を背負う。すると⑤を再度回したとき、低い書き込み率でも
# 残量が付き**⑤の結果が丸ごと変わる** — 実際にそのせいで⑤が一度めちゃくちゃに出た。
# 節の間に状態を漏らさないことは、ここではデータの復元だけでは不十分だ。
sql "UPDATE orders o SET o_custkey=b.o_custkey FROM orders_cust_bak b
      WHERE o.o_orderkey=b.o_orderkey AND o.o_custkey IS DISTINCT FROM b.o_custkey;" >/dev/null 2>&1
full_refill
LEFT=$(sql "SELECT count(*) FROM orders o JOIN orders_cust_bak b USING (o_orderkey)
             WHERE o.o_custkey IS DISTINCT FROM b.o_custkey")
DRIFT=$(sql "WITH truth AS (SELECT l.l_orderkey,l.l_linenumber,c.c_mktsegment,o.o_orderdate,o.o_shippriority
             FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                             JOIN customer c ON o.o_custkey=c.c_custkey)
             SELECT count(*) FROM truth t JOIN lineitem_denorm d
               ON d.l_orderkey=t.l_orderkey AND d.l_linenumber=t.l_linenumber
              WHERE (d.c_mktsegment,d.o_orderdate,d.o_shippriority)
                    IS DISTINCT FROM (t.c_mktsegment,t.o_orderdate,t.o_shippriority)")
echo "  復元した — 戻っていない注文 ${LEFT:-?} / 派生の不一致 ${DRIFT:-?}  (どちらも 0 でなければならない)"
echo
fi

# 自分で片付ける。**enqueue トリガを残すと lineitem のすべての書き込みに付いて次の実習を
# 黙って汚染する**(エラーがないので、次の人は自分が別のものを測っていると気づかない)。
# 実験が入れた lineitem 行(l_linenumber>=90)も一緒に消す — 残ると行数が変わる。
if [ "${KEEP:-0}" != "1" ]; then
  sql "DROP TRIGGER IF EXISTS t_enq_cust ON customer; DROP TRIGGER IF EXISTS t_enq_ord ON orders;
       DROP TRIGGER IF EXISTS t_enq_line ON lineitem;" >/dev/null 2>&1
  sql "DELETE FROM lineitem WHERE l_linenumber >= 90;
       DELETE FROM lineitem_denorm WHERE l_linenumber >= 90;" >/dev/null 2>&1
  sql "UPDATE orders o SET o_custkey=b.o_custkey FROM orders_cust_bak b
        WHERE o.o_orderkey=b.o_orderkey AND o.o_custkey IS DISTINCT FROM b.o_custkey;" >/dev/null 2>&1
  echo "後片付けした — 残った enqueue トリガ $(sql "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 't\_enq%'") /"
  echo "  実験 lineitem 行 $(sql "SELECT count(*) FROM lineitem WHERE l_linenumber>=90") /"
  echo "  注文所有者の不一致 $(sql "SELECT count(*) FROM orders o JOIN orders_cust_bak b USING (o_orderkey)
                                    WHERE o.o_custkey IS DISTINCT FROM b.o_custkey")   (すべて 0 でなければならない)"
else
  echo "KEEP=1 — トリガと派生テーブルを残す。"
fi
echo
echo "※ customer の c_mktsegment はワークロードが変える(復元対象ではない)。"
echo "   元の値が必要なら再ロードする:"
echo "  ./gradlew :tpch:bootRun --args=\"schema --db=postgres\""
echo "  ./gradlew :tpch:bootRun --args=\"load   --db=postgres\""
echo "  ./gradlew :tpch:bootRun --args=\"index  --db=postgres\""

# ここまで来たら本体の後片付けは終わっている — EXIT トラップが同じことを再度しないようにする。
LAB_DONE=1
