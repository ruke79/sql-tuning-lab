# 2003 오라일리 튜닝 명저 × SQL Tuning Lab 실습 매핑

Dan Tow 《SQL Tuning》과 Cary Millsap 《Optimizing Oracle Performance》의 장별 핵심 개념을
이 프로젝트(sql-tuning-lab)에서 **직접 실행 가능한 실습**으로 매핑한 문서다.

두 책은 Oracle 기준으로 쓰였지만 원리는 DBMS 독립적이다. 이 랩은 PostgreSQL / MySQL /
ClickHouse에서 같은 원리를 재현한다. 먼저 용어부터 환산한다.

## 0. Oracle 용어 → 실습 환경 대응표

| Oracle (책 용어) | PostgreSQL | MySQL | 실습 위치 |
|---|---|---|---|
| 실행계획 (EXPLAIN PLAN) | `EXPLAIN (ANALYZE, BUFFERS)` | `EXPLAIN FORMAT=TREE`, `EXPLAIN ANALYZE` | 모든 모듈 `--explain=true` |
| LIO (논리적 읽기, cr/cu) | `shared_blks_hit` (BUFFERS) | `Innodb_buffer_pool_read_requests` | pgbench/sysbench `monitor` |
| PIO (물리적 읽기, p) | `shared_blks_read` | `Innodb_buffer_pool_reads` | 〃 |
| 버퍼 캐시 / DB Cache | `shared_buffers` | `innodb_buffer_pool_size` | `docker/postgres/postgresql.conf`, `docker/mysql/my.cnf` |
| 확장 SQL 트레이스 (Event 10046) | `auto_explain`, `log_min_duration_statement`, `EXPLAIN (ANALYZE, BUFFERS)` | slow query log, `performance_schema.events_statements_*` | postgresql.conf/my.cnf에 이미 설정됨 |
| V$SQL (LIO 높은 커서 찾기) | `pg_stat_statements` | `performance_schema` / `sys.statement_analysis` | pgbench `monitor` |
| V$SESSION_WAIT (대기 이벤트) | `pg_stat_activity.wait_event` | `performance_schema.data_lock_waits` | pgbench/sysbench `monitor` |
| latch free | LWLock 대기 | mutex/latch (SHOW ENGINE INNODB STATUS) | 부하 중 `monitor` |
| SQL*Net message from client | 클라이언트-서버 왕복(JDBC round-trip) | 동일 | §M-11 배치 실습 |
| Array Processing | JDBC batch + `reWriteBatchedInserts` | JDBC batch + `rewriteBatchedStatements` | `DelimitedFileLoader` |
| REDO 로그 / log file sync | WAL / `synchronous_commit` | redo log / `innodb_flush_log_at_trx_commit` | pgbench·sysbench 실습 |
| DBMS_STATS / 히스토그램 | `ANALYZE`, `default_statistics_target` | `ANALYZE TABLE ... UPDATE HISTOGRAM` | §T-4 |
| 힌트 (/*+ ... */) | `enable_*`/`join_collapse_limit` 파라미터 | 옵티마이저 힌트 `/*+ JOIN_ORDER() */`, `STRAIGHT_JOIN` | §T-5 |

## 0-1. DB 접속 (세 가지 클라이언트)

각 실습의 SQL은 아래 클라이언트에서 직접 실행하거나,
쿼리 파일을 `queries/`에 추가해 `run` 명령으로 돌린다.

```bash
# PostgreSQL — tpch / tpcds / pgbench_lab
docker exec -it tuninglab-postgres psql -U tuner -d tpch
docker exec -it tuninglab-postgres psql -U tuner -d tpcds
docker exec -it tuninglab-postgres psql -U tuner -d pgbench_lab

# MySQL — tpch / tpcds / sysbench_lab
docker exec -it tuninglab-mysql mysql -u tuner -ptuner tpch
docker exec -it tuninglab-mysql mysql -u root  -proot  sysbench_lab   # 전역 변수 변경용

# ClickHouse — gharchive
docker exec -it tuninglab-clickhouse clickhouse-client \
  --user tuner --password tuner --database gharchive
```

한 줄만 실행할 때는 접속하지 않고 바로 던져도 된다:

```bash
docker exec tuninglab-postgres psql -U tuner -d tpch -c "SELECT count(*) FROM lineitem"
docker exec tuninglab-mysql mysql -u tuner -ptuner tpch -e "SELECT count(*) FROM lineitem"
docker exec tuninglab-clickhouse clickhouse-client --user tuner --password tuner \
  --query "SELECT count() FROM gharchive.github_events"
```

클라이언트별로 알아둘 것:

| | 실행시간 표시 | `--query`/`-c` 에 여러 문장 | 스크립트 파일 |
|---|---|---|---|
| psql | `\timing on` 필요 | `-c "a; b"` 가능 | `\i file.sql` |
| mysql | 기본 출력 | `-e "a; b"` 가능 | `source file.sql` |
| clickhouse-client | 기본 출력 | `--multiquery` 붙여야 함 | `--queries-file file.sql` |

> ClickHouse 접속 정보는 `docker/docker-compose.yml`의
> `CLICKHOUSE_USER` / `CLICKHOUSE_PASSWORD` 에서 오고,
> `gharchive` 데이터베이스는 `clickhouse-lab` 의 `schema` 명령이 만든다.
> 즉 `schema` 를 아직 실행하지 않았다면 `--database gharchive` 는 실패한다.
> 그때는 `--database` 를 빼고 접속한 뒤 `SHOW DATABASES` 로 확인한다.

## 0-2. ClickHouse 는 용어가 다르다

컬럼 저장 엔진이라 위 대응표가 그대로 적용되지 않는다. 별도로 정리한다.

| 개념 | PostgreSQL | ClickHouse |
|---|---|---|
| 실행계획 (추정) | `EXPLAIN` | `EXPLAIN indexes = 1` (granule pruning 표시) |
| 실행계획 (실측) | `EXPLAIN (ANALYZE, BUFFERS)` | `EXPLAIN PIPELINE` + `system.query_log` 조회 |
| 읽은 데이터량 | `Buffers: shared hit/read` | `system.query_log.read_rows`, `read_bytes` |
| 인덱스 | B-Tree (`CREATE INDEX`) | `ORDER BY` 절 = Primary Key (테이블 정의에 내장) |
| 통계 갱신 | `ANALYZE` | 불필요 (파트 메타데이터 사용) |
| 테이블 크기 | `pg_relation_size()` | `system.parts` (압축/비압축 모두 조회 가능) |

ClickHouse 에는 `EXPLAIN ANALYZE` 가 없다. 실측값은 실행 후 로그에서 꺼낸다:

```sql
-- 방금 실행한 쿼리들의 실측 비용 (clickhouse-client 에서)
SYSTEM FLUSH LOGS;
SELECT query_duration_ms, read_rows, formatReadableSize(read_bytes) AS read,
       formatReadableSize(memory_usage) AS mem, substring(query, 1, 60) AS q
FROM system.query_log
WHERE type = 'QueryFinish' AND event_time > now() - INTERVAL 10 MINUTE
ORDER BY event_time DESC LIMIT 10;
```

`read_rows` 가 ClickHouse 판 LIO 다. Primary Key 정렬이 잘 맞으면
전체 행수의 일부만 읽고 끝나며(granule pruning), 어긋나면 전부 읽는다 —
§T-2에서 본 "선택도 vs 실제로 읽는 양"의 컬럼 스토어 버전이다.

## 0-3. 공통 준비 (축소 스케일 기준)

```bash
./gradlew :tpch:bootRun --args="generate --sf=0.5"
./gradlew :tpch:bootRun --args="schema --db=postgres"
./gradlew :tpch:bootRun --args="load --db=postgres"
# 인덱스는 실습에 따라 index 명령으로 추가/삭제
```

## 0-4. 모듈별 명령어 대응 — 이 문서의 예시는 `:tpch` 기준이다

**PART 1(T-0~T-9)의 명령 예시는 대부분 `:tpch` 로 적혀 있다.** 원리는 모듈과 무관하지만
**명령을 그대로 복사하면 다른 모듈에서는 틀린다.** 아래 표로 환산해서 쓴다.

### 명령 동사는 같고, 인자가 다르다

`schema` / `load` / `analyze` / `vacuum` / `index` / `run` 은 `:tpch` 와 `:tpcds` 가 동일하다.
차이는 **데이터 생성 인자와 쿼리 이름**뿐이다.

| | `:tpch` | `:tpcds` |
|---|---|---|
| 데이터 생성 | `generate --sf=0.5` (스케일 팩터) | `generate --sales=1000000` (store_sales 행수) |
| 기본 데이터 경로 | `./data/tpch` (`.tbl`) | `./data/tpcds` (`.dat`) |
| 공식 생성기 | `scripts/tpch/gen-official-dbgen.sh` (dbgen) | `scripts/tpcds/gen-official-dsdgen.sh` (dsdgen) |
| 고속 적재 | `scripts/tpch/load-postgres-copy.sh` | `scripts/tpcds/load-postgres-copy.sh` |
| §T-2 선택도 스윕 | `scripts/tpch/t2-selectivity-sweep.sh` | `scripts/tpcds/t2-selectivity-sweep.sh` |
| §T-2 전환점 검증 | `scripts/tpch/t2-crossover-verify.sh` | `scripts/tpcds/t2-crossover-verify.sh` |
| §T-3·T-5 조인 방식 | `scripts/tpch/join-method-compare.sh` | `scripts/tpcds/join-method-compare.sh`<br>(같은 파일을 `MODULE=tpcds` 로 호출) |
| §T-4 인덱스 무력화 | (문서 내 SQL) | `scripts/tpcds/t4-index-defeat.sh` |
| §T-6 쿼리 다이어그램 | `scripts/tpch/t6-parallel-decision.sh`<br>(구동 테이블이 **병렬도**까지 정한다) | `scripts/tpcds/t6-query-diagram.sh` |
| §T-7 복잡한 SQL 함정 | (문서 내 SQL) | `scripts/tpcds/t7-complex-sql.sh` |
| §T-8 결합 인덱스 | `scripts/tpch/t8-combined-index.sh` | `scripts/tpcds/t8-combined-index.sh` |
| §T-9 사전 집계 | `scripts/tpch/t9-preaggregation.sh` | `scripts/tpcds/t9-preaggregation.sh` |
| §T-9 유지 전략<br>(트리거·큐·워커) | `scripts/tpch/t9-trigger-sync.sh` 외 6종 | (이식하지 않음 — 아래 참고) |
| §X-1 멀티테넌시 분리 (책 밖) | `scripts/tpch/mt-tenant-isolation.sh`<br>(테넌트 키가 팩트에 **없는** 경우)<br>`scripts/tpch/mt-tenant-isolation-mysql.sh`<br>(같은 질문, **MySQL/InnoDB**) | `scripts/tpcds/mt-tenant-isolation.sh`<br>(테넌트 키가 팩트에 **있는** 경우)<br>`scripts/tpcds/mt-tenant-isolation-mysql.sh`<br>(**PK 선두로 흩어짐을 없앨 수 있는가**) |
| 쿼리 이름 | `q01 q03 q05 q06 q09 q13 q18` | `q03_brand_by_year` `q07_demographics`<br>`q19_store_zip` `q67_window_rank` |
| DB 이름 | `tpch` | `tpcds` |

가장 자주 걸리는 것이 **쿼리 이름**이다. `--query=q03` 은 `:tpcds` 에 없다 —
`q03_brand_by_year` 로 써야 한다. 틀린 이름을 주면 사용 가능한 목록을 보여주고 멈춘다.

> **§T-9 유지 전략을 tpcds 로 이식하지 않은 이유.** `t9-trigger-sync` / `t9-concurrency` /
> `t9-lock-range` / `t9-change-queue` / `t9-queue-tuning` / `t9-notify-vs-poll` 이 재는 것은
> **비정규화 값을 어떻게 최신으로 유지하는가**이고, 그 답은 스키마 모양과 무관하다 —
> 트리거의 락 범위도, 큐의 멱등성도, 워커를 깨우는 방식도 tpch·tpcds 에서 같은 결과가 나온다.
> 스키마가 결과를 바꾸는 것은 **팬아웃의 크기**뿐이고, 그것은
> `scripts/tpcds/t9-preaggregation.sh` 의 "대가 ②" 절에서 잰다.
> 같은 실험을 두 스키마에 복제하면 유지 대상만 늘고 새로 알게 되는 것이 없다.

```
이런 쿼리가 없다: 'q03'
사용 가능: q03_brand_by_year, q07_demographics, q19_store_zip, q67_window_rank
```

> 예전에는 이 경우 **오류 없이 조용히 끝났다** — `SUMMARY (POSTGRES, 0 queries)` 만 INFO 로
> 찍혀서, 돌지도 않은 것을 돌았다고 착각하기 쉬웠다. 이 문서를 쓰면서 발견해 고쳤다.

```bash
# 같은 실습을 tpcds 로 옮길 때
./gradlew :tpch:bootRun  --args="run --db=postgres --query=q03 --explain=true"
./gradlew :tpcds:bootRun --args="run --db=postgres --query=q03_brand_by_year --explain=true"
```

### 어느 실습이 어느 모듈을 쓰는가

| 절 | 기본 모듈 | 다른 모듈로 옮길 수 있나 |
|---|---|---|
| §T-0 측정 위생 | 모듈 무관 | 원칙이므로 전부 적용된다 |
| §T-1 ~ §T-5 | `:tpch` | **`:tpcds` 로 그대로 가능**(위 표로 환산). 스타 스키마라 조인 순서·드라이빙 테이블 관찰에는 오히려 낫다 |
| §T-6 쿼리 다이어그램 | `:tpcds` | TPC-DS 스타 조인이 주제라 tpch 로는 의미가 약하다 |
| §T-7 ~ §T-9 | `:tpch` | `:tpcds` 가능. 단 §T-8·§T-9 의 실측 수치는 tpch `lineitem` 기준이다 |
| §M-1 ~ §M-3, §M-8 ~ §M-11 | `:tpch` | 대부분 모듈 무관(트레이스·LIO·배치 원리) |
| §M-4 ~ §M-7 | `:pgbench-lab` / `:sysbench-lab` | OLTP 부하가 주제라 tpch/tpcds 로는 대체 불가 |

**실측 수치는 옮겨지지 않는다.** 이 문서의 표에 적힌 ms·buffers 값은 전부
tpch SF=0.5(lineitem 300만 행) 기준이다. 다른 모듈·다른 스케일에서는 숫자가 달라지는 것이
정상이며, 비교해야 할 것은 절대값이 아니라 **경향**(어느 쪽이 빨라졌는가, 계획이 어떻게 바뀌었는가)이다.

### 명령 체계가 아예 다른 모듈

`:pgbench-lab` / `:sysbench-lab` / `:clickhouse-lab` 은 `schema→load→index` 구조가 아니다.
위 표로 환산되지 않으므로 각 모듈의 명령을 따로 쓴다(인자 없이 실행하면 사용법이 나온다).

| 모듈 | 명령 |
|---|---|
| `:pgbench-lab` | `init --scale=10` · `run --clients=8 --seconds=30` · `monitor` · `reset-stats` |
| `:sysbench-lab` | `prepare --tables=4 --table-size=100000` · `run --threads=8 --seconds=30 [--hot=true]` · `monitor` |
| `:clickhouse-lab` | `schema` · `load --from=... --to=... --hours=0-23` · `run [--query=...]` · `experiment --name=compression\|mv\|orderby` · `compare-compression` |

---

# PART 1. Dan Tow 《SQL Tuning》

## T-0 | 측정 위생 — 이걸 먼저 읽지 않으면 나머지 실습이 다 헛돈다

두 책 모두 "측정한 것만 믿어라"라고 말하지만, 2003년에는 없던 함정이 지금은 몇 개 더 있다.
아래 네 가지를 지키지 않으면 **원인을 잘못 짚게 된다**.

**① 한 번에 한 변수만 바꾼다.**
`index` 명령은 인덱스 생성과 통계 갱신(`ANALYZE`)을 **함께** 수행한다.
따라서 "index 전 → index 후"만 비교하면 개선이 인덱스 덕인지 통계 덕인지 알 수 없다.
통계 효과를 분리하려면 `analyze` 명령으로 통계만 먼저 갱신하고 한 번 측정한다.

**② EXPLAIN ANALYZE 한 번의 숫자를 성능 지표로 쓰지 않는다.**
`run` 명령은 새 커넥션을 열고 EXPLAIN을 먼저 수행하므로, 그 실행은 **세션 최초 실행**이다.
PostgreSQL의 JIT은 세션에서 처음 켜질 때 LLVM 비트코드 로딩 때문에 유독 비싸다.
성능 비교는 반복 측정한 `run`의 min/avg 값으로 하고, EXPLAIN 출력은 *계획의 모양*을 보는 데 쓴다.

**③ JIT이 결과를 지배하고 있는지 확인한다.**
EXPLAIN 출력 맨 아래 `JIT:` 블록의 `Timing ... Total`을 `Execution Time`과 비교한다.
Total이 실행 시간의 상당 부분이면, 측정하고 있는 것은 쿼리가 아니라 컴파일러다.
PostgreSQL은 추정 비용이 `jit_above_cost`(기본 100,000)를 넘으면 JIT을 켜고,
`jit_inline_above_cost` / `jit_optimize_above_cost`(각 500,000)를 넘으면 인라이닝·최적화까지 켠다.
**통계가 나쁘면 비용이 부풀려지고, 부풀려진 비용이 불필요한 JIT을 유발한다**는 연쇄에 주의한다.

**④ 캐시 상태를 의식한다.**
`run`의 기본 `--warmup=1`은 버퍼를 데운 뒤 측정한다(warm 측정).
cold 측정을 원하면 `--warmup=0`으로 두고, 필요하면 재시작한다.
EXPLAIN의 `Buffers: shared hit=... read=...`에서 read가 0이면 전부 메모리에서 처리된 것이다.

**⑤ VACUUM 여부가 계획을 바꾼다.**
갓 적재한 테이블은 visibility map 이 비어 있어 Index Only Scan 이 불리하게 평가된다.
그래서 **적재 직후와 운영 중인 테이블은 같은 쿼리에도 다른 계획**을 낸다(§T-4에 실측 사례).
어느 상태에서 측정하고 있는지 항상 알고 있어야 하며, 필요하면 명시적으로 맞춘다:

```sql
SELECT relallvisible, relpages FROM pg_class WHERE relname = 'orders';
```

```bash
./gradlew :tpch:bootRun --args="vacuum --db=postgres"   # VACUUM ANALYZE (통계 + visibility map)
./gradlew :tpch:bootRun --args="analyze --db=postgres"  # 통계만 (visibility map 은 건드리지 않음)
```

**⑥ 측정 전제를 만드는 단계가 그 전제를 깨뜨리지 않는지 본다.**
"통계 없는 상태"처럼 **무언가가 없는 상태**를 재려면, 그것을 만들지 않는 경로로 준비해야 한다.
여기서 실제로 두 군데가 걸린다.

- **적재 스크립트가 스스로 ANALYZE 를 돈다.** COPY 적재 스크립트는 기본적으로 마지막에
  `ANALYZE` 를 수행한다 — 운영에서는 옳지만 §T-1 지점 A 에서는 **정확히 그것이 없어야 한다.**
  그래서 `--no-analyze` 플래그를 두었다. 기본값은 그대로 ANALYZE 다 (§T-2 이후 대부분의
  실습은 통계가 있어야 하므로, 흔한 쪽을 기본값으로 둔다).
- **autovacuum 이 조용히 통계를 만든다.** 기본값은 `autovacuum_analyze_threshold=50`,
  `analyze_scale_factor=0.1`, `naptime=60s` 다. 대량 적재 직후 임계치는 즉시 넘으므로
  **길어야 1분 뒤 자동 ANALYZE 가 걸린다.** 적재하고 잠시 자리를 비우면 A 는 이미 B 가 되어 있다.
  지점 A 가 유독 재현되지 않는다면 대개 이것이 원인이다.

`--no-analyze` 는 **둘을 같이** 처리한다. ANALYZE 만 건너뛰고 autovacuum 을 두면
1 분 뒤 통계가 생겨 플래그가 약속을 어기기 때문이다.

```bash
scripts/tpch/load-postgres-copy.sh ./data/tpch --no-analyze   # ANALYZE 생략 + autovacuum off
# ... 지점 A 측정 ...
scripts/tpch/load-postgres-copy.sh --restore-autovacuum        # 끝나면 반드시 원복
```

원복을 잊으면 원칙 ⑤(VACUUM 이 계획을 바꾸는 문제)가 대신 생긴다.

**실측 확인** (PostgreSQL 16.13, 기본 설정, 20만 행 적재)

| | 통계 컬럼 수 | `reltuples` | `last_autoanalyze` |
|---|---|---|---|
| 적재 직후 | 0 | -1 (모름) | (없음) |
| 70초 뒤 | **2** | **200,000** | **기록됨** |
| `autovacuum_enabled=off` 로 적재 후 90초 뒤 | 0 | -1 | (없음) |

가만히 둔 것뿐인데 1분 만에 통계가 생겼다. 끄면 안 생긴다 — 해법도 같이 확인했다.

일반화하면 이렇다 — **"없음"을 측정하는 실험은 "있음"을 측정하는 실험보다 깨지기 쉽다.**
있는 것은 유지되지만, 없는 것은 시스템이 알아서 채워 넣기 때문이다.

**⑦ `buffers` 를 정규식으로 긁을 때, 값이 0인 항목은 EXPLAIN 출력에서 생략된다는 것을 안다.**
테이블이 `shared_buffers` 보다 훨씬 크면 최상위 노드가 `Buffers: shared read=739268`처럼
**`hit=` 없이** 찍힌다. `grep -oE 'shared hit=[0-9]+...'` 식으로 `hit=`을 전제한 정규식은
이 줄을 건너뛰어 더 **깊은 노드**의 작은 값(예: Bitmap Index Scan의 `hit=113`)을 집어 온다
— 에러 없이 조용히 틀린, 그럴듯하게 작은 숫자가 나온다. SF 가 작아 데이터가 대부분
캐시에 있을 때는 `hit=`이 항상 찍혀 안 드러나고, 규모를 키워 테이블이 캐시를 벗어난
뒤에야 드러난다. **시간과 buffers 가 같은 방향으로 안 움직이면 그 열을 의심한다** — 첫 `Buffers: shared` 줄을 잡고 hit/read 를 각각 0 기본값으로 읽도록 짠다.

## T-1 | 1장 개요 — "튜닝의 본질은 최적 실행계획 찾기"

책의 3단계(①현재 계획 확인 → ②계획 변경 → ③최선의 계획 판단)를 기본 루프로 삼되,
T-0 ①에 따라 **변수를 하나씩** 바꿔 네 지점에서 측정한다.

```bash
# ── 지점 A: 적재 직후 (인덱스 없음, 통계 없음) ──────────────────
./gradlew :tpch:bootRun --args="run --db=postgres --query=q03 --explain=true"

# ── 지점 B: 통계만 갱신 (인덱스는 아직 없음) ────────────────────
./gradlew :tpch:bootRun --args="analyze --db=postgres"
./gradlew :tpch:bootRun --args="run --db=postgres --query=q03 --explain=true"

# ── 지점 C: 인덱스 추가 ────────────────────────────────────────
./gradlew :tpch:bootRun --args="index --db=postgres"
./gradlew :tpch:bootRun --args="run --db=postgres --query=q03 --explain=true"
```

> **지점 A 를 실제로 재려면 두 가지를 먼저 막아야 한다**(§T-0 ⑥).
> ⓐ 적재 후 `ANALYZE` 가 돌지 않아야 하고, ⓑ autovacuum 도 꺼져 있어야 한다.
> COPY 스크립트의 `--no-analyze` 가 둘을 함께 처리한다(끝나면 `--restore-autovacuum`).
> JDBC `load` 로 넣는 경우에도 ⓑ 는 따로 챙겨야 한다.
>
> A 는 "느린 상태"가 아니라 **"통계가 없는 상태"** 를 재는 지점이다.
> 통계가 생긴 뒤에 잰 A 는 B 를 두 번 잰 것이고, 그러면 이 실습의 결론
> (통계 기여 85% / 인덱스 15%)이 통째로 사라진다.

지점 D(JIT 영향 분리)는 psql에서 세션 변수로 확인한다.
psql 접속은 `docker exec -it tuninglab-postgres psql -U tuner -d tpch`:

> **아래 SQL 과 접속은 `:tpch` 전용이다.** DB 이름도 쿼리도 TPC-H 것이므로 tpcds 에서는
> 그대로 안 돌아간다. 게다가 tpcds 에서는 **JIT 이 애초에 안 켜져서** 이 절차로는 아무것도
> 관찰되지 않는다 — tpcds 판 절차는 이 절 끝의 "지점 D 를 `:tpcds` 에서 보려면" 참조.

```sql
\timing on

-- 먼저 기본 상태로 실행 → 출력 맨 아래 JIT: 블록의 Total 을 확인
EXPLAIN (ANALYZE, BUFFERS)
SELECT l_orderkey, sum(l_extendedprice * (1 - l_discount)) AS revenue,
       o_orderdate, o_shippriority
FROM customer, orders, lineitem
WHERE c_mktsegment = 'BUILDING'
  AND c_custkey = o_custkey AND l_orderkey = o_orderkey
  AND o_orderdate < date '1995-03-15' AND l_shipdate > date '1995-03-15'
GROUP BY l_orderkey, o_orderdate, o_shippriority
ORDER BY revenue DESC, o_orderdate
LIMIT 10;

-- JIT 만 끄고 동일 쿼리 재실행 → JIT: 블록이 사라지고 그만큼 시간이 준다
SET jit = off;
-- (위 EXPLAIN 문을 그대로 다시 실행)
RESET jit;
```

기록할 표(자기 환경의 숫자로 채운다):

| 지점 | 조인 방식 | Execution Time | 그중 JIT | buffers (hit+read) | 추정행 vs 실제행 |
|---|---|---|---|---|---|
| A 적재 직후 | | | | | |
| B 통계만 | | | | | |
| C 인덱스까지 | | | | | |
| D C + jit off | | | | | |

### 참고: 실제 측정값 (SF=0.5, PostgreSQL 16, shared_buffers=1GB, work_mem=64MB)

절대값은 환경마다 다르지만 **비율과 방향**은 재현될 것이다.
각 지점은 워밍업 3회 후 7회 측정한 중앙값이다.

| 지점 | 상태 | 중앙값 | 조인 방식 | 추정행 vs 실제행 |
|---|---|---|---|---|
| A | 통계 ✗ 인덱스 ✗ | 1,296 ms | Merge Join + Parallel Hash Join | 113,139,667 vs 15,164 (**7,461배**) |
| D | A + `SET jit=off` | 734 ms | 〃 | 〃 |
| B | 통계 ✓ 인덱스 ✗ | 375 ms | Parallel Hash Join (Merge Join 소멸) | 추정 정상화 |
| C | 통계 ✓ 인덱스 ✓ | 215 ms | Nested Loop + Index Scan | 51,018 vs 3,791 (13배) |

전체 개선 1,296 → 215 ms 중 **통계가 921 ms(85%), 인덱스가 160 ms(15%)** 를 담당했다.
즉 이 쿼리에서 진짜 범인은 인덱스 부재가 아니라 **통계 부재**였다.
`index` 명령만 실행하고 "인덱스 덕분에 6배 빨라졌다"고 결론 내렸다면 완전히 틀린 진단이다.

A→D 차이 562 ms는 전부 JIT 컴파일이다. A 시간의 43%가 쿼리 처리가 아니라 컴파일이었고,
그 원인은 7,461배 과대추정 → 비용 3,733,552 → JIT 임계값 3개 모두 초과라는 연쇄다.
**나쁜 통계가 나쁜 계획뿐 아니라 불필요한 JIT까지 유발한다**는 것을 수치로 확인할 수 있다.

### 해석 체크포인트

A→B에서 계획이 바뀌고 시간이 크게 줄었다면 개선의 원인은 **인덱스가 아니라 통계**다.
A의 EXPLAIN에서 추정행과 실제행의 배율을 먼저 확인한다. 수백~수천 배 차이가 나면
그 비용 추정 위에 세워진 모든 판단(조인 방식, JIT 여부)이 틀린 전제 위에 있다.

B→C에서 조인 방식이 Hash/Merge에서 Nested Loop + Index Scan으로 바뀌는지 본다.
이것이 T-5·T-6에서 다룰 "로바스트 플랜"의 실물이다.

**측정 함정 실례**: 인덱스를 막 만든 직후 EXPLAIN ANALYZE를 한 번만 돌리면
C가 B보다 *느리게* 나온다(인덱스 페이지가 아직 캐시에 없어 물리 읽기가 발생).
위 표를 만들 때도 단발 측정에서는 C=1,211 ms로 B보다 느렸다가,
워밍업 후 반복 측정하니 215 ms로 뒤집혔다. T-0 ②·④를 반드시 지킬 것.

**LIO가 늘었는데 더 빨라졌다면 그것도 정답이다.** 순차 스캔은 버퍼 접근당 처리 행 수가 많고,
인덱스 probe는 접근 횟수가 많은 대신 개당 비용이 싸다. LIO는 목표가 아니라 지표다.
줄여야 할 것은 LIO 자체가 아니라 *불필요한* 접근이며, 그 판단은 T-8에서 이어진다.

### 같은 실습을 `:tpcds` 로 — 결론이 뒤집힌다

§0-4 의 대응표대로 TPC-DS(store_sales 200만 행, 수록 쿼리 4개 전부)로 같은 실습을 돌렸다.
지점 A 는 `--no-analyze` 로 만들었다(§T-0 ⑥ — ANALYZE 생략 + autovacuum off).
**상태 전환이 순차적이라 교차 측정이 불가능하므로, A→B→C 전 과정을 2회 반복**했다.

| 쿼리 | A (통계✗ 인덱스✗) | B (통계✓) | C (통계✓ 인덱스✓) | 인덱스 효과 |
|---|---|---|---|---|
| `q03_brand_by_year` | 75.3 / 77.7 ms | 70.7 / 71.8 | **4.6 / 4.0** | **19배** |
| `q07_demographics` | 162.8 / 171.7 | **206.1 / 195.5** | 172.3 / 165.4 | 없음 |
| `q19_store_zip` | 132.9 / 134.2 | 148.4 / 141.3 | **37.4 / 35.4** | **3.8배** |
| `q67_window_rank` | 204.9 / 206.7 | 174.7 / 167.6 | 186.1 / 175.9 | 없음 |

(1회차 / 2회차 min, warmup=1 iterations=5. 두 회차의 순서가 모든 칸에서 일치한다.)

**① TPC-H 의 결론이 그대로 오지 않는다.** TPC-H q03 은 통계 85% / 인덱스 15% 였는데,
TPC-DS 에서는 **인덱스가 지배적이고 통계 기여는 미미하거나 음수**다.
이유는 스키마 모양에 있다 — 스타 스키마에서 차원 필터(`i_manufact_id=128` → 2만 중 20건)가
아무리 선택적이어도, **인덱스가 없으면 store_sales 200만 행 풀스캔 말고는 경로가 없다.**
통계는 "어느 경로가 싼가"를 판단하게 해줄 뿐, **없는 경로를 만들어 주지는 못한다.**

**② 통계를 넣었더니 느려진 쿼리가 있다.** `q07_demographics` 는 A→B 에서 22% / 14% 느려졌고
두 회차 모두 재현됐다(각 회차의 p95 와 min 구간이 겹치지 않는다). 계획을 보면 원인이 명확하다.

```
-- B (통계 있음)
Join Filter: (store_sales.ss_item_sk = item.i_item_sk)
Rows Removed by Join Filter: 2305382      ← 230만 행을 조인 후에 버린다
```

통계가 생기자 옵티마이저가 `item` 조인을 Hash Join 에서 **Join Filter(중첩 루프)** 로 바꿨고,
그 판단이 틀렸다. §T-3 의 "옵티마이저의 선택은 검증 대상이다"가 T-1 에서 이미 나타난 것이다.
**통계는 옳은 판단의 재료일 뿐 옳은 판단 자체가 아니다.**

**③ 인덱스 효과도 쿼리마다 극단적으로 갈린다.** q03 은 19배, q19 는 3.8배인데
q07·q67 은 사실상 0 이다. 갈리는 지점은 "차원 필터가 팩트 테이블 접근을 얼마나 줄이는가"다 —
q03 은 `ss_item_sk` 로 20건짜리 아이템만 훑으면 되지만(`Index Scan ... loops=20`),
q67 은 윈도우 함수라 어차피 전체를 정렬해야 한다.

**④ JIT 연쇄가 일어나지 않는다.** TPC-H 지점 A 에서는 부풀려진 비용이 JIT 임계값을 넘겨
시간의 43% 를 컴파일에 썼는데, TPC-DS 에서는 **네 쿼리 모두 A~C 어디서도 JIT 이 안 켜졌다.**
추정 비용이 47,079~66,269 로 `jit_above_cost`(100,000)에 미치지 못하기 때문이다.
지점 D 를 tpcds 에서 관찰하려면 임계값을 낮춰 강제해야 한다 — 아래 참조.

> **주의**: 이 표의 절대값을 TPC-H 표와 비교하면 안 된다(§0-4). 스케일도 스키마도 다르다.
> 비교할 것은 **"통계와 인덱스 중 무엇이 지배했는가"** 라는 구조적 답이고, 그것이 뒤집혔다는 것이
> 이 실습의 결과다.

### 지점 D 를 `:tpcds` 에서 보려면 — 강제로 켜야 한다

위 ④ 때문에 tpch 용 D 절차(`SET jit=off` 로 껐다 켜기)를 그대로 쓰면 **아무 차이가 없다.**
애초에 켜져 있지 않기 때문이다. 먼저 켜지는지부터 확인한다.

```bash
docker exec -it tuninglab-postgres psql -U tuner -d tpcds     # DB 이름이 tpcds 다
```

쿼리는 `q67_window_rank` 원본이다. 세 번 쓰이므로 뷰로 만들어 두면 편하다:

```sql
\timing on

CREATE OR REPLACE VIEW v_q67 AS
SELECT * FROM (
  SELECT i_category, i_brand, d_year, d_moy,
         sum(ss_sales_price) AS sumsales,
         rank() OVER (PARTITION BY i_category ORDER BY sum(ss_sales_price) DESC) AS rk
  FROM store_sales, date_dim, item
  WHERE ss_sold_date_sk = d_date_sk AND ss_item_sk = i_item_sk AND d_year = 2001
  GROUP BY i_category, i_brand, d_year, d_moy
) ranked
WHERE rk <= 10
ORDER BY i_category, rk;

-- ① 지금 JIT 이 켜지는가? 출력에 JIT: 블록이 없으면 안 켜진 것이다.
RESET ALL;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM v_q67;

-- ② 안 켜진다면 임계값을 낮춰 강제한다 (JIT 이 얼마짜리인지 보기 위해)
RESET ALL;
SET jit_above_cost = 0;
SET jit_inline_above_cost = 0;
SET jit_optimize_above_cost = 0;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM v_q67;

-- ③ 같은 조건에서 JIT 만 끄고 비교 (②의 임계값은 유지한 채 jit 만 off)
SET jit = off;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM v_q67;

RESET ALL;
DROP VIEW v_q67;
```

**실측** (q67_window_rank, store_sales 200만 행)

| | Execution Time | JIT |
|---|---|---|
| 기본 (cost 52,909 < 100,000) | 277 ms | **안 켜짐** |
| 강제 발동 | 757 ms | Functions 134, **Total 1,941.9 ms** |
| 강제 조건에서 `jit=off` | **252 ms** | — |

250ms 짜리 쿼리를 위해 **1.9초를 컴파일에 쓴다.** JIT Total 이 Execution Time 보다 큰 것은
병렬 워커별 컴파일 시간이 합산되기 때문이다.
`jit_above_cost` 라는 임계값이 왜 있는지가 이 표에 그대로 나온다 —
**JIT 은 공짜가 아니라, 그 비용을 회수할 만큼 무거운 쿼리에서만 이득**이다.
TPC-H 지점 A 에서 JIT 이 문제가 됐던 것은 JIT 이 나빠서가 아니라,
**나쁜 통계가 비용을 부풀려 회수 불가능한 쿼리에 JIT 을 켜게 만들었기** 때문이다.

## T-2 | 2장 데이터 접근 기초 — 20% / 0.5% 법칙과 풀스캔↔인덱스 전환점

책: 전체 행의 20% 초과 조회는 풀스캔, 0.5% 미만은 인덱스가 유리.
그 전환점이 **내 하드웨어·설정에서 실제로 몇 %인지** 직접 측정하는 것이 이 실습의 목적이다.

선행 조건: `schema` → `load` → `index` 까지 완료된 상태.

### 방법 1 — 스크립트로 한 번에 (권장)

```bash
./scripts/tpch/t2-selectivity-sweep.sh          # 현재 설정
./scripts/tpch/t2-selectivity-sweep.sh 4.0      # random_page_cost=4.0 (HDD 가정) 비교
```

조회 범위를 1일부터 3년까지 넓혀가며 선택도·스캔 방식·buffers·시간을 표로 출력한다.

### 방법 2 — psql 에서 직접

psql 접속 (docker compose 로 띄운 경우):

```bash
docker exec -it tuninglab-postgres psql -U tuner -d tpch
```

접속 후 아래를 실행한다. `interval` 값만 바꿔가며 **여러 번** 실행하는 것이 실습의 전부다:

```sql
\timing on

-- 전체 행수 (선택도 계산용)
SELECT count(*) FROM lineitem;

-- ① 이 범위에 몇 건이 걸리는지 → 선택도 = 이 값 / 전체 행수
SELECT count(*) FROM lineitem
WHERE l_shipdate >= date '1994-01-01'
  AND l_shipdate <  date '1994-01-01' + interval '1 day';

-- ② 같은 범위로 계획 확인
EXPLAIN (ANALYZE, BUFFERS)
SELECT sum(l_extendedprice * l_discount) FROM lineitem
WHERE l_shipdate >= date '1994-01-01'
  AND l_shipdate <  date '1994-01-01' + interval '1 day';
```

`'1 day'` 자리를 `'15 day'` → `'1 month'` → `'3 month'` → `'6 month'` → `'1 year'`
→ `'18 month'` → `'20 month'` → `'2 year'` → `'3 year'` 로 바꿔가며 ①②를 반복하고,
스캔 방식이 바뀌는 지점을 기록한다. `random_page_cost` 비교는 세션 변수로:

```sql
SET random_page_cost = 4.0;   -- HDD 가정
-- ② 를 다시 실행 → 전환점이 앞당겨지는지 확인
RESET random_page_cost;
```

### 참고: 실제 측정값 (SF=0.5 = lineitem 300만 행, PostgreSQL 16, random_page_cost=1.1)

| 범위 | 조회 행수 | 선택도 | 스캔 방식 | 시간 |
|---|---|---|---|---|
| 1 day | 1,281 | 0.043% | **Index Scan** | 3.4 ms |
| 15 day | 18,861 | 0.629% | Bitmap Heap Scan | 47.2 ms |
| 1 month | 39,213 | 1.307% | Bitmap Heap Scan | 50.2 ms |
| 6 month | 226,657 | 7.554% | Bitmap Heap Scan | 174.1 ms |
| 1 year | 453,459 | 15.113% | Bitmap Heap Scan | 289.2 ms |
| 18 month | 679,323 | 22.640% | Bitmap Heap Scan | 327.3 ms |
| 20 month | 756,799 | 25.223% | **Parallel Seq Scan** | 302.1 ms |
| 3 year | 1,363,921 | 45.457% | Parallel Seq Scan | 422.4 ms |

**전환점은 22.6% ~ 25.2% 사이** — 책이 말한 20% 기준과 놀랄 만큼 가깝다.
2003년의 경험칙이 SSD 시대에도 대체로 살아 있다는 뜻이다.
`random_page_cost`를 4.0(HDD 가정)으로 올리면 전환점이 22.6% 아래로 내려간다.
다만 비트맵 스캔은 랜덤 접근을 순차화하므로 이 파라미터에 덜 민감해 이동 폭은 크지 않다.

**책의 "0.5% 미만이면 인덱스"는 절반만 맞다.** plain Index Scan 이 선택된 것은 0.043%뿐이고,
0.1%~22%의 넓은 구간은 전부 **Bitmap Heap Scan**이 가져갔다. 이유는 데이터 클러스터링이다:

```sql
SELECT attname, correlation FROM pg_stats
WHERE tablename='lineitem' AND attname IN ('l_shipdate','l_orderkey');
--  l_orderkey  =  1.0000   (저장 순서와 완전 일치)
--  l_shipdate  = -0.0049   (완전 분산)
```

`l_shipdate`는 상관도가 0에 가까워 인덱스 순서대로 힙을 읽으면 디스크를 헤집는다.
비트맵 스캔은 TID를 미리 정렬해 랜덤 접근을 순차 접근으로 바꾸는 기법으로,
Tow가 "0.5%~20% 구간은 클러스터링·캐시 히트율에 따라 판단"이라고만 남긴 회색지대에 대한
**현대 옵티마이저의 구체적인 답**이다. 2003년 책에 없는 것을 하나 배우는 지점이다.

### 심화 1: 옵티마이저가 바꾼 지점 ≠ 실제로 빨라지는 지점

위 sweep 은 옵티마이저가 **선택한** 계획을 보여줄 뿐, 그 선택이 옳았는지는 말해주지 않는다.
같은 범위에서 두 방식을 **모두 강제 실행**해 직접 비교해야 진짜 교차점을 알 수 있다.

```bash
./scripts/tpch/t2-crossover-verify.sh
```

psql 로 직접 하려면 — `psql -d tpch` 에서 아래를 통째로 붙여 넣는다.
스크립트가 도는 것과 같은 쿼리다(범위만 `18 month` 로 고정했다).

```sql
\timing on

-- 이 범위의 선택도부터 확인한다 (이 값이 표의 '선택도' 열)
SELECT round(100.0 * count(*) FILTER (
         WHERE l_shipdate >= date '1994-01-01'
           AND l_shipdate <  date '1994-01-01' + interval '18 month') / count(*), 2) AS pct
FROM lineitem;

-- ① 인덱스/비트맵 강제
RESET ALL;
SET enable_seqscan = off;
SELECT sum(l_extendedprice * l_discount) FROM lineitem
 WHERE l_shipdate >= date '1994-01-01'
   AND l_shipdate <  date '1994-01-01' + interval '18 month';   -- ← 4회 반복 실행

-- ② 순차 스캔 강제
RESET ALL;
SET enable_bitmapscan = off; SET enable_indexscan = off;
SELECT sum(l_extendedprice * l_discount) FROM lineitem
 WHERE l_shipdate >= date '1994-01-01'
   AND l_shipdate <  date '1994-01-01' + interval '18 month';   -- ← 4회 반복 실행

-- ③ 옵티마이저가 자연 상태에서 무엇을 고르는가
RESET ALL;
EXPLAIN SELECT sum(l_extendedprice * l_discount) FROM lineitem
 WHERE l_shipdate >= date '1994-01-01'
   AND l_shipdate <  date '1994-01-01' + interval '18 month';
```

범위를 `1 month` `3 month` `6 month` `1 year` `18 month` `20 month` `2 year` `3 year` 로
바꿔 가며 ①②를 반복하면 아래 표가 나온다.
**각 조합을 4회 이상 반복해 최소값을 쓴다** — 첫 회는 캐시 미충전이라 버린다(§T-0 원칙 ②·④).

> **① 과 ② 사이의 `RESET ALL;` 을 빼면 안 된다.** 두 `SET` 줄을 순서대로 이어 실행하면
> 세 플래그가 **모두 off** 인 상태가 되는데, 이때 나오는 계획은 Seq Scan 이 아니라
> **여전히 Bitmap Heap Scan** 이다. `enable_*` 는 금지가 아니라 **비용에 페널티를 주는 것**이라,
> 전부 꺼도 옵티마이저는 남은 것 중 제일 싼 것을 고르기 때문이다.
> 게다가 병렬도까지 빠져(`Parallel Bitmap Heap Scan` → `Bitmap Heap Scan`) ①도 ②도 아닌
> **제3의 계획**을 재게 된다. 실제로 확인한 결과다:
>
> | 실행한 것 | 나온 계획 |
> |---|---|
> | `SET enable_seqscan=off` 만 | `Parallel Bitmap Heap Scan` ← ①이 의도한 것 |
> | 위에 이어서 나머지 둘도 off | `Bitmap Heap Scan` ← **Seq 가 아니다** |
> | `RESET ALL` 후 나머지 둘만 off | `Parallel Seq Scan` ← ②가 의도한 것 |
>
> 계획을 확인하지 않고 시간만 받아 적으면 조용히 틀린 비교를 하게 된다.
> `EXPLAIN` 으로 **의도한 계획이 나왔는지 먼저 보는 것**이 이 실습의 전제다.

참고로 18 month 구간을 위 절차로 다시 재보면(4회 최소값)
① 264.2 ms / ② 152.9 ms / ③ 자연 선택은 Bitmap(235.4 ms) 이 나온다 —
아래 표와 절대값은 다르지만 **"옵티마이저가 Bitmap 을 고르는데 Seq 가 더 빠르다"는 방향은 같다.**

실측 결과(SF=0.5, PostgreSQL 16, random_page_cost=1.1, 6회 최소값):

| 범위 | 선택도 | 비트맵이 읽은 페이지 | Bitmap 강제 | Seq 강제 | 실측 승자 | 옵티마이저 선택 |
|---|---|---|---|---|---|---|
| 1 month | 1.31% | 35.3% | 26.9 ms | 170.0 ms | Bitmap (6.33x) | Bitmap |
| 3 month | 3.81% | 56.9% | 92.5 ms | 182.6 ms | Bitmap (1.97x) | Bitmap |
| 6 month | 7.55% | 74.5% | 130.7 ms | 196.5 ms | Bitmap (1.50x) | Bitmap |
| 1 year | 15.11% | 92.1% | 202.6 ms | 221.8 ms | Bitmap (1.09x) | Bitmap |
| **18 month** | **22.64%** | **98.4%** | 252.5 ms | 222.5 ms | **SeqScan (1.13x)** | Bitmap ← **어긋남** |
| 20 month | 25.22% | 99.4% | 271.3 ms | 238.2 ms | SeqScan (1.14x) | Parallel Seq Scan |
| 3 year | 45.46% | 101.9% | 368.4 ms | 289.3 ms | SeqScan (1.27x) | Parallel Seq Scan |

**진짜 교차점은 15%~22% 사이인데 옵티마이저는 22%~25%에서 바꿨다.**
그 사이 구간에서는 옵티마이저가 13% 느린 계획을 고르고 있었다는 뜻이다.
비용 모델은 근사치이므로 이 정도 오차는 정상이지만, **"옵티마이저가 골랐으니 최선"이라는
가정은 검증 대상**이라는 것이 요점이다. Tow가 3단계 중 3번째("어떤 계획이 최선인지 판단")를
가장 중요하다고 한 이유가 이것이다.

세 번째 열이 원인을 그대로 보여준다. 선택도 1.31%에서 이미 테이블 페이지의 35%를,
7.55%에서 74.5%를, 22.64%에서는 **98.4%** 를 읽고 있다.
비트맵이 어차피 테이블 전체를 읽는 지점부터는 인덱스 탐색 + 비트맵 생성 비용이 순수 손해다.
**교차점은 "선택도 몇 %"가 아니라 "읽는 페이지가 전체의 몇 %냐"로 결정된다** —
그리고 그 둘의 관계를 정하는 것이 correlation, 즉 클러스터링이다.

### 심화 2: 클러스터링이 전환점을 얼마나 움직이는가

```sql
CLUSTER lineitem USING idx_lineitem_shipdate;   -- 물리 순서를 인덱스 순서에 맞춤 (대용량은 오래 걸림)
ANALYZE lineitem;
```

실측 결과 correlation 이 `-0.0049` → `1.0000` 으로 바뀌고, 스캔 선택이 완전히 뒤집힌다:

| 선택도 | CLUSTER 전 | CLUSTER 후 |
|---|---|---|
| 0.63% | Bitmap Heap Scan | **Index Scan** |
| 7.55% | Bitmap Heap Scan | **Index Scan** |
| 15.11% | Bitmap Heap Scan | **Index Scan** |
| 30.33% | Parallel Seq Scan | **Index Scan** |

**전환점이 사라진다.** 45% 선택도에서도 Seq Scan 이 선택되지 않는다.
같은 데이터·같은 인덱스·같은 쿼리인데 물리적 저장 순서 하나로 결론이 바뀐 것이다.

핵심은 **읽는 페이지 수가 선택도에 비례하게 된다**는 점이다(전체 61,235 페이지 기준):

| 선택도 | CLUSTER 전 읽은 페이지 | CLUSTER 후 | 감소 배수 |
|---|---|---|---|
| 0.043% | 1,252 (2.0%) | 31 (0.05%) | 40x |
| 1.307% | 21,602 (35%) | 838 (1.4%) | 26x |
| 7.554% | 45,667 (75%) | 5,012 (8.2%) | 9.1x |
| 15.113% | 56,458 (92%) | 10,033 (16.4%) | 5.6x |
| 45.457% | 61,235 (100%) | 30,192 (49.3%) | 2.0x |

CLUSTER 전에는 선택도 7.5%에 페이지의 75%를 읽었다(초선형).
CLUSTER 후에는 선택도 7.5%에 페이지의 8.2%를 읽는다(정확히 비례).
**correlation 이란 결국 "선택도 1%가 페이지 몇 %를 뜻하는가"의 환산율이다.**

`random_page_cost` 를 4.0으로 올려도 계획이 거의 바뀌지 않는다.
correlation 이 1.0이면 옵티마이저는 인덱스 접근이 사실상 순차 접근임을 알고
랜덤 페이지 비용을 할인해서 계산하기 때문이다. 비용 모델이 클러스터링을 이미 반영하고 있다는 증거다.

### CLUSTER 의 대가 — 물리 순서는 하나뿐이다

테이블의 물리적 순서는 **하나만** 가질 수 있다. shipdate 로 정렬했다는 것은
기존에 완벽했던 orderkey 정렬을 포기했다는 뜻이다:

```
CLUSTER 전:  l_orderkey = 1.0000   l_shipdate = -0.0009
CLUSTER 후:  l_orderkey = 0.0044   l_shipdate =  1.0000     ← 정확히 맞바꿔졌다
```

실측한 대가(SF=0.5, 8회 최소값):

| 쿼리 | CLUSTER 전 | CLUSTER 후 | 결과 |
|---|---|---|---|
| q06 계열 (l_shipdate 범위) | 226.6 ms / 56,458 buffers | **73.1 ms / 9,998** | **3.1x 개선** |
| q03 (l_orderkey 조인) | 225.8 ms / 500,808 buffers | **273.6 ms / 716,013** | **1.21x 악화** |

q03 이 느려진 이유는 명확하다. 한 주문의 lineitem 4건은 orderkey 순 저장에서 **같은 페이지**에
모여 있었지만, shipdate 순으로 재배치되면 각자 다른 날짜라 **서로 다른 4개 페이지**로 흩어진다.
NL 조인의 74,024번 probe 마다 그 대가를 치르므로 버퍼가 43% 늘었다.

**교훈**: 클러스터링은 공짜 최적화가 아니라 **어느 접근 경로를 우대할지 고르는 선택**이다.
Tow 9장이 "인덱스 추가 비용과 비즈니스 중요도를 비교 평가하라"고 한 판단이 여기에도 그대로 적용된다.
운영에서는 여기에 재클러스터링 비용까지 더해진다 — CLUSTER 는 일회성이라
이후 INSERT/UPDATE 가 쌓이면 순서가 다시 흐트러진다.

실습을 계속하려면 원래 상태로 되돌린다 — `schema` → `load` → `index` 재실행.

### 같은 실습을 `:tpcds` 로 — 스타 스키마에는 "날짜 컬럼"이 없다

```bash
./scripts/tpcds/t2-selectivity-sweep.sh          # 선택도 스윕
./scripts/tpcds/t2-crossover-verify.sh 4         # 강제 실행으로 진짜 전환점 찾기
```

tpch 판은 `lineitem.l_shipdate` 라는 **날짜 컬럼에 직접** 범위 필터를 건다.
스타 스키마에는 그런 컬럼이 없다 — `store_sales` 가 가진 것은 **대리키 `ss_sold_date_sk`** 이고,
사람이 쓰는 조건("1998년 3월")은 `date_dim` 을 거쳐야 한다.
그래서 같은 범위를 두 형태로 걸어 비교한다.

**① 팩트 직접 vs ② 차원 경유 — 전환점이 3~4배 차이 난다** (store_sales 200만 행)

| 선택도 | ① 팩트 직접 (`ss_sold_date_sk`) | ② 차원 경유 (`JOIN date_dim`) |
|---|---|---|
| 0.055% | Index Scan | Bitmap Heap Scan |
| 1.68% | Bitmap Heap Scan | Index Scan |
| 4.98% | Bitmap Heap Scan | Index Scan |
| **9.89%** | Bitmap Heap Scan | **Parallel Seq Scan** ← 전환 |
| 19.98% | Bitmap Heap Scan | Parallel Seq Scan |
| **30.06%** | **Parallel Seq Scan** ← 전환 | Parallel Seq Scan |

**같은 행을 고르는데 전환점이 다르다.** ①은 20~30% 구간에서, ②는 5~10% 구간에서 넘어간다.
차원을 거치면 옵티마이저가 **팩트 쪽 선택도를 조인 전에 알 수 없어** 보수적으로 잡기 때문이다.
실무 쿼리는 대부분 ② 형태다 — ①만 보고 "인덱스가 잘 듣는다"고 판단하면 안 된다.

**진짜 전환점은 어디인가** (양쪽을 강제 실행해 실측, 4회 최소값)

| 선택도 | ① 인덱스경로 | ① SeqScan | 실측 승자 | **옵티마이저 선택** |
|---|---|---|---|---|
| 1.68% | 17.5 ms | 60.3 | 인덱스 | Bitmap ✔ |
| 4.98% | 47.8 | 62.9 | 인덱스 | Bitmap ✔ |
| **9.89%** | 82.5 | **59.3** | **SeqScan** | Bitmap ✘ (1.39배 손해) |
| **19.98%** | 137.8 | **67.9** | **SeqScan** | Bitmap ✘ (**2.03배 손해**) |
| 30.06% | 147.0 | 76.0 | SeqScan | Parallel Seq Scan ✔ |

psql 로 직접 하려면 — `psql -d tpcds` 에서. tpch 판과 달리 **기준 대리키를 먼저 구해야 한다**
(스타 스키마에는 날짜 컬럼이 없다). `\gset` 으로 받아 두면 이후 쿼리에 `:base` 로 쓸 수 있다.

```sql
\timing on

-- 1998-01-01 에 해당하는 대리키를 구해 변수에 담는다
SELECT min(d_date_sk) AS base FROM date_dim WHERE d_date >= date '1998-01-01';
\gset

-- 이 범위(365일)의 선택도
SELECT round(100.0 * count(*) FILTER (
         WHERE ss_sold_date_sk >= :base AND ss_sold_date_sk < :base + 365) / count(*), 2) AS pct
FROM store_sales;

-- ① 인덱스/비트맵 강제
RESET ALL;
SET enable_seqscan = off;
SELECT sum(ss_ext_sales_price) FROM store_sales
 WHERE ss_sold_date_sk >= :base AND ss_sold_date_sk < :base + 365;   -- ← 4회 반복

-- ② 순차 스캔 강제  (RESET ALL 을 빼면 안 된다 — tpch 판의 경고 참고)
RESET ALL;
SET enable_bitmapscan = off; SET enable_indexscan = off;
SELECT sum(ss_ext_sales_price) FROM store_sales
 WHERE ss_sold_date_sk >= :base AND ss_sold_date_sk < :base + 365;   -- ← 4회 반복

-- ③ 옵티마이저의 자연 선택
RESET ALL;
EXPLAIN SELECT sum(ss_ext_sales_price) FROM store_sales
 WHERE ss_sold_date_sk >= :base AND ss_sold_date_sk < :base + 365;

-- ②' 차원 경유 형태 — 같은 행을 고르지만 계획이 다르다
EXPLAIN SELECT sum(s.ss_ext_sales_price)
FROM store_sales s JOIN date_dim d ON s.ss_sold_date_sk = d.d_date_sk
WHERE d.d_date >= date '1998-01-01' AND d.d_date < date '1998-01-01' + 365;
```

`365` 를 `30 / 90 / 180 / 550 / 730` 으로 바꿔 가며 반복하면 위 표가 나온다.

위 절차를 그대로 재실행한 결과(365일 = 선택도 19.98%, 4회 최소값):
① 144.8 ms / ② 84.8 ms, 그런데 ③의 자연 선택은 `Parallel Bitmap Heap Scan` —
**옵티마이저가 느린 쪽을 고른다**는 표의 결론이 그대로 재현된다.
②'(차원 경유)은 같은 범위인데 `Parallel Seq Scan` 을 고른다 — 같은 행, 다른 판단이다.

**진짜 전환점은 5~10% 사이인데 옵티마이저는 30% 가 되어서야 바꾼다.**
그 사이 구간에서 최대 **2.03배** 손해를 본다. tpch 판에서 관찰한 것과 같은 종류의 어긋남이지만
(거기서는 15~22% 진짜 / 22~25% 전환 / 13% 손해) **폭이 훨씬 크다.**

반대로 **② 차원 경유에서는 옵티마이저가 정확했다** — 진짜 전환점도 5~10%, 선택도 9.89%부터
Seq 로 넘어간다. 스윕(①)만 보면 "옵티마이저가 인덱스를 오래 붙든다"처럼 보이지만,
강제 실행으로 재보면 **그 고집이 틀렸고**, 오히려 일찍 포기하는 쪽이 옳았다.
§T-0 ③ 이 말하는 "옵티마이저의 선택은 검증 대상"의 실물이다.

### 실물 사례: `index` 명령 전후 — 두 쿼리가 **느려졌다** (SF=10)

```bash
./scripts/tpch/t2-index-regression.sh          # 전부
ONLY=1 ./scripts/tpch/t2-index-regression.sh   # q06 만
DROP=1 ./scripts/tpch/t2-index-regression.sh   # idx_orders_custkey 를 실제로 지웠다 만든다
```

SF=10(lineitem 6,000만)에서 인덱스 생성 전후를 같은 조건으로 돌린 결과다:

| | 인덱스 없음 | 인덱스 있음 | |
|---|---|---|---|
| q01 | 6,985 ms | 6,994 ms | 변화 없음 |
| q03 | 2,178 | 2,161 | 변화 없음 |
| q05 | 4,652 | 2,605 | 1.79배 개선 |
| **q06** | **1,077** | **2,477** | **2.30배 악화** |
| q09 | 6,634 | 508 | 13.1배 개선 |
| **q13** | **11,489** | **27,865** | **2.43배 악화** |
| q18 | 44,955 | 26,992 | 1.67배 개선 |

**깨지는 방식이 둘 다 다르다.**

**① q06 — 전환점 밖인데 골랐고, 게다가 비트맵이 lossy 로 떨어졌다**

`Parallel Seq Scan` → `Parallel Bitmap Heap Scan` + `idx_lineitem_shipdate`. 결정적인 두 줄:

```
Heap Blocks: exact=138,270  lossy=123,836
Rows Removed by Index Recheck: 4,291,203
```

`l_shipdate` 1994년 범위는 **15.1%** 다(SF=0.5 에서도 15.11% — 선택도는 규모와 무관하다).
전환점 밖인데 인덱스를 골랐고, 거기에 더해 **TID 비트맵이 `work_mem` 을 넘겨 페이지 단위로
뭉개졌다.** 그러면 힙 페이지를 통째로 읽어 재검사해야 하고, 그 몫이 429만 행이다.
buffers 는 비슷한데(113만 vs 122만) I/O 시간이 1,361 → 3,075ms 로 뛴 것이 그 대가다.

> **갈림길이 둘이고 처방이 다르므로 둘 다 재야 한다.** `enable_bitmapscan=off`(인덱스를 쓰지
> 마라) 와 `work_mem` 상향(인덱스를 제대로 쓰게 하라)은 **다른 결론**이다. 스크립트가 2×2 로 잰다.
> SF=0.5 에서는 lossy 가 안 생기고(비트맵이 64MB 에 들어간다) 전환점 문제만 남는다 —
> 그래도 218ms vs 122ms 로 **1.79배 악화가 그대로 재현된다.** 표의 `lossy 블록` 열이 비어 있으면
> 그 규모에서는 (나) 갈림길이 애초에 없다는 뜻이다.

**② q13 — 인덱스가 조인 방식을 갈아치웠다**

`Hash Right Join`(풀스캔) → **`Merge Left Join` + `Index Scan using idx_orders_custkey`**.
증거는 buffers 다:

| | buffers |
|---|---|
| 인덱스 없음 | `hit=868 read=308,291` → **약 30만** |
| 인덱스 있음 | `hit=7,031,798 read=7,984,862` → **약 1,500만** |

**48배다.** `orders` 1,487만 행을 custkey 순서로 인덱스를 타고 읽으니 힙 접근이 랜덤이 되어
같은 블록을 여러 번 만진다(`hit` 703만이 그 흔적이다). I/O 만 14.4초.

플래너가 이걸 고른 이유는 `GROUP BY c_custkey` 에 필요한 정렬을 인덱스가 공짜로 주기 때문이다 —
Merge Join 이면 해시 빌드도 정렬도 없다. 그런데 이 쿼리의 필터(`o_comment NOT LIKE ...`)는
**99.1% 를 통과시킨다.** 사실상 전체 스캔에 인덱스 순서 접근을 붙인 셈이다.

**q13 의 손잡이는 둘이고 서로 독립이다.** 인덱스만 문제가 아니다 —
**q13 은 인덱스가 있든 없든 직렬이다**(계획에 `Gather` 가 없다). §T-6 확장 ①의 그 문제로,
고카디널리티 `GROUP BY c_custkey` 라 Gather 를 통과할 행이 많아 비용 모델이 병렬을 거절한다.

| 조건 | 시간 | buffers | 워커 | 배수 |
|---|---|---|---|---|
| 기본 | 574.5 ms | 15,361 | 직렬 | 1.00x |
| **A** `enable_indexscan=off` | 620.8 | 17,298 | 직렬 | 0.93x |
| A′ `enable_mergejoin=off` | 638.5 | 15,361 | 직렬 | 0.90x |
| **B** `parallel_tuple_cost=0.01` | **273.4** | 15,373 | **3** | **2.10x** |
| **A+B** | 285.0 | 17,307 | 3 | 2.02x |

(SF=0.5. A 쪽 함정이 이 규모에서는 재현되지 않으므로 A 는 되돌릴 것이 없고, 오히려 `customer_pkey`
의 Index Only Scan 까지 막혀 buffers 가 는다. **B 는 규모와 무관하게 값을 낸다** — 직렬 판정을
정하는 것은 선택도가 아니라 **그룹 수**이기 때문이다.)

> **A 는 접근량(buffers)을 줄이고 B 는 같은 일을 나눠 든다 — 원리가 달라 곱해진다.**
> SF=10 처럼 A 쪽 함정이 실제로 걸린 환경에서는 A 가 buffers 를 48배에서 되돌리고 그 위에 B 가
> 병렬을 얹으므로, 둘을 같이 거는 것이 맞다. 스크립트가 `A 단독 × B 단독` 의 곱과 실제 `A+B` 를
> 나란히 찍어 **두 손잡이가 독립인지 숫자로 판정**한다.
>
> `parallel_tuple_cost` 값은 환경마다 다르다 — 여기서는 `0.05` 로는 안 켜지고 `0.01` 에서 켜졌다.
> 워커 열이 '직렬' 로 남아 있으면 더 낮춘다. **전역이 아니라 세션 단위로 쓴다**(모든 쿼리의
> 판정이 움직인다).

> **규칙: 전체를 읽는 쿼리에 인덱스 순서 접근을 붙이면 진다.** 정렬을 공짜로 얻는 이득보다
> 랜덤 힙 접근의 손해가 크고, 그 손해는 **행수에 비례**한다. 그래서 규모를 키울수록 깊어진다 —
> **SF=0.5 에서는 재현되지 않는다**(플래너가 Merge 경로를 아예 안 고른다). 스크립트가 기본 계획의
> 조인 방식을 보고 "이 규모에서는 재현되지 않았다"를 먼저 찍는 이유다.
> 작은 규모에서 "문제 없네"로 결론내면 안 되는 사례가 이것이다.

> 이 인덱스는 §T-8 에서도 걸림돌이었다 — 좁은 `idx_orders_custkey` 가 남아 있으면 옵티마이저가
> 결합 인덱스를 안 쓴다. **같은 인덱스가 두 번 해를 끼쳤다.** "이 인덱스가 어느 쿼리를 위한
> 것인가"를 답할 수 없으면 지우는 쪽이 맞다.

**③ 대조군 — 왜 q09 는 13배 좋아졌나**

| 쿼리 | 필터 통과율 | |
|---|---|---|
| q06 | 1.9% (최종) / **15.1%(인덱스가 아는 날짜만)** | 인덱스는 날짜만 안다 |
| q13 | 99.1% | 인덱스가 거를 것이 없다 |
| q09 | 5.5% (`p_name LIKE '%green%'`) | part 를 줄인 뒤 lineitem 을 적게 찌른다 |

→ **인덱스가 값을 내는 조건은 "필터가 선택적인가"가 아니라 "인덱스가 그 선택성을 아는가"다.**
q06 의 최종 통과율은 1.9% 로 아주 낮지만 `l_discount`·`l_quantity` 는 인덱스에 없다 —
인덱스가 아는 것은 날짜뿐이고, 날짜만으로는 15.1% 라 전환점 밖이다.

> **부수 확인 두 가지.** q05 는 워커가 1 → 4 로 늘었다(인덱스가 조인 모양을 바꿔 구동 스캔이
> supplier 17MB 에서 `Parallel Seq Scan on lineitem` 으로 옮겨 갔다 — §T-6 확장 ②의 규칙대로다).
> q18 은 하위 집계가 마침내 **병렬화됐다**: `Partial HashAggregate` + `Gather` + `Finalize`,
> `Parallel Seq Scan on lineitem_1`. §T-6 확장 ③이 지목한 `loops=5` 중복이 사라져 temp write 가
> 30.5GB → 8.2GB 로 줄었다. 반면 **q13 은 인덱스가 생겨도 여전히 직렬이다**(`Gather` 없음) —
> §T-6 확장 ①의 `parallel_tuple_cost` 문제가 그대로고, 이제 28초짜리가 됐다.

## T-3 | 2·6장 조인 방식 — Nested Loops vs Hash vs Merge

책: NL은 소량+인덱스에 로바스트, Hash는 작은 쪽이 메모리에 들어갈 때 최고,
필터 없는 대량 조인은 Hash/Merge가 유리(9장).

### 방법 1 — 스크립트 (권장)

수록 쿼리를 조인 방식만 바꿔 4가지로 강제 실행하고 비교한다:

```bash
./scripts/tpch/join-method-compare.sh q03      # 좁은 필터 3-way 조인
./scripts/tpch/join-method-compare.sh q05      # 6-way 조인
./scripts/tpch/join-method-compare.sh q09      # 인라인뷰 + LIKE
TIMEOUT=5min ./scripts/tpch/join-method-compare.sh q03   # 제한시간 조정 (기본 60s)
```

**반드시 `index` 를 먼저 실행한 상태에서 돌린다.** 인덱스가 없으면 NL 강제가
반복 풀스캔이 되어 사실상 끝나지 않는다(스크립트가 제한시간에 걸러 `중단` 으로 표시한다).
출력에 `>60s 중단` 이 보이면 실패가 아니라 **"이 조인 방식은 이 데이터에서 쓸 수 없다"는 결과**다.

### 방법 2 — psql 에서 직접

`docker exec -it tuninglab-postgres psql -U tuner -d tpch` 로 접속 후,
아래 쿼리를 **각 SET 조합마다 한 번씩** 실행하고 시간과 buffers 를 기록한다:

```sql
\timing on

-- ① 아무것도 안 건드림 (옵티마이저 자율선택)
RESET ALL;
EXPLAIN (ANALYZE, BUFFERS)
SELECT l_orderkey, sum(l_extendedprice * (1 - l_discount)) AS revenue,
       o_orderdate, o_shippriority
FROM customer, orders, lineitem
WHERE c_mktsegment = 'BUILDING'
  AND c_custkey = o_custkey AND l_orderkey = o_orderkey
  AND o_orderdate < date '1995-03-15' AND l_shipdate > date '1995-03-15'
GROUP BY l_orderkey, o_orderdate, o_shippriority
ORDER BY revenue DESC, o_orderdate
LIMIT 10;

-- ② NL 만 남김 → 위 EXPLAIN 문 재실행
RESET ALL; SET enable_hashjoin = off; SET enable_mergejoin = off;

-- ③ NL 금지 (Hash/Merge 만) → 위 EXPLAIN 문 재실행
RESET ALL; SET enable_nestloop = off;

-- ④ Hash 금지 → 위 EXPLAIN 문 재실행  (스크립트의 네 번째 조건)
RESET ALL; SET enable_hashjoin = off;

RESET ALL;   -- 실험 후 반드시 원복
```

> **조건 사이의 `RESET ALL` 을 빼면 안 되고, ④가 Merge 를 뜻하지도 않는다.**
> `enable_*` 는 금지가 아니라 **비용에 페널티를 주는 것**이라, 껐다고 그 방식이
> 사라지지는 않는다. 실제로 q03 을 네 조건으로 돌려 확인한 결과다:
>
> | 조건 | 나온 조인 방식 | 시간 |
> |---|---|---|
> | ① 자율 | `Nested Loop` ×2 | 412.1 ms |
> | ② NL 만 (`hashjoin`+`mergejoin` off) | `Nested Loop` ×2 | 339.1 ms |
> | ③ NL 금지 (`nestloop` off) | `Parallel Hash Join` ×2 | 283.8 ms |
> | ④ Hash 금지 (`hashjoin` off) | **`Nested Loop` ×2** ← Merge 가 아니다 | 340.8 ms |
>
> ④에서 Merge 를 보려면 **`hashjoin` 과 `nestloop` 을 함께** 꺼야 한다
> (`SET enable_hashjoin=off; SET enable_nestloop=off;` → `Merge Join` ×2 + `Sort` ×2, 1,157.4 ms).
> 즉 "무엇을 껐는가"가 아니라 **EXPLAIN 에 무엇이 나왔는가**로 조건을 식별해야 한다.
> §T-2 심화 1 에서 만난 것과 같은 계열의 함정이다.

### 참고: 실측 결과 — 같은 데이터, 다른 장비, 정반대 결론

동일한 SF=0.5 데이터(생성기 시드가 고정이라 행 수까지 같다)를 서로 다른 두 장비에서 측정했다.

**q03 (3-way, c_mktsegment 필터 0.20)**

| 강제 조건 | 사용된 조인 | buffers | 장비 A | 장비 B |
|---|---|---|---|---|
| 자율선택 | Nested Loop x2 | 500,750 | **216 ms** | 234 ms |
| NL 금지 | Hash Join x2 | 77,016 | 429 ms | **144 ms** |

**두 장비의 승자가 반대다.** 장비 A에서는 NL이 2배 빠르고, 장비 B에서는 Hash가 1.6배 빠르다.
buffers 수치는 두 장비가 사실상 동일한데(500,750 vs 500,808) 시간만 뒤집혔다.
같은 SQL·같은 데이터·같은 PostgreSQL 버전인데도 **최적 조인 방식이 하드웨어에 따라 달라진다**는 뜻이다.

더 중요한 것은 장비 B에서 **옵티마이저가 틀렸다**는 점이다.
NL을 골랐는데 Hash가 1.6배 빠르니, LIO도 6.5배 많고 시간도 느린 계획을 선택한 것이다.
Tow의 3단계 중 세 번째("어떤 계획이 최선인지 판단")를 **각자의 환경에서 직접** 해야 하는 이유다.

**q05 (6-way) / q09 (인라인뷰+LIKE) — 장비 B 기준**

| 쿼리 | 자율선택 | 최선 | 차이 |
|---|---|---|---|
| q05 | Hash x3 + NL x2, 283,925 buf, 153.7 ms | NL 금지 → Hash x5, 77,504 buf, **113.9 ms** | 옵티마이저 1.35배 손해 |
| q09 | Hash x1 + NL x4, 92,174 buf, 36.9 ms | NL만 → NL x5, 92,249 buf, **36.4 ms** | 옵티마이저 거의 정확 |

**q09가 LIO의 한계를 보여준다.** NL(92,249)과 Hash(86,593)의 buffers는 거의 같은데
시간은 36.4 ms vs 166.3 ms로 **4.6배** 차이가 난다.
`buffers` 는 만진 페이지 수만 세고, **해시 테이블 구축에 들어간 CPU와 메모리는 세지 않기 때문**이다.

정리하면 LIO는 유용한 프록시지만 진실이 아니다. q03·q05에서는 LIO가 승자를 맞혔고
q09에서는 완전히 빗나갔다. Millsap이 "발생 횟수를 세는 것만으로는 소요 시간을 알 수 없다"고
1장에서 못 박은 이유가 이것이다 — **횟수 지표와 시간 지표는 서로를 대체하지 못한다.**

**NL이 무너지는 조건은 "필터가 넓어서"가 아니라 "안쪽에 쓸 인덱스가 없어서"다.**
직접 확인해 본다:

```sql
\timing on

-- ── (a) 조인키에 인덱스가 있는 상태: 필터 없는 전체 조인 ──
RESET ALL;                                              -- 자율선택
SELECT count(*) FROM lineitem l, orders o WHERE l.l_orderkey = o.o_orderkey;   -- 3회 반복

RESET ALL; SET enable_hashjoin = off; SET enable_mergejoin = off;   -- NL 강제
SELECT count(*) FROM lineitem l, orders o WHERE l.l_orderkey = o.o_orderkey;   -- 3회 반복

-- ── (b) 같은 실험을 조인키 인덱스가 없는 상태에서 ──
-- 먼저 인덱스가 있는 상태의 대조군을 재 둔다 (없앤 뒤에는 되돌아갈 수 없다)
RESET ALL;
SELECT count(*) FROM lineitem l, part p WHERE l.l_partkey = p.p_partkey AND p.p_size = 7;
RESET ALL; SET enable_hashjoin = off; SET enable_mergejoin = off;
SELECT count(*) FROM lineitem l, part p WHERE l.l_partkey = p.p_partkey AND p.p_size = 7;

-- 이제 인덱스를 없앤다. ANALYZE 를 같이 해야 통계가 새 상태를 반영한다.
DROP INDEX idx_lineitem_partkey;
ANALYZE lineitem;

RESET ALL;                                              -- 자율선택
SELECT count(*) FROM lineitem l, part p WHERE l.l_partkey = p.p_partkey AND p.p_size = 7;

RESET ALL; SET enable_hashjoin = off; SET enable_mergejoin = off;   -- NL 강제
SELECT count(*) FROM lineitem l, part p WHERE l.l_partkey = p.p_partkey AND p.p_size = 7;

-- 반드시 원복 (다른 실습이 이 인덱스를 쓴다)
RESET ALL;
CREATE INDEX idx_lineitem_partkey ON lineitem (l_partkey, l_suppkey);
ANALYZE lineitem;
```

**실측** (SF=0.5, 3회 최소값. 위 절차를 그대로 재실행해 확인한 값이다)

| | 자율선택 | NL 강제 | 배수 |
|---|---|---|---|
| (a) `lineitem ⋈ orders`, 조인키 인덱스 있음 | 294.5 ms (Parallel Hash Join) | 571.8 ms | 1.94x |
| (b) `lineitem ⋈ part`, **인덱스 있음** | 26.1 ms | **21.3 ms** ← NL 이 이긴다 | 0.82x |
| (b) `lineitem ⋈ part`, **인덱스 없음** | 139.1 ms | **1,025.3 ms** | **7.37x** ← 참혹해지는 지점 |

**(b) 의 두 행을 나란히 봐야 결론이 나온다.** 같은 쿼리·같은 필터인데,
인덱스가 있을 때는 NL 이 오히려 **이기고**(21.3 vs 26.1), 없애는 순간 **7.4배 진다.**
바뀐 변수는 인덱스 하나뿐이다 — 필터 폭도 데이터도 그대로다.

계획을 보면 무엇이 일어났는지 분명하다. 인덱스를 없앤 뒤의 NL 강제 계획은 이렇다:

```
->  Nested Loop
      ->  Parallel Seq Scan on lineitem l
            ->  Index Scan using part_pkey on part p
```

옵티마이저가 안쪽/바깥쪽을 뒤집어 lineitem 을 훑으면서 part 의 PK 를 300만 번 찌른다.
`l_partkey` 로 들어갈 인덱스가 사라지자 **원래 의도한 방향의 NL 이 아예 불가능해진 것**이다.
여기서도 "NL 을 강제했다"와 "의도한 NL 이 나왔다"는 다르다 — EXPLAIN 으로 확인해야 한다.

Tow가 NL을 "로바스트하다"고 부른 전제에는 **안쪽 테이블에 조인키 인덱스가 있다**는 조건이
깔려 있다. 그 전제가 깨지면 NL은 반복 풀스캔이 되어 최악의 선택이 된다.

`index` 를 실행하지 않은 상태에서 이 스크립트를 돌리면 NL 강제가 끝나지 않는다.
스크립트가 사전 경고를 띄우고 제한시간으로 잘라내지만, 순서를 지키는 편이 낫다.

### 이 실습에서 얻어야 할 결론

1. **조인 방식에 보편적 정답은 없다.** 필터 선택도, 인덱스 유무, 하드웨어가 함께 결정한다.
2. **옵티마이저의 선택은 검증 대상이다.** 위 q03·q05에서 옵티마이저는 1.3~1.6배 손해를 봤다.
3. **하나의 지표(LIO든 시간이든)만 보지 않는다.** q09에서 둘은 정반대를 가리켰다.
4. 그래도 규칙은 유효하다 — 인덱스 없는 NL은 어디서나 재앙이고, 좁은 필터 + 인덱스는 NL의 영역이다.
   책이 준 것은 **출발점이지 결론이 아니며**, 결론은 각자의 환경에서 측정으로 확정한다.

MySQL에서는 `/*+ NO_BNL(t) */`, `/*+ NO_HASH_JOIN(t) */` 힌트로 같은 실험을 한다.

### 같은 실습을 `:tpcds` 로 — 스타 스키마는 NL 쪽으로 크게 기운다

```bash
./scripts/tpcds/join-method-compare.sh q03_brand_by_year
./scripts/tpcds/join-method-compare.sh q19_store_zip
```

> 이 스크립트는 tpch 판과 **같은 파일을 호출한다**(`MODULE=tpcds` 만 바꾼다).
> 로직을 복사해 두면 한쪽만 고쳐지는 일이 반드시 생기기 때문이다.

psql 로 직접 하려면 — `psql -d tpcds` 에서. 쿼리는 `q03_brand_by_year` 원본 그대로다.

```sql
\timing on

-- ① 자율선택
RESET ALL;
select d_year, i_brand_id, i_brand, sum(ss_ext_sales_price) sum_agg
from date_dim, store_sales, item
where d_date_sk = ss_sold_date_sk and ss_item_sk = i_item_sk
  and i_manufact_id = 128 and d_moy = 11
group by d_year, i_brand_id, i_brand
order by d_year, sum_agg desc, i_brand_id limit 100;      -- ← 4회 반복

-- ② Hash 금지    → 위 쿼리 재실행
RESET ALL; SET enable_hashjoin = off;

-- ③ NL 만        → 위 쿼리 재실행
RESET ALL; SET enable_hashjoin = off; SET enable_mergejoin = off;

-- ④ NL 금지      → 위 쿼리 재실행
RESET ALL; SET enable_nestloop = off;

RESET ALL;   -- 원복
```

각 조건에서 계획이 실제로 바뀌었는지는 `EXPLAIN (ANALYZE, BUFFERS)` 로 확인한다.
위 절차를 그대로 재실행하면 아래 표의 **조인 방식 구성이 그대로 재현된다**
(자율 `Hash×1 + NL×1` / ② `Merge×1 + NL×1` / ③ `NL×2` / ④ `Hash×2`).
절대 시간은 장비와 캐시 상태에 따라 다르다 — 재실행 시 2.4 / 4.0 / 5.6 / 84.3 ms 가 나왔다.

**실측** (store_sales 200만 행, 4회 최소값)

| 강제 조건 | q03_brand_by_year | q19_store_zip |
|---|---|---|
| 옵티마이저 자율선택 | **2.013 ms** (Hash×1 + NL×1, 2,144 buf) | **30.969 ms** (Hash×2 + NL×3, 23,332 buf) |
| Hash 금지 | 3.064 (Merge×1 + NL×1) | 33.789 (NL×5) |
| NL 만 | 4.361 (NL×2, 8,233 buf) | 31.889 (NL×5) |
| **NL 금지 (순수 Hash)** | **56.204** (40,510 buf) | **110.773** (43,952 buf) |

**① 순수 Hash 는 28배 / 3.6배 느리다.** tpch 에서는 Hash 가 오히려 이기는 장비도 있었는데
(§T-3 의 장비 B), 스타 스키마에서는 방향이 분명하다 — 차원 필터가 팩트 접근을 크게 줄여 주므로
**NL + 인덱스가 읽는 버퍼 자체가 한 자릿수 배 적다**(2,144 vs 40,510).

**② 여기서는 옵티마이저가 옳았다.** 자율선택이 모든 강제 조합보다 빠르거나 같다.
§T-3 tpch 판에서 옵티마이저가 1.3~1.6배 손해를 본 것과 대비된다.
**"옵티마이저를 믿지 마라"가 아니라 "믿을 수 있는지 매번 확인하라"** 가 맞는 교훈이다 —
같은 옵티마이저가 워크로드에 따라 맞기도 하고 틀리기도 한다.

**③ 다만 T-2 와 합쳐 읽어야 한다.** 조인 방식은 옳게 골랐지만(§T-3),
같은 옵티마이저가 **단일 테이블 스캔 방식에서는 2.03배 틀렸다**(위 T-2 tpcds 절).
판단이 옳은 영역과 틀린 영역이 따로 있다는 뜻이다.

## T-4 | 4장 실행계획 제어(1) — 인덱스를 죽이는 습관, 통계와 히스토그램

책: 인덱스 컬럼에 함수/수식/암묵적 형변환을 적용하면 인덱스가 죽는다.

```sql
-- 인덱스 적용 상태의 tpch에서 비교. 두 쿼리는 완전히 같은 113,835 행을 센다.
EXPLAIN (ANALYZE, BUFFERS) SELECT count(*) FROM orders
WHERE o_orderdate >= date '1995-01-01' AND o_orderdate < date '1996-01-01';

EXPLAIN (ANALYZE, BUFFERS) SELECT count(*) FROM orders
WHERE extract(year FROM o_orderdate) = 1995;
```

### 스캔 노드 이름을 보지 말고 `Index Cond` 를 봐라

여기서 흔히 오해가 생긴다. 두 번째 쿼리도 계획에 **인덱스 이름이 등장한다**.
그래서 "인덱스를 타고 있으니 괜찮다"고 착각하기 쉽다. 실측 결과를 나란히 놓으면:

**(a) 범위 비교 — 인덱스가 *길잡이* 로 쓰임**

```
Index Only Scan using idx_orders_orderdate on orders  (rows=113835)
  Index Cond: ((o_orderdate >= '1995-01-01') AND (o_orderdate < '1996-01-01'))
  Buffers: shared hit=101 read=1              ← 102 페이지
Execution Time: 14.2 ms                        ← 단일 프로세스
```

**(b) 함수 적용 — 같은 인덱스가 *뒤지는 대상* 으로만 쓰임**

```
Parallel Index Only Scan using idx_orders_orderdate on orders  (rows=28459, loops=4)
  Filter: (EXTRACT(year FROM o_orderdate) = '1995'::numeric)    ← Index Cond 가 아니다
  Rows Removed by Filter: 159041                                ← 워커당 15만 행을 읽고 버림
  Buffers: shared hit=640                                        ← 640 페이지
Execution Time: 83 ms                          ← 워커 4개를 쓰고도 6배 느림
```

**같은 인덱스, 같은 결과 행수인데 버퍼 6.3배, 시간 6배, CPU는 4코어.**
차이는 딱 하나다. (a)는 `Index Cond` 라서 인덱스가 **찾아갈 범위를 결정**하고,
(b)는 `Filter` 라서 **인덱스 전체를 훑으며 한 건씩 함수를 계산해 버린다**.
(b)에서 인덱스는 "테이블보다 좁은 저장소" 역할만 할 뿐 접근 경로가 아니다.

> **판단 기준**: 계획에 인덱스 이름이 보이는지가 아니라,
> 조건이 `Index Cond` 에 올라갔는지 `Filter` 에 남았는지를 본다.
> `Rows Removed by Filter` 가 크면 그 인덱스는 제 역할을 못 하고 있다.

추정 행수도 망가진다. (b)는 워커당 1,210행으로 추정했지만 실제는 28,459행 —
**23배 과소추정**이다. 표현식에는 통계가 없어 옵티마이저가 기본값을 찍기 때문이며,
이 오차는 상위 조인 단계로 그대로 전파된다(§T-1의 연쇄).

**측정 시 주의**: (b)가 `Parallel Seq Scan` 으로 나오는 환경도 있다.
Index Only Scan 은 visibility map 이 설정되어 있어야 유리해지는데,
갓 적재한 테이블은 VACUUM 전이라 그 조건을 못 갖추기 때문이다. 확인·해소 방법:

```sql
SELECT relallvisible, relpages FROM pg_class WHERE relname = 'orders';
VACUUM ANALYZE orders;   -- 이후 relallvisible 이 relpages 에 근접하고 계획이 바뀐다
```

실측으로 재현되는 차이다 — VACUUM 전 Parallel Seq Scan(13,656 버퍼, 121 ms),
VACUUM 후 Parallel Index Only Scan(640 버퍼, 83 ms).
**적재 직후와 운영 중인 테이블은 같은 쿼리에도 다른 계획을 낸다**는 것을 기억해 둘 것.

다만 위 예제는 선택도가 15%라 §T-2 기준으로도 인덱스가 불리한 구간이다.
**인덱스 무력화만 순수하게 보려면 선택도가 아주 높은(=행이 1건인) 조건으로 실험해야 한다.**
Tow 4장이 든 예제 그대로:

```sql
-- ① 정상: PK 인덱스 사용
EXPLAIN SELECT * FROM customer WHERE c_custkey = 12345;

-- ② 수식으로 무력화 (책이 "인덱스를 끄고 싶을 때 쓰라"고 소개한 바로 그 기법)
EXPLAIN SELECT * FROM customer WHERE c_custkey + 0 = 12345;

-- ③ 암묵적 형변환으로 무력화
EXPLAIN SELECT * FROM customer WHERE c_custkey::text = '12345';

-- ④ 표현식 인덱스로 ③ 되살리기
CREATE INDEX idx_cust_key_text ON customer ((c_custkey::text));
ANALYZE customer;
EXPLAIN SELECT * FROM customer WHERE c_custkey::text = '12345';
DROP INDEX idx_cust_key_text;
```

실측 결과:

| | 계획 | 추정 행수 |
|---|---|---|
| ① `c_custkey = 12345` | Index Scan using customer_pkey | 1 |
| ② `c_custkey + 0 = 12345` | **Seq Scan** | 375 |
| ③ `c_custkey::text = '12345'` | **Seq Scan** | 375 |
| ④ ③ + 표현식 인덱스 | Index Scan using idx_cust_key_text | 1 |

②③의 추정 행수 375에 주목한다. 실제로는 1건인데 375건으로 본다.
**표현식에는 통계가 없어서 옵티마이저가 기본 선택도를 추측**하기 때문이다.
인덱스를 못 쓰는 손해에 더해, 이 375라는 엉터리 추정이 상위 조인 단계로 전파되어
조인 방식·순서까지 망가뜨린다. §T-1에서 본 연쇄가 여기서도 시작된다.

### 통계 정밀도 — 책의 DBMS_STATS/히스토그램에 대응

**단일 컬럼 statistics_target** 은 데이터가 **치우쳐 있을 때만** 의미가 있다.
TPC-H 날짜처럼 균일한 분포에서는 거의 차이가 없다는 것을 먼저 확인해 둔다:

```sql
-- l_shipdate 1주 범위. target 을 바꿔가며 추정/실제 오차를 비교
ALTER TABLE lineitem ALTER COLUMN l_shipdate SET STATISTICS 1;    ANALYZE lineitem;
EXPLAIN (ANALYZE) SELECT count(*) FROM lineitem
  WHERE l_shipdate BETWEEN date '1994-02-01' AND date '1994-02-07';
-- target 을 10, 100, 1000 으로 바꿔 반복
ALTER TABLE lineitem ALTER COLUMN l_shipdate SET STATISTICS -1;   ANALYZE lineitem;  -- 기본값 복귀
```

실측(SF=0.5): target 1→1000 에서 추정 8,319 / 8,696 / 10,204 / 8,280 (실제 9,015).
**오차가 줄지 않는다.** 균일 분포에서는 히스토그램을 아무리 정밀하게 만들어도 얻을 게 없다.
"통계를 정밀하게 = 항상 좋다"는 통념이 틀렸음을 보여주는 지점이다.

**진짜 오차는 다중 컬럼 상관관계에서 나온다.** 옵티마이저는 조건들이 서로 독립이라고
가정하므로, 상관된 컬럼에 조건을 겹치면 선택도를 곱해버려 크게 빗나간다:

```sql
-- l_shipdate 와 l_receiptdate 는 강하게 상관됨 (receipt = ship + 며칠)
EXPLAIN (ANALYZE) SELECT count(*) FROM lineitem
WHERE l_shipdate    BETWEEN date '1994-01-01' AND date '1994-03-31'
  AND l_receiptdate BETWEEN date '1994-01-01' AND date '1994-06-30';
```

실측: 추정 2,278행 vs 실제 22,837행(워커당) → **10배 과소추정**.
§T-1에서 본 것처럼 이런 과소추정은 잘못된 조인 방식 선택과 불필요한 JIT으로 이어진다.

PostgreSQL의 대응 수단은 확장 통계다(Oracle의 다중 컬럼 히스토그램에 대응):

```sql
CREATE STATISTICS st_li_dates (mcv, dependencies)
  ON l_shipdate, l_receiptdate FROM lineitem;
ANALYZE lineitem;
-- 위 쿼리 재실행
DROP STATISTICS st_li_dates;
```

단, 실측에서는 추정이 2,278 → 2,122 로 거의 개선되지 않았다.
`mcv`/`dependencies` 는 **등치 조건**에 효과적이고 **범위 조건**에는 잘 듣지 않기 때문이다.
확장 통계가 만능이 아니라는 것까지 확인하는 것이 이 실습의 결론이다 —
범위 조건의 상관관계는 지금도 옵티마이저의 약점으로 남아 있고,
그래서 §T-0 ①의 "추정 vs 실제 배율을 항상 확인하라"가 필요하다.

MySQL: `ANALYZE TABLE lineitem UPDATE HISTOGRAM ON l_shipdate WITH 100 BUCKETS;`

### 같은 실습을 `:tpcds` 로 — 그리고 tpch 에서 못 보여준 실험 하나

```bash
./scripts/tpcds/t4-index-defeat.sh
```

tpch 판은 문서 안의 SQL 로만 되어 있다. tpcds 판은 스크립트로 만들었다 —
특히 ④는 **tpch 에서는 보여줄 수 없었던 실험**이라 재현 가능한 형태가 필요했다.

**① 함수로 감싸면 Index Cond 가 Filter 로 내려앉는다** (같은 행을 세는 두 쿼리)

| 조건 | 노드 | 조건 위치 | min |
|---|---|---|---|
| `ss_sold_date_sk >= B AND < B+30` | Index Only Scan | **Index Cond** | **4.06 ms** |
| `ss_sold_date_sk - B BETWEEN 0 AND 29` | Parallel Index Only Scan | **Filter** | 37.54 ms |

인덱스 이름이 계획에 보여도 소용없다 — **9.2배** 차이다.

**② 형변환 무력화와 표현식 인덱스** (`item`, 2만 행)

| | 노드 | min |
|---|---|---|
| 정상 (PK) | Index Scan | 0.054 ms |
| `i_item_sk + 0 = 1000` | Seq Scan | 2.961 ms |
| `i_item_sk::text = '1000'` | Seq Scan | 3.475 ms |
| 위 + 표현식 인덱스 | Index Scan | **0.063 ms** |

**③ VACUUM 이 Index Only Scan 을 연다** — VACUUM 전 Bitmap Heap Scan 15.79ms
(`relallvisible 0`) → VACUUM 후 Index Only Scan 4.31ms (`8,896 중 8,850`). **3.7배.**

**④ `statistics_target` — 통념이 반쯤 틀렸다**

`ss_coupon_amt` 는 `0.00` 이 **90.04%**, 나머지 값은 21행 이하인 진짜 편중 컬럼이다.
tpch 는 균일 분포라 이 실험이 아무 차이도 못 냈고(§5 정정 3번), 여기서 처음으로 재봤다.

| target | 최빈값 `0.00` (실제 1,800,830) | 희소값 `3.84` (실제 21) | MCV/히스토그램 |
|---|---|---|---|
| 1 | 추정 1,802,920 (**1.00배**) | 추정 63 (3.00배) | 1 / 2 |
| 10 | 1,802,790 (1.00배) | 63 (3.00배) | 1 / 11 |
| 100 | 1,801,008 (1.00배) | 62 (2.95배) | 1 / 101 |
| 1000 | 1,802,473 (1.00배) | 8 (2.62배) | 6 / 1001 |

**최빈값은 `target=1` 에서도 정확하다.** MCV 목록은 target=1 이어도 한 칸은 담으므로,
90% 를 차지하는 값은 그 한 칸에 들어간다. 반대로 희소값은 target 을 1000 으로 올려도
오차가 남는다 — 21행/200만 = 0.001% 는 **어느 target 에서도 MCV 에 못 들어가기** 때문이다.

> **§5 정정 3번을 다듬어야 한다.** "치우친 데이터에서만 의미가 있다"는 절반만 맞다.
> 지배적 최빈값은 공짜로 잡히므로 target 을 올릴 이유가 없고, target 이 실제로 하는 일은
> **MCV 목록을 늘려 중간 빈도 값들을 담는 것**이다.
> 진짜 변수는 "데이터가 치우쳤는가"가 아니라 **"조회하는 값이 MCV 에 있는가"** 다.

**⑤ 스타 스키마 고유 — 대리키에 형변환을 걸면 조인이 죽는다**

| 조인 조건 | 조인 방식 | min |
|---|---|---|
| `s.ss_item_sk = i.i_item_sk` | Nested Loop | **0.767 ms** |
| `s.ss_item_sk::text = i.i_item_sk::text` | Hash Join | **128.455 ms** |

**167배.** 단일 테이블 필터에서 형변환이 인덱스를 죽이는 것(②)보다 훨씬 파괴적이다 —
스타 스키마는 조인이 전부이므로, 여기서 죽으면 §T-3 에서 확인한 NL 의 이점이 통째로 사라진다.

> 이 스크립트를 처음 만들었을 때 ⑤를 **단발 측정**해서 "형변환 쪽이 더 빠르다"는
> 정반대 결론을 적을 뻔했다(§T-0 ② 위반). 4회 최소값으로 바꾸니 방향이 뒤집혔다.
> 스크립트에 `best_ms()` 를 넣어 모든 측정이 반복되도록 했다.

## T-5 | 4·6장 실행계획 제어(2) — 조인 순서 강제와 드라이빙 테이블

책의 휴리스틱: **가장 좋은 필터 비율을 가진 테이블을 드라이빙으로**, PK 방향(하향) 조인 우선.

### 1단계 — 필터 비율을 직접 계산한다

책의 방법대로 각 테이블의 "조건을 통과하는 행의 비율"을 먼저 구한다. 추측하지 말고 세어본다:

```sql
SELECT 'customer' AS t,
       count(*) FILTER (WHERE c_mktsegment = 'BUILDING')::numeric / count(*) AS filter_ratio
FROM customer
UNION ALL
SELECT 'orders',
       count(*) FILTER (WHERE o_orderdate < date '1995-03-15')::numeric / count(*)
FROM orders
UNION ALL
SELECT 'lineitem',
       count(*) FILTER (WHERE l_shipdate > date '1995-03-15')::numeric / count(*)
FROM lineitem;
```

실측(SF=0.5): customer **0.202**, orders 0.487, lineitem 0.538.
→ 책의 규칙 1("가장 0에 가까운 필터 비율을 드라이빙으로")에 따르면 **customer가 드라이빙**이어야 한다.

### 2단계 — 조인 순서를 강제해 예측을 검증한다

**주의**: `join_collapse_limit = 1` 은 **명시적 `JOIN ... ON` 구문에만** 적용된다.
`FROM a, b, c` 처럼 콤마로 나열하면 이 설정과 무관하게 옵티마이저가 자유롭게 재배열하므로
순서 강제가 되지 않는다(실측으로 확인: 콤마 버전은 세 경우 모두 같은 시간이 나온다).
반드시 아래처럼 `JOIN ... ON` 으로 바꿔 써야 한다.

```sql
\timing on
SET join_collapse_limit = 1;

-- (a) customer 드라이빙 — 책의 휴리스틱이 고른 순서
EXPLAIN (ANALYZE, BUFFERS)
SELECT l_orderkey, sum(l_extendedprice * (1 - l_discount)) AS revenue,
       o_orderdate, o_shippriority
FROM customer
JOIN orders   ON c_custkey  = o_custkey
JOIN lineitem ON l_orderkey = o_orderkey
WHERE c_mktsegment = 'BUILDING'
  AND o_orderdate < date '1995-03-15' AND l_shipdate > date '1995-03-15'
GROUP BY l_orderkey, o_orderdate, o_shippriority
ORDER BY revenue DESC, o_orderdate LIMIT 10;

-- (b) lineitem 드라이빙 — 필터 비율이 가장 나쁜 테이블부터 (나쁜 순서)
EXPLAIN (ANALYZE, BUFFERS)
SELECT l_orderkey, sum(l_extendedprice * (1 - l_discount)) AS revenue,
       o_orderdate, o_shippriority
FROM lineitem
JOIN orders   ON l_orderkey = o_orderkey
JOIN customer ON c_custkey  = o_custkey
WHERE c_mktsegment = 'BUILDING'
  AND o_orderdate < date '1995-03-15' AND l_shipdate > date '1995-03-15'
GROUP BY l_orderkey, o_orderdate, o_shippriority
ORDER BY revenue DESC, o_orderdate LIMIT 10;

RESET join_collapse_limit;   -- 원복 후 (c) 옵티마이저 자율선택으로 (a) 를 재실행
```

### 참고: 실측 결과 — 여기서도 장비에 따라 승자가 갈린다

| 순서 | 조인 방식 | buffers | 워커 | 추정 비용 | 장비 A | 장비 B |
|---|---|---|---|---|---|---|
| (a) customer 먼저 (휴리스틱) | Nested Loop x2 | 500,744 | 1 | 75,919 | **232.8 ms** | 261.5 ms |
| (b) lineitem 먼저 (나쁜 순서) | Parallel Hash Join x2 | 77,010 | 4 | 117,327 | 442.6 ms | **216.7 ms** |
| (c) 옵티마이저 자율선택 | (a)와 완전히 동일 | 500,744 | 1 | 75,919 | 240.4 ms | 247.5 ms |

**두 장비 모두 (c) = (a) 다.** 옵티마이저는 어디서든 필터 비율 0.202인 customer 를
드라이빙으로 골랐다. 책의 휴리스틱과 옵티마이저의 판단이 일치한다는 점은 확인된 셈이다.

그런데 **장비 B에서는 그 선택이 셋 중 가장 느렸다.**
"나쁜 순서"라고 이름 붙인 (b)가 오히려 1.21배 빠르다.
비용 추정은 (a) 75,919 vs (b) 117,327 로 (a)를 1.55배 싸다고 봤는데 실측은 반대다 —
**비용 모델이 순위를 뒤집었다.**

원인은 두 가지다. 첫째, (b)는 워커 4개를 띄우는데 (a)는 1개뿐이다.
둘째, (b)의 buffers 가 6.5배 적다. (a)의 버퍼 500,744 중
**301,369개(60%)가 lineitem 인덱스 probe 한 노드**에서 나온다:

```
->  Index Scan using lineitem_pkey on lineitem  (rows=0, loops=74024)
      Index Cond: (l_orderkey = orders.o_orderkey)
      Filter: (l_shipdate > '1995-03-15'::date)
      Rows Removed by Filter: 4          ← 매번 4건 꺼내서 전부 버림
      Buffers: shared hit=301369
```

74,024번 probe 해서 lineitem 을 약 29.6만 건 힙에서 꺼낸 뒤 shipdate 조건으로 버리고
15,164건만 남긴다. §T-8의 결합 인덱스가 겨냥하는 지점이 정확히 여기다.

### 2003년 휴리스틱이 지금도 맞는가

Tow의 규칙은 "**접근하는 행 수를 최소화하라**"이고, 그 밑에는
"행 하나를 만지는 비용은 어디서나 비슷하다"는 가정이 깔려 있다.
단일 코어 + 느린 디스크 시대에는 타당했다.

지금은 **순차 스캔 + 병렬 처리 + 큰 메모리** 조합의 행당 비용이 랜덤 인덱스 probe보다 훨씬 싸다.
그래서 장비 B에서는 "300만 행을 5개 프로세스로 훑기"가 "74,024번 정밀하게 찾아가기"를 이겼다.

규칙이 폐기된 것은 아니다. 필터 비율로 드라이빙 후보를 좁히는 사고법은 여전히 유효하고
옵티마이저도 같은 결론에 도달했다. 다만 **그 결론이 최선인지는 측정으로 확정해야 한다.**
Tow가 3단계 중 세 번째("어떤 계획이 최선인지 판단")를 가장 중요하다고 한 이유다.

MySQL: `SELECT /*+ JOIN_ORDER(customer, orders, lineitem) */ ...` 또는 `SELECT STRAIGHT_JOIN ...`
(MySQL은 FROM 절 순서를 STRAIGHT_JOIN 으로 강제한다)

### 같은 실습을 `:tpcds` 로 — 스타 스키마에서 드라이빙 테이블 고르기

대상 쿼리는 `q03_brand_by_year` 다. 원본은 **콤마 조인**이라 그대로는 순서를 강제할 수 없다
(정정 목록 2번). 아래에서 명시적 `JOIN ... ON` 으로 바꿔 쓴다.

```sql
-- tpcds/src/main/resources/queries/q03_brand_by_year.sql (원본)
select d_year, i_brand_id brand_id, i_brand brand, sum(ss_ext_sales_price) sum_agg
from date_dim, store_sales, item
where d_date_sk = ss_sold_date_sk and ss_item_sk = i_item_sk
  and i_manufact_id = 128 and d_moy = 11
group by d_year, i_brand_id, i_brand
order by d_year, sum_agg desc, brand_id
limit 100;
```

**1단계 — 필터 비율을 직접 센다**

```sql
-- 각 테이블에서 '자기 필터만으로' 몇 %가 살아남는가 (Tow 의 filter ratio)
SELECT 'item (i_manufact_id=128)' AS 테이블,
       count(*) FILTER (WHERE i_manufact_id = 128) AS 통과,
       count(*) AS 전체,
       round(100.0 * count(*) FILTER (WHERE i_manufact_id = 128) / count(*), 2) AS 필터비율
FROM item
UNION ALL
SELECT 'date_dim (d_moy=11)',
       count(*) FILTER (WHERE d_moy = 11), count(*),
       round(100.0 * count(*) FILTER (WHERE d_moy = 11) / count(*), 2)
FROM date_dim
UNION ALL
SELECT 'store_sales (필터 없음)', count(*), count(*), 100.00
FROM store_sales;
```

| 테이블 | 필터 | 통과 / 전체 | 필터 비율 |
|---|---|---|---|
| `item` | `i_manufact_id = 128` | 20 / 20,000 | **0.10%** ← 가장 선택적 |
| `date_dim` | `d_moy = 11` | 150 / 1,826 | 8.21% |
| `store_sales` | (없음) | 2,000,000 / 2,000,000 | 100% |

Tow 의 휴리스틱은 **가장 좋은 필터부터** 드라이빙하라고 한다 → `item` 예측.

**2단계 — 순서를 강제해 검증** (`join_collapse_limit=1` + 명시적 `JOIN ... ON`, 4회 최소값)

```sql
\timing on
SET join_collapse_limit = 1;   -- FROM 절에 쓴 순서를 그대로 쓰게 한다

-- (a) item 드라이빙 — 휴리스틱이 예측한 순서
SELECT d_year, i_brand_id, i_brand, sum(ss_ext_sales_price) sum_agg
FROM item i
JOIN store_sales s ON s.ss_item_sk = i.i_item_sk
JOIN date_dim   d ON d.d_date_sk   = s.ss_sold_date_sk
WHERE i_manufact_id = 128 AND d_moy = 11
GROUP BY d_year, i_brand_id, i_brand
ORDER BY d_year, sum_agg DESC, i_brand_id
LIMIT 100;

-- (b) date_dim 드라이빙 — 약한 필터(8.21%)부터
SELECT d_year, i_brand_id, i_brand, sum(ss_ext_sales_price) sum_agg
FROM date_dim d
JOIN store_sales s ON s.ss_sold_date_sk = d.d_date_sk
JOIN item        i ON i.i_item_sk       = s.ss_item_sk
WHERE i_manufact_id = 128 AND d_moy = 11
GROUP BY d_year, i_brand_id, i_brand
ORDER BY d_year, sum_agg DESC, i_brand_id
LIMIT 100;

-- (c) store_sales 드라이빙 — 필터가 없는 팩트부터
SELECT d_year, i_brand_id, i_brand, sum(ss_ext_sales_price) sum_agg
FROM store_sales s
JOIN item      i ON i.i_item_sk   = s.ss_item_sk
JOIN date_dim  d ON d.d_date_sk   = s.ss_sold_date_sk
WHERE i_manufact_id = 128 AND d_moy = 11
GROUP BY d_year, i_brand_id, i_brand
ORDER BY d_year, sum_agg DESC, i_brand_id
LIMIT 100;

RESET join_collapse_limit;     -- 원복 후 (a) 를 다시 실행하면 '옵티마이저 자율선택'
```

**각 쿼리를 4회 이상 반복해 최소값을 쓴다**(§T-0 ②). 아래 표는 위 SQL 을 그대로 4회씩
돌려 얻은 값이다 — 복사해 실행하면 재현된다. 계획은 따로 확인한다:

```sql
SET join_collapse_limit = 1;
EXPLAIN (ANALYZE, BUFFERS)
SELECT d_year, i_brand_id, i_brand, sum(ss_ext_sales_price) sum_agg
FROM date_dim d
JOIN store_sales s ON s.ss_sold_date_sk = d.d_date_sk
JOIN item        i ON i.i_item_sk       = s.ss_item_sk
WHERE i_manufact_id = 128 AND d_moy = 11
GROUP BY d_year, i_brand_id, i_brand
ORDER BY d_year, sum_agg DESC, i_brand_id
LIMIT 100;                      -- (b) 의 buffers 와 조인 방식을 본다
RESET join_collapse_limit;
```

(a)·(c) 의 계획을 볼 때는 **위 2단계의 (a)·(c) 쿼리를 통째로** `EXPLAIN (ANALYZE, BUFFERS)` 뒤에
붙인다. 첫 테이블 이름만 바꾸면 안 된다 — 순서가 바뀌면 `JOIN ... ON` 의 연결 순서도 함께 바뀐다.

| FROM 절 순서 | min | buffers | 조인 방식 |
|---|---|---|---|
| **(a)** `item` → store_sales → date_dim | **1.701 ms** | hit=2,144 | Nested Loop |
| **(b)** `date_dim` → store_sales → item | **65.666 ms** | hit=3,072 **read=37,438** | Hash Join |
| **(c)** `store_sales` → item → date_dim | 1.578 ms | hit=2,144 | Nested Loop |
| (d) 옵티마이저 자율선택 | 1.583 ms | — | — |

**휴리스틱이 맞았다.** 필터 비율 8.21% 인 `date_dim` 부터 몰면 **38배** 손해다 —
약한 필터로 시작하면 팩트 테이블 전체를 해시해야 하기 때문이다.
버퍼를 보면 더 분명하다: (a)·(c) 는 캐시 히트 2,144 로 끝나는데
(b) 는 **디스크에서 37,438 블록을 새로 읽는다**(`read=`).

> **주의 — `store_sales` 를 먼저 써도 빠르다.** `join_collapse_limit=1` 은 **조인 순서**를 고정할 뿐,
> 각 조인에서 어느 쪽을 inner/outer 로 둘지는 여전히 옵티마이저가 정한다.
> 그래서 "FROM 절 첫 테이블 = 드라이빙 테이블"이 아니다.
> 실제로 무엇이 드라이빙인지는 EXPLAIN 의 **가장 안쪽 노드**를 봐야 안다.
> (a)·(c) 는 FROM 절 첫 테이블이 다른데도 계획이 같고(buffers 2,144, Nested Loop),
> 가장 안쪽에서 `date_dim` 을 훑은 뒤 `item` 인덱스로 좁혀 들어간다 —
> 즉 **PostgreSQL 이 (c) 의 나쁜 순서를 알아서 되돌렸다.**
> 반면 (b) 는 되돌리지 못했다. `date_dim → store_sales` 를 먼저 붙이라고 못박으면
> 그 중간 결과가 이미 거대해져 되돌릴 여지가 없기 때문이다.
> §5 정정 목록 2번(`join_collapse_limit` 은 콤마 조인에 안 먹는다)과 같은 계열의 함정이다.

## T-6 | 5·6장 쿼리 다이어그램 — TPC-DS Star Join으로 연습

**여기서부터는 tpch 가 아니라 tpcds 데이터베이스를 쓴다.**
지금까지의 실습(T-1~T-5)은 tpch 만 준비하면 됐지만, T-6 은 별도 준비가 필요하다:

```bash
# tpcds 준비 (한 번만). tpch 와 다른 DB·다른 테이블이다.
./gradlew :tpcds:bootRun --args="generate --sales=1000000"     # store_sales 100만 건
./gradlew :tpcds:bootRun --args="schema --db=postgres"
./gradlew :tpcds:bootRun --args="load   --db=postgres"
./gradlew :tpcds:bootRun --args="index  --db=postgres"
```

건너뛰면 `relation "date_dim" does not exist` 로 실패한다
(랩이 실행 전에 확인해서 위 명령들을 안내해 준다).

tpcds q19(6-way 눈꽃송이 조인)를 종이에 다이어그램으로 그려본다:
store_sales가 루트(디테일), date_dim/item/customer/store가 마스터(하향 화살표),
필터는 `d_year=1998, d_moy=11`(date_dim), `i_manager_id=8`(item, 약 1/100 → 최강 필터 F).

```bash
./gradlew :tpcds:bootRun --args="run --db=postgres --query=q19_store_zip --explain=true"
```

계획에서 옵티마이저가 실제로 어떤 차원을 먼저 접근했는지 확인하고 다이어그램의 예측과 비교한다.

필터를 약화시키면 드라이빙이 바뀌는지 확인한다.
`docker exec -it tuninglab-postgres psql -U tuner -d tpcds` 로 접속 후:

```sql
\timing on

-- 원본: i_manager_id = 8 (약 1/100 → 최강 필터)
EXPLAIN (ANALYZE, BUFFERS)
SELECT i_brand_id, i_brand, i_manufact_id, i_manufact,
       sum(ss_ext_sales_price) AS ext_price
FROM date_dim, store_sales, item, customer, customer_address, store
WHERE d_date_sk = ss_sold_date_sk AND ss_item_sk = i_item_sk
  AND i_manager_id = 8 AND d_moy = 11 AND d_year = 1998
  AND ss_customer_sk = c_customer_sk AND c_current_addr_sk = ca_address_sk
  AND substr(ca_zip, 1, 5) <> substr(s_zip, 1, 5) AND ss_store_sk = s_store_sk
GROUP BY i_brand_id, i_brand, i_manufact_id, i_manufact
ORDER BY ext_price DESC, i_brand LIMIT 100;

-- 필터 약화: i_manager_id BETWEEN 1 AND 50 (약 1/2 로 느슨해짐)
-- 위 쿼리에서 'i_manager_id = 8' 을 'i_manager_id BETWEEN 1 AND 50' 으로만 바꿔 재실행
```

체크포인트: 필터가 약해지면 item 이 더 이상 드라이빙 후보가 아니게 되고,
date_dim 의 `d_year/d_moy` 조건이나 store_sales 전체 스캔으로 진입점이 옮겨가는가?
이것이 "필터 비율이 조인 순서를 결정한다"는 규칙의 tpcds 판 확인이다.

### 방법 1 — 스크립트로 한 번에 (권장)

```bash
./scripts/tpcds/t6-query-diagram.sh          # 기본 5회 측정
./scripts/tpcds/t6-query-diagram.sh 8
```

`i_manager_id` 필터만 1% → 100% 로 단계적으로 약화시키면서(나머지는 고정 — §T-0 원칙 ①)
**계획에서 가장 깊은 스캔 노드**(= 옵티마이저가 고른 진입점)와 조인 방식을 같이 뽑는다.
시간은 반복 최소값이다. 단발로 재면 **최강 필터 구간이 오히려 제일 느리게 나온다** —
아래 함정 항목을 보라.

### 참고: 실측 결과 (store_sales 200만, PostgreSQL 16.13, 4회 최소값)

| `i_manager_id` | item 행 | F(item) | 진입점(가장 깊은 스캔) | 조인 방식 | 시간(ms) |
|---|---|---|---|---|---|
| `= 8` | 196 | 1.0% | **Parallel Seq Scan on item** | Hash×2 NL×3 | **28.6** |
| `1~5` | 961 | 4.8% | Seq Scan on date_dim | Hash×1 NL×4 | 37.4 |
| `1~10` | 1,937 | 9.7% | Seq Scan on date_dim | Hash×2 NL×3 | 47.6 |
| `1~25` | 4,883 | 24.4% | Seq Scan on date_dim | Hash×3 NL×2 | 68.1 |
| `1~50` | 9,952 | 49.8% | Seq Scan on date_dim | Hash×4 NL×1 | 85.0 |
| `1~100` | 20,000 | 100% | Seq Scan on date_dim | Hash×4 NL×1 | 127.4 |

**다이어그램의 예측이 그대로 맞았다.** 필터가 1% 일 때만 옵티마이저가 item 에서 출발해
NL 로 store_sales 를 찌른다. 이때 쓰는 인덱스는 `store_sales_pkey (ss_item_sk, ss_ticket_number)`
의 선행 컬럼이다 — "가장 강한 필터 노드에서 내려가라"가 실재하는 경로로 나타난 것이다.

**전환은 생각보다 이르다.** 1% → 4.8% 사이에서 이미 진입점이 date_dim 으로 넘어간다.
그 뒤로는 NL 이 한 개씩 Hash 로 바뀌며 차원들이 차례로 Seq Scan 이 된다.
Tow 6장의 "필터 비율이 조인 순서를 정한다"는 **한 번에 뒤집히는 스위치가 아니라
차원 하나씩 항복하는 연속 과정**으로 관측된다.

**NL 진입을 강제로 막으면:**

| 필터 | 자연 계획 | NL 금지 | 배수 |
|---|---|---|---|
| `= 8` (1%) | 30.0 ms | 162.1 ms | **5.41x** |
| `1~10` (10%) | 47.6 ms | 168.3 ms | 3.53x |
| `1~100` (100%) | 124.4 ms | 242.3 ms | 1.95x |

> **자기 함정 ①** — "약한 필터 구간에서는 어차피 옵티마이저도 Hash 를 고르니 차이가 없을 것"
> 이라고 해석을 **먼저 써 두었다가** 측정에서 뒤집혔다. 무필터에서도 1.95x 손해가 난다.
> 이유는 위 표의 조인 방식 열에 이미 있었다 — 100% 구간에도 `NL×1` 이 남는다.
> date_dim(60행) → store_sales 를 `idx_ss_sold_date` 로 찌르는 그 하나다.
> **NL 은 사라지지 않고 개수만 줄어든다.** 손해 배수도 5.4x → 3.5x → 2.0x 로
> 줄어들 뿐 0 이 되지 않는다.

> **자기 함정 ②** — 처음 이 실습을 단발 `EXPLAIN ANALYZE` 로 돌렸을 때
> `i_manager_id=8` 이 **3,054 ms** 로 제일 느렸다(무필터는 148 ms). 계획은 옳았는데
> 콜드 캐시라 `I/O Timings: shared read=5,698 ms` 가 그대로 얹혔던 것이다.
> 그대로 믿었다면 "강한 필터가 오히려 손해"라는 정반대 결론을 쓸 뻔했다(§T-0 원칙 ④).

### 심화: 구동 테이블은 **몇 명이 들어갈지**도 정한다 (병렬 판정)

```bash
./scripts/tpch/t6-parallel-decision.sh          # 전부 (SF=0.5 에서 약 20초)
ONLY=13 ./scripts/tpch/t6-parallel-decision.sh  # ①③만
ROUNDS=5 ./scripts/tpch/t6-parallel-decision.sh
```

2003년에 병렬 쿼리는 이 책들의 주제가 아니었다. 그런데 Tow 6장의 "어느 테이블로 들어가느냐가
계획을 결정한다"가 병렬에도 그대로 적용되고, **축이 하나 더 붙는다.** SF=10(lineitem 6천만)
실행 로그에서 셋이 한꺼번에 드러나 이 절을 만들었다. 셋 다 **행을 더 읽어서 느린 게 아니라
프로세스를 어떻게 나눌지 판정하는 데서** 느려진 경우다.

**① q13 은 완전히 직렬이다 — 병렬 경로가 없어서가 아니라 비용이 거절해서다**

계획에 `Gather` 가 하나도 없다. 손잡이를 **하나씩** 켜서 범인을 분리했다(§T-2 심화 1 의 교훈 —
한꺼번에 켜면 어느 것이 범인인지 알 수 없다):

| 설정 | 워커 | 총비용 |
|---|---|---|
| 기본 | 직렬 | 33,506 |
| `parallel_setup_cost=0` | **여전히 직렬** | 33,506 |
| `min_parallel_table_scan_size=0` | **여전히 직렬** | 33,506 |
| `parallel_tuple_cost=0` | **3** | 25,172 |

`parallel_tuple_cost` 단독으로 뒤집힌다. PG16 의 `Parallel Hash Right Join` + `Partial/Finalize
HashAggregate` 경로는 **존재한다.** 거절한 것은 비용이다.

산수가 명확하다. `GROUP BY c_custkey` 는 고객이 워커 청크에 흩어져 있어 **부분 집계가 줄여 주지
못한다** — 워커마다 전체 그룹을 만들어 Gather 로 올린다. SF=0.5 에서 75,000 × 3 = 225,000행,
`parallel_tuple_cost=0.1` 이면 그것만 **22,500** 으로 직렬 계획 전체(33,506)와 맞먹는다.

| | min (3회) |
|---|---|
| 기본 (직렬) | **506.4 ms** |
| `parallel_tuple_cost=0` (병렬 3) | **243.8 ms** |

**2.08배. 플래너의 판정이 틀렸다.** 그리고 그룹 수는 규모에 비례하므로 — SF=10 이면 Gather 통과
행이 600만, 비용 60만 — **데이터를 더 넣어도 저절로 병렬이 되지 않는다.** 규모를 키울수록 더
확실하게 직렬을 고른다. 전역으로 낮추면 모든 쿼리의 판정이 움직이므로, 이 모양(고카디널리티
`GROUP BY`)을 만났을 때 **세션 단위로** 낮추는 것이 안전한 쓰임이다.

**② 워커 수를 정한 것은 제일 큰 테이블이 아니라 구동 스캔이다**

q05 는 lineitem 을 만지면서 `Workers Planned: 1` 이다. 짐작하지 않고, 계획에 나오는 병렬 스캔
대상마다 `parallel_workers` 를 박아 **어느 테이블이 전체 병렬도를 움직이는지** 확인한다:

| 테이블 | 크기 | 자체 워커 | 이걸 4로 박으면 |
|---|---|---|---|
| customer | 14 MB | 1 | **4** ← 구동 |

| | 워커 | min |
|---|---|---|
| 기본 | 1 | 138.5 ms |
| `ALTER TABLE customer SET (parallel_workers=4)` | 4 | **91.3 ms** |

**해시 조인의 병렬도는 구동(바깥) 경로에서 상속된다.** 그래서 조인 트리에 lineitem 이 있어도,
맨 바깥 스캔이 작으면 그 크기가 전체 병렬도의 상한이 된다. 워커 수는 테이블 크기로 정해진다 —
`8MB→1, 24MB→2, 72MB→3`(`min_parallel_table_scan_size × 3ⁿ`). SF=10 에서 q05·q09 의 구동 스캔은
supplier(17MB)라 둘 다 1개였다. **작은 테이블 하나에 박은 값이 계획 전체를 움직인다.**

**③ q18 — 하위 집계가 프로세스마다 통째로 재실행된다**

```
Seq Scan on lineitem lineitem_1  (actual rows=3000491 loops=4)
```

`Parallel Seq Scan` 이 아니고 `loops=4` 다. 리더와 워커가 **각각** 전체를 훑고 각자 해시 집계를
만든다. 병렬이 붙었는데 일이 4배가 됐다.

왜 병렬이 안 되나 — `GROUP BY l_orderkey` 는 **감소율이 4.0:1 밖에 안 된다**(300만 행 → 75만
그룹). ①과 같은 산수로 Gather 에 올릴 이득이 없고, 그래서 이 노드는 병렬 구역 안의 **비병렬
해시 쪽**에 놓여 프로세스마다 재실행된다. 행 수로도 인덱스로도 안 보이고 **`loops` 로만 보인다.**

**④ 그래서 work_mem 이 이번엔 답이 아니다**

그룹당 바이트를 실측했다(지난번 30배 틀린 산수를 반복하지 않으려면 재야 한다) —
75만 그룹에 294,929kB = **그룹당 403 바이트**. 키 8바이트만 생각하면 50배 틀린다.

| lineitem 행수 | 그룹 수 | 프로세스당 | ×프로세스 수 |
|---|---|---|---|
| 3,000,491 | 750,122 | 0.28 GB | 1.13 GB |
| 30,004,910 | 7,501,227 | 2.82 GB | 11.26 GB |
| 60,009,820 | 15,002,455 | **5.63 GB** | **22.52 GB** |

③에서 본 대로 이 집계는 프로세스마다 만들어지므로 오른쪽 열이 실제 요구량이다. SF=10 실행에서
`Batches: 85 / Disk Usage: 2,356,056kB` 가 **워커마다** 찍히고 temp write 가 30.5GB 였던 것이
이것이다. §T-7 의 `t7-complex-sql.sh` 에서 4GB 가 몇 시간을 몇 분으로 바꾼 것과는 **성격이 다른
병이다** — 거기서는 한 노드가 한 번 넘친 거였고, 여기서는 같은 일을 N번 한다.

**⑤ 처방: 하위 집계를 한 번만 계산한다 — 그리고 이득이 두 갈래로 온다**

| | ms |
|---|---|
| 원본 q18 (하위 집계 4중 실행) | 1,650.3 |
| 하위 집계를 한 번만 (임시 테이블 37행) | 1,537.9 |
| 같은 것 + `parallel_tuple_cost=0` (①의 손잡이) | 1,512.5 |
| + 그걸 조인하는 본 쿼리 | **0.4** |

본 쿼리가 0.4ms 인 것이 핵심이다. 계획을 같이 찍어 확인했다 — `Nested Loop` 3개에
`Index Scan using orders_pkey / customer_pkey / lineitem_pkey`. 이득은 둘이다:

- **(가) 중복이 사라진다** — ③의 `loops` 배수만큼. 넘치는 규모에서 지배적이다.
- **(나) 계획이 바뀐다** — 하위 집계 결과가 테이블이 되면 옵티마이저가 **그 행수를 안다.**
  37행뿐이라는 걸 알면 lineitem 을 훑는 대신 인덱스로 찔러 들어간다. 추정치로 때려 맞추던
  서브쿼리가 실측치가 된 것 — §T-1 의 "통계가 인덱스보다 중요했다"와 같은 자리다.

> **SF=0.5 에서는 합계 이득이 1.07배뿐이다. 그 이유가 이 절의 마지막 교훈이다.**
> **중복은 넘치기 전까지 병렬에 가려진다** — N개가 동시에 하니 벽시계로는 1배처럼 보인다.
> 넘치는 순간 N개가 디스크 대역폭을 나눠 쓰면서 한꺼번에 드러나 계단처럼 뛴다.
> ③의 `Batches`/`Disk Usage` 와 ④의 표로 **자기 규모가 어느 구간인지** 먼저 판정할 것.
> 그리고 ①과 ③이 여기서 만난다 — 떼어 낸 하위 집계도 고카디널리티 `GROUP BY` 라 그대로 두면
> 직렬로 돈다. **③의 처방이 남긴 비용은 ①의 그 문제다.**

> **SF=0.5 는 방향만 보이는 규모다.** 그래서 스크립트는 각 절이 판정에 쓴 지표를 같이 찍는다 —
> Gather 통과 행 수(①) / 구동 테이블 크기(②) / `loops`(③) / 그룹당 바이트(④). 수치가 작아도
> 그 지표로 자기 환경을 판정할 수 있게 하기 위해서다. EXPLAIN 에서 볼 자리는 네 군데다:
> **`Workers Planned` / `Parallel` 접두사 / `loops=` / `Batches`**.

## T-7 | 7장 복잡한 쿼리 — 아우터 조인의 필터 위치, NOT IN vs NOT EXISTS, UNION 함정

tpch q13이 교과서 예제다. `o_comment NOT LIKE ...` 필터가 **ON 절**에 있다:

```sql
-- (a) 원본: 필터가 ON 절 → 주문 없는 고객도 보존 (정답)
SELECT c_custkey, count(o_orderkey) FROM customer
LEFT JOIN orders ON c_custkey = o_custkey AND o_comment NOT LIKE '%special%requests%'
GROUP BY c_custkey;
-- (b) 필터를 WHERE 로 이동 → 아우터 조인이 사실상 이너 조인으로 변질 (행수 비교!)
SELECT c_custkey, count(o_orderkey) FROM customer
LEFT JOIN orders ON c_custkey = o_custkey
WHERE o_comment NOT LIKE '%special%requests%'
GROUP BY c_custkey;
```

NOT IN의 NULL 함정(책 7장):

```sql
SELECT count(*) FROM customer WHERE c_custkey NOT IN (SELECT o_custkey FROM orders);
SELECT count(*) FROM customer c WHERE NOT EXISTS
  (SELECT 1 FROM orders o WHERE o.o_custkey = c.c_custkey);
-- 계획(Anti Join 여부)과 시간 비교. o_custkey가 nullable이라면 결과 자체가 달라진다
```

UNION vs UNION ALL(Millsap 12장 사례4와 동일 주제 — 6.5시간→10.9초):

```sql
EXPLAIN ANALYZE SELECT l_orderkey FROM lineitem WHERE l_shipmode='AIR'
UNION     SELECT l_orderkey FROM lineitem WHERE l_shipmode='RAIL';   -- 거대한 중복제거 정렬
EXPLAIN ANALYZE SELECT l_orderkey FROM lineitem WHERE l_shipmode='AIR'
UNION ALL SELECT l_orderkey FROM lineitem WHERE l_shipmode='RAIL';   -- 정렬 없음
```

### tpcds 판 — 스크립트로 세 함정을 한 번에

```bash
./scripts/tpcds/t7-complex-sql.sh          # 기본 3회 측정
./scripts/tpcds/t7-complex-sql.sh 5
```

### 참고: 실측 결과 (store_sales 200만, PostgreSQL 16.13)

**① 아우터 조인의 필터 위치** — "매출이 있으면 이익 나는 건만, 없으면 없는 대로"

| | 결과 행수 | 계획 노드 |
|---|---|---|
| (a) 필터가 `ON` 절 | 1,006,740 | `Parallel Hash **Right** Join` |
| (b) 필터가 `WHERE` 절 | 1,006,571 | `Parallel Hash Join` |

169 행이 조용히 사라졌다. 내역까지 확인된다 — 매출 자체가 없는 고객 73 명,
매출은 있으나 전부 이익 ≤ 0 인 고객 96 명.
`WHERE s.ss_net_profit > 0` 은 아우터 조인이 채운 NULL 행을 전부 탈락시키고,
옵티마이저는 그것을 알고 **아우터 조인 자체를 이너로 되돌린다**(join strength reduction).
그래서 **핵심 증거는 시간이 아니라 노드 이름의 `Right` 가 사라진 것**이다.
에러도 경고도 없으므로 행수를 세지 않으면 영원히 모른다.

**② NOT IN vs NOT EXISTS**

| | 계획 | 시간 |
|---|---|---|
| `NOT IN` | `hashed SubPlan` | 377.4 ms |
| `NOT EXISTS` | `Nested Loop Anti Join` | 47.4 ms |

**8.0x.** `NOT IN` 이 Anti Join 으로 변환되지 못하는 이유는 성능이 아니라 의미론이다 —
서브쿼리에 NULL 이 하나라도 있으면 `NOT IN` 은 전체를 UNKNOWN 으로 만들어야 하고,
컬럼이 nullable 인 이상 옵티마이저는 그 가능성을 배제할 수 없다.
스크립트가 실제로 NULL 을 한 건 넣어서 확인한다:

| | 결과 |
|---|---|
| NULL 0건, `NOT IN` | 73 행 |
| NULL **1건**, `NOT IN` | **0 행** ← 200만 건 중 단 1건이 답을 전부 지웠다 |
| NULL 1건, `NOT EXISTS` | 73 행 (영향 없음) |

> `NOT IN` 은 느린 게 문제가 아니라 **틀릴 수 있는 것**이 문제다.
> 느린 것은 그 위험을 감수하느라 치르는 대가일 뿐이다.

**③ UNION vs UNION ALL** — 여기서는 tpch 판의 설명을 **한 단계 정정해야 한다.**

| 경우 | | 행수 | 시간 |
|---|---|---|---|
| (가) 분기가 겹침<br>`ss_customer_sk`, store 1 vs 2 | `UNION` | 44,750 | 208.8 ms |
| | `UNION ALL` | 332,530 | 145.2 ms |
| (나) 분기가 서로소<br>`(ss_item_sk, ss_ticket_number)` | `UNION` | 332,530 | 307.6 ms |
| | `UNION ALL` | 332,530 | 148.2 ms |

(가)에서는 **행수가 다르다.** `UNION ALL` 로 바꾸면 답이 바뀐다.
`UNION → UNION ALL` 은 무조건 하는 치환이 아니고, 쓸 수 있는 조건은
**분기들이 서로소임을 사람이 알고 있을 때**뿐이다.
(나)가 그 경우이고, 거기서 중복 제거는 순수한 낭비이며 그 값이 **2.08x** 다.
옵티마이저는 서로소임을 알 방법이 없어 (나)에서도 성실하게 `HashAggregate` 를 돌린다.
Millsap 12장의 6.5시간 → 10.9초 사례가 정확히 (나) 유형이다.

**④ `work_mem` 임계치를 처음에 30배 틀렸다 — 그리고 "유출"과 "계획 붕괴"는 다른 병이다**

(나)를 대규모(2,880만 행)에서 돌리면 몇 시간이 걸린다. 처음에는 "이 정도 규모에서나
`work_mem` 이 듣기 시작한다"고 200만 행 측정값(64MB·4GB 동일)만 보고 어림잡아 "1.5억 행
이후"라고 적었는데 **30배 틀렸다 — 실제 전환점은 약 457만 행이다.** 이 형상의
`HashAggregate` 가 200만 행에 28.7MB 를 쓰므로 `2,000,000 × 64 / 28.7 ≈ 457만`이 맞는
계산이고, 어림수만 썼지 나눗셈을 실제로 하지 않은 것이 원인이었다.

그런데 **몇 시간이 걸린 진짜 원인은 그 전환점이 아니라 ②(`NOT IN`)였다.** `work_mem`
이 부족하면 PostgreSQL 은 `hashed SubPlan` 을 디스크로 흘리는 게 아니라 **아예 포기하고**
평범한 `SubPlan`(바깥 행마다 서브쿼리 재실행)으로 떨어진다 — 비용이 디스크 I/O 만큼이
아니라 **곱셈으로** 뛴다.

| `work_mem` (200만 행) | 서브플랜 | 시간 |
|---|---|---|
| ≥ 32MB | `hashed SubPlan` | 약 1초 |
| ≤ 30MB | `SubPlan`(재실행으로 추락) | 180초 초과 |

전환점은 서브쿼리 추정 행수 × 약 17바이트다. 2,880만 행(10배 규모)에는 **약 4.9GB** 가
필요한데 기본값 `work_mem=4MB`(또는 흔한 기본값 64MB)로는 한참 부족해서 몇 시간이 걸린 것이다.

→ 교훈 둘. 첫째, **"이 규모에서 효과 없음"을 "일반적으로 중요하지 않음"으로 일반화하면
안 된다** — 임계치를 넘는 순간 계단처럼 뛰는 값은 평소에 0이어도 위험도가 0이 아니다.
둘째, **유출(느려짐, `Batches>1`/`Disk Usage` 로 보임)과 계획 붕괴(곱셈으로 뛰며 그 지표에
아무것도 남기지 않음)는 다른 종류의 문제**라, 전자의 지표만 보고 있으면 후자는 영영 못 찾는다.
`DIAG=1 ./scripts/tpcds/t7-complex-sql.sh` 가 이 점검을 대신한다.

## T-8 | 9장 조인키+필터 결합 인덱스 (Merged Join and Filter Index)

책: 외래키와 필터 컬럼의 결합 인덱스는 테이블 접근 전에 인덱스 수준에서 행을 버린다.

§T-1에서 본 q03 계획을 다시 보면, lineitem 접근이 전체 LIO의 60%를 쓰고 있었다.
`Index Scan using lineitem_pkey` 에 `Rows Removed by Filter: 4` 가 붙어 있는데,
조인키로 찾은 lineitem 을 힙에서 꺼낸 뒤 `l_shipdate` 조건으로 대부분 버린다는 뜻이다.
조인키 + 필터를 한 인덱스에 합치면 힙에 가기 전에 버릴 수 있다.

### 방법 1 — 스크립트로 한 번에 (권장)

```bash
./scripts/tpch/t8-combined-index.sh          # 기본 6라운드
./scripts/tpch/t8-combined-index.sh 10       # 10라운드
```

세 가지 인덱스 상태(기본 / 결합 / 커버링)의 **lineitem probe 노드 변화**를 나란히 보여준 뒤,
네 조건을 **한 라운드 안에서 교차 측정**해 시간을 비교한다.
(조건별로 몰아서 재면 시간대 드리프트를 조건 차이로 착각한다 — §T-0 원칙 6)

### 방법 2 — 직접

```bash
# ① 개선 전 측정
./gradlew :tpch:bootRun --args="run --db=postgres --query=q03 --explain=true"
```

```sql
-- ② psql 에서 결합 인덱스 생성
CREATE INDEX idx_li_orderkey_shipdate ON lineitem (l_orderkey, l_shipdate);
ANALYZE lineitem;
```

```bash
# ③ 재측정 → BUFFERS 와 시간 비교
./gradlew :tpch:bootRun --args="run --db=postgres --query=q03 --explain=true"
```

계획에서 `Index Cond` 에 `l_shipdate` 조건까지 올라갔는지 확인한다.
올라갔다면 힙 접근 자체가 줄어든 것이고, `Rows Removed by Filter` 가 크게 감소한다.

```sql
DROP INDEX idx_li_orderkey_shipdate;   -- 실험 후 정리
```

### 참고: 실측 결과 (SF=0.5, PostgreSQL 16.13, 6라운드 교차 측정)

§T-5에서 지목한 지점 — lineitem probe 한 노드가 전체 LIO의 60%(301,369 buffers) — 를
결합 인덱스로 실제로 공략한 결과다.

**계획이 바뀐 자리 (이 실습의 핵심)**

```
[전] ->  Index Scan using lineitem_pkey on lineitem (rows=0, loops=74024)
           Index Cond: (l_orderkey = orders.o_orderkey)
           Filter: (l_shipdate > '1995-03-15'::date)     ← 힙에서 꺼낸 뒤 버림
           Rows Removed by Filter: 4
           Buffers: shared hit=301369

[후] ->  Index Scan using idx_li_orderkey_shipdate on lineitem (rows=0, loops=74024)
           Index Cond: ((l_orderkey = orders.o_orderkey)
                        AND (l_shipdate > '1995-03-15'::date))   ← 인덱스에서 걸러냄
           Buffers: shared hit=228320
```

`l_shipdate` 가 `Filter` → `Index Cond` 로 올라갔고 **`Rows Removed by Filter` 행 자체가 사라졌다.**
책 9장이 말한 "테이블 접근 전에 인덱스 수준에서 버린다"가 그대로 재현된다.

**측정값** (라운드마다 인덱스 상태를 바꿔가며 6회 교차 측정, 워밍업 후)

| 조건 | lineitem probe buffers | 총 buffers | min | median |
|---|---|---|---|---|
| ① NL, 결합 인덱스 없음 | 301,369 | 500,750 | 407.2 ms | 433.3 ms |
| ② NL + 결합 인덱스 | **228,320** | 427,701 | **313.0 ms** | **330.6 ms** |
| ③ NL + 커버링 인덱스 | 224,993 | 424,389 | 292.8 ms | 333.7 ms |
| ④ Hash (인덱스와 무관) | — | 77,016 | 321.9 ms | 360.6 ms |

③은 `INCLUDE (l_extendedprice, l_discount)` 를 더해 `Index Only Scan`(`Heap Fetches: 0`)이 된 것.

**결론 1 — NL 이 Hash 를 다시 이겼다.**
①에서 NL 은 Hash 보다 느렸는데(407 vs 322), ②에서 역전한다(313 vs 322).
§T-3·§T-5에서 "이 장비에서는 Hash 가 낫다"고 판정났던 q03 이,
**인덱스 하나로 판정이 뒤집힌 것**이다. 조인 방식의 우열은 고정된 성질이 아니라
**어떤 접근 경로를 쓸 수 있느냐의 함수**임을 보여준다.

**결론 2 — 절감분은 전부 힙 접근에서 나왔고, 거기서 멈춘다.**
줄어든 73,049 buffers 는 전부 lineitem probe 노드 몫이다(전체 감소분과 정확히 일치).
그런데 ③의 커버링 인덱스로 힙 접근을 **0으로** 만들어도 3,327 buffers 밖에 더 줄지 않는다.
남은 224,993 은 **74,024번의 B-tree 하강 그 자체**이고, 이것이 NL 의 하한이다.

> 74,024 probe × 약 3 buffers(루트→브랜치→리프) ≈ 222,000.
> 실측 224,993 이 이 값에 거의 정확히 수렴한다.

②→③의 이득(min 20ms)에 비해 인덱스는 90MB → 135MB 로 1.5배 커진다.
**커버링까지 갈 필요는 없다** — ②에서 멈추는 것이 옳은 판단이다.

> **이 결론의 적용 범위는 tpch·lineitem 이다.** 아래 tpcds 판에서는 정반대로
> 커버링이 결합 인덱스를 다시 4.1배 이긴다(`Heap Fetches: 0`). 팩트 행이 넓으면
> 힙 한 페이지에서 얻는 유효 행이 적어 커버링 이득이 커지기 때문이다.
> 여기서 "커버링은 대개 과하다"는 **일반 규칙이 아니라 이 테이블에서의 관측**이다.

**결론 3 — buffers 최소가 시간 최소가 아니다(§T-3의 재확인).**
Hash 는 buffers 가 77,016 으로 ②의 5.6배나 적은데도 더 느리다.
순차 스캔 61,235 페이지를 읽고 해시 테이블을 짓는 CPU 비용을 `buffers` 가 세지 않기 때문이다.

**측정 위생 메모.** 이 절의 수치는 처음에 잘못 냈다가 고친 것이다.
조건별로 나눠서 batch 측정했을 때는 "커버링+NL 284ms vs Hash 310ms"로 나와
③이 명확히 이긴 것처럼 보였는데, **같은 라운드 안에서 교차 측정하니 ②③④가 훨씬 가까웠다.**
컨테이너 환경의 시간대 드리프트가 조건 간 차이(±10%)보다 컸던 것이다.
§T-0 이 말한 "단발 측정을 성능 지표로 쓰지 않는다"가 조건 비교에도 그대로 적용된다 —
**비교할 조건들은 반드시 교차(interleave)해서 재야 한다.**

### 이어서: orders probe 에도 같은 기법을 적용한다

②를 적용하고 나면 병목이 옮겨간다. lineitem probe 가 228,320 으로 줄면서
이번엔 **orders probe 가 197,553 buffers 로 전체의 46%** 를 차지한다.
노드를 보면 §T-8 도입부와 똑같은 모양이다.

```
->  Index Scan using idx_orders_custkey on orders (rows=5, loops=15183)
      Index Cond: (o_custkey = customer.c_custkey)
      Filter: (o_orderdate < '1995-03-15'::date)    ← 또 힙에서 꺼낸 뒤 버림
      Rows Removed by Filter: 5                      ← 10건 꺼내 5건 버림 (낭비율 50%)
      Buffers: shared hit=197553
```

probe 당 약 13 buffers(= 3 하강 + 10 힙)로, lineitem(약 3)보다 **힙 낭비 비중이 훨씬 크다.**
같은 처방을 적용한다.

```sql
CREATE INDEX idx_ord_custkey_orderdate ON orders (o_custkey, o_orderdate);
ANALYZE orders;
```

**그런데 여기서 실습의 핵심이 나온다 — 만들어도 옵티마이저가 쓰지 않는다.**

```
->  Index Scan using idx_orders_custkey on orders   ← 여전히 좁은 인덱스
      Filter: (o_orderdate < '1995-03-15'::date)     ← Filter 그대로
```

추정 비용을 보면 이유가 보인다. 둘의 차이가 **1.8% 밖에 안 된다.**

| 인덱스 | 크기 | 추정 비용 |
|---|---|---|
| `idx_orders_custkey (o_custkey)` | 6,816 kB | `cost=0.42..1.70` ← 선택됨 |
| `idx_ord_custkey_orderdate (o_custkey, o_orderdate)` | 23 MB | `cost=0.42..1.73` |

`o_orderdate < '1995-03-15'` 의 선택도가 **48.7%** (거의 절반)라 필터로서 약하고,
`random_page_cost=1.1` 에서는 힙 접근이 거의 공짜로 계상되어 **절약분이 비용 모델에 잡히지 않는다.**
반면 넓은 인덱스의 큰 크기는 그대로 비용에 반영된다. 그래서 근소한 차이로 좁은 쪽이 이긴다.

`random_page_cost` 를 올려도 해결되지 않는다 — 1.5 이상에서는 결합 인덱스로 갈아타는 게 아니라
**NL 자체를 포기하고 Parallel Hash Join + Seq Scan 으로 계획이 통째로 바뀐다.**

```sql
-- 좁은 인덱스는 결합 인덱스의 선행 부분집합이므로 중복이다. 지워야 쓰인다.
DROP INDEX idx_orders_custkey;
```

```
->  Index Scan using idx_ord_custkey_orderdate on orders (rows=5, loops=15183)
      Index Cond: ((o_custkey = customer.c_custkey)
                   AND (o_orderdate < '1995-03-15'::date))
      Buffers: shared hit=119766        ← 197,553 → 119,766 (-39.4%)
```

**측정값** (8라운드 교차, 상태당 2회씩 n=16)

| 단계 | orders probe | lineitem probe | 총 buffers | min | median |
|---|---|---|---|---|---|
| ① 원본(인덱스 세트만) | 197,553 | 301,369 | 500,750 | 400.3 ms | 418.1 ms |
| ② + lineitem 결합 | 197,553 | 228,320 | 427,701 | 287.8 ms | 332.1 ms |
| ③ + orders 결합(좁은 것 제거) | **119,766** | 228,320 | **349,914** | **267.5 ms** | **291.4 ms** |

①→③ 으로 총 buffers 30.1% 감소, median 30.3% 단축.

**결론 4 — 인덱스를 만드는 것과 옵티마이저가 그것을 쓰는 것은 별개다.**
`(A)` 와 `(A, B)` 가 함께 있으면 PostgreSQL 은 **더 작다는 이유로 좁은 쪽을 계속 고른다.**
`(A)` 는 `(A, B)` 의 선행 부분집합이라 기능적으로 중복인데도 그렇다.
넓은 인덱스를 만들었다면 **좁은 쪽을 반드시 지워야** 한다 — 안 그러면
디스크만 더 쓰고 계획은 그대로인, 최악의 조합이 된다.

> 좁은 인덱스를 지워도 안전한가? `(o_custkey, o_orderdate)` 는 `(o_custkey)` 로 하는
> 모든 검색을 선행 컬럼 검색으로 그대로 처리한다(§T-2의 B-tree 왼쪽 접두 규칙).
> q05·q13·q18 의 `o_custkey` 조인도 영향받지 않는다.

**결론 5 — 이번엔 비용 모델이 절약분을 과소평가했다.**
§T-3에서는 `buffers` 만 보고 판단하면 틀린다고 했는데(Hash 가 buffers 는 적지만 느림),
여기서는 정반대다. 15,183 loops × 5건씩 총 76,000회의 힙 접근을 아끼는데
비용 모델은 이를 0.03 으로 계상했다. **`buffers` 도 비용 추정도 단독으로는 신뢰할 수 없고,
실측만이 판정한다** — §T-0이 문서 맨 앞에 있는 이유다.

**DML 비용 확인 (인덱스는 공짜가 아니다).** 조회 이득과 맞바꾼 쓰기 비용을 잰다:

```bash
./scripts/pgbench/t8-dml-cost.sh              # 전부 (scale=10 에서 약 20분)
ROUNDS=3 SECS=20 ./scripts/pgbench/t8-dml-cost.sh
ONLY=2 ./scripts/pgbench/t8-dml-cost.sh       # fillfactor 절만
```

pgbench_lab 이 없으면 만들고 `-s 10`(accounts 100만)으로 적재한다.

**① 어떤 인덱스가 떨어뜨리는가 — 개수의 문제가 아니다**

pgbench 의 tpcb-like 는 `pgbench_accounts` 의 `abalance` **만** UPDATE 한다. HOT(Heap Only
Tuple)은 *인덱스에 들어 있는 컬럼을 하나도 안 건드리고* 같은 페이지에 새 버전을 놓을 수 있을 때
인덱스를 갱신하지 않는다. 그래서 인덱스마다 성질이 다르다:

| 조건 | TPS | HOT 비율 | UPDATE당 WAL | 그중 FPI 제외 | 인덱스 |
|---|---|---|---|---|---|
| ① 기준 (기본키만) | 4,970 | 68.0% | 3,417 B | **373 B** | 21 MB |
| ② + `(filler)` — 갱신 안 되는 컬럼 | 4,876 | **67.5%** | 3,517 B | 424 B | 29 MB |
| ③ + `(abalance)` — 갱신되는 컬럼 | 4,935 | **0.0%** | 3,686 B | 473 B | 29 MB |
| ④ 문서의 3개 전부 | 4,742 | 0.0% | 4,422 B | **651 B** | 49 MB |

②와 ③은 **인덱스 개수가 같다.** 그런데 ②는 HOT 비율이 안 움직이고 ③은 0% 로 무너진다.
`filler` 는 갱신되지 않으므로 HOT 을 깨지 않기 때문이다. **"인덱스를 늘리면 느려진다"가 아니라
"갱신되는 컬럼을 인덱스에 넣으면 깨진다"** 가 맞는 문장이다.

다만 ②도 공짜는 아니다(373 → 424 B). 기준선에서 **이미 HOT 이 아니던 몫**에 대해서는
그 인덱스도 갱신 대상이다. **깨뜨리는 것과 얹히는 것은 다르고, 둘 다 있다.**
(이 표에서는 그 몫이 32% 다. 다만 **그 값은 설정이 아니라 측정 조건이 정한다** — 바로 아래 ②를 보라.)
④는 ③에 둘을 더 얹은 것인데, 한 번 HOT 이 깨지면 그 행의 **모든** 인덱스가 새 엔트리를 받으므로
②에서 조금이던 `(filler)` 의 몫이 온전히 붙는다 — 373 → 651 B, **1.75배.**

> **FPI 를 왜 따로 떼는가.** 체크포인트 직후 각 페이지의 첫 변경은 전체 페이지 이미지(8KB)를
> WAL 에 통째로 싣는다. 처음 쟀을 때 ②가 3,037 B 였다가 다시 재니 432 B 가 나왔는데, 원인이
> 그것이었다 — 체크포인트가 측정 구간에 걸리느냐로 6배가 흔들린다. 스크립트는 측정 직전에
> `CHECKPOINT` 를 한 번 돌려 모든 조건을 같은 지점에서 출발시키고, FPI 몫(여기서는 WAL 의 약
> 90%)을 빼고 보고한다. **빼기 전 숫자로는 조건 차이가 안 보인다.**

**② HOT 의 다른 전제 — 같은 페이지에 빈자리**

| fillfactor (인덱스 없음) | TPS | HOT 비율 | UPDATE당 WAL |
|---|---|---|---|
| 100 (pgbench 기본값) | 4,894 | 67.5% | 3,467 B |
| 90 | 4,880 | **100.0%** | 2,969 B |
| 70 | 4,799 | 100.0% | 2,866 B |

**공간을 주고 쓰기를 산다.** 그리고 이 축에는 **포화가 있다** — 90 에서 HOT 이 다 올라가면
70 까지 더 내줘도 사 올 것이 없다. 이 표가 ①의 기준선도 설명한다: ①의 HOT 이 100% 가 아닌 것은
`fillfactor=100` 때문이고, 그래서 ②의 `(filler)` 가 완전히 공짜가 아니었다.
**fillfactor 를 먼저 고치면 ②의 비용도 같이 사라진다 — 두 축은 독립이 아니다.**

> **⚠️ 기준선 HOT 을 상수로 읽지 마라 — 68% 는 이 실행의 값일 뿐이다.**
> `fillfactor=100` 은 필요조건이지 그 숫자를 정하는 값이 아니다. 실제로 정하는 것은
> **페이지당 갱신 횟수 = tps × SECS ÷ 힙 페이지 수** 다. 같은 페이지를 여러 번 쳐야
> (a) 첫 변경만 FPI 가 되어 FPI 몫이 내려가고, (b) 페이지 안에 죽은 튜플 자리가 생겨
> HOT 이 산다. 한 변수가 두 지표를 같이 움직인다.
>
> | 조건 | 페이지당 갱신 | 기준선 HOT | UPDATE당 WAL | FPI 몫 |
> |---|---|---|---|---|
> | scale=10, SECS=6 | 0.88회 | 42.0% | 6,132 B | 94.8% |
> | scale=10, SECS=45 | 6.6회 | **89.1%** | 1,421 B | **71.8%** |
> | scale=2000, SECS=12 | **0.004회** | **0.1%** | 16,084 B | **~100%** |
>
> 마지막 줄이 실제로 나온 실행이다. 거기서는 `FPI 제외` 열이 **음수**(-338 B)로 찍혔다.
> `wal_fpi` 는 장수이지 바이트가 아니고, PostgreSQL 은 FPI 에서 페이지의 빈 공간을 떼고
> 싣기 때문에 `wal_fpi × 8192` 는 **상한**이다. FPI 가 거의 전부면 뺄셈이 '거의 같은 두 수의 차'가
> 되어 그 과대평가분만 남는다. UPDATE 당 FPI 2장(16,384 B)이 곧 전체 WAL(16,084 B)이었다 —
> 갱신이 흩어져 매번 새 힙 페이지 + 새 인덱스 리프를 건드렸다는 뜻이다.
>
> **짧게 재면 ①의 표가 거꾸로 나온다.** 같은 scale=10 에서 `SECS` 만 바꿔 본 `FPI 제외` 열:
>
> | SECS | 페이지당 갱신 | ① 기준 | ② +filler | ③ +abalance | ④ 3개 |
> |---|---|---|---|---|---|
> | 6 | 0.88회 | 319 B | 403 B | **377 B** | 481 B |
> | 45 | 9.2회 | 401 B | 417 B | **571 B** | 800 B |
>
> `SECS=6` 에서는 ③(HOT 을 깨는 인덱스)이 ②(안 깨는 인덱스)보다 **싸게** 나온다 —
> 이 실습이 말하려는 것과 정반대다. `SECS=45` 에서는 401 → 417 → 571 → 800 으로
> 단조 증가하고, **얹히는 비용(+4%)과 깨뜨리는 비용(+42%)이 분리되어 보인다.**
> 그래서 기본 `SECS` 를 45 로 올렸고, 페이지당 갱신이 5회에 못 미치면 스크립트가
> 필요한 `SECS` 를 역산해서 알려준다.
>
> **그래서 이 실습은 큰 scale 에서 돌리면 안 된다.** 시간도 문제다 — `measure()` 가 매번
> `VACUUM FULL` 로 테이블을 다시 쓰고 `ROUNDS=2` 면 **30회** 호출된다. 실측 61 MB/s 로
> scale=2000(약 30GB)을 외삽하면 회당 8.4분, 전체 4시간이 넘는다(실제 실행과 일치했다).
> 스크립트에 규모 가드를 넣었다: 예상이 30분을 넘으면 중단하고 예상 시간과 권장 설정을
> 알려준다(`FORCE=1` 로 넘길 수 있다). 표에도 `FPI 몫`과 `페이지당 갱신` 을 같이 찍는다.

**③ 그런데 TPS 로는 이 비용이 안 잡힌다**

"부하를 올려 병목을 옮기면 드러날 것"이라는 가설로 클라이언트를 훑었다. **빗나갔다.**

| 동시 클라이언트 | 기준 | 인덱스 3개 | 배수 | 기준 자체의 편차 |
|---|---|---|---|---|
| 8 | 4,859 | 4,545 | 0.94x | ±4% |
| 16 | 3,922 | 3,731 | 0.95x | ±3% |
| 32 | 3,787 | 3,601 | 0.95x | ±1% |
| 64 | 3,618 | 3,431 | 0.95x | ±5% |

네 번 돌렸는데 8~32 의 배수는 회차마다 순서가 뒤바뀌어 추세로 읽을 수 없었다. clients=64 가
매번 가장 낮긴 했지만(0.89~0.93), 클라이언트를 늘릴수록 **기준 자체의 편차도 같이 커져서**
그 차이마저 노이즈 폭에 걸친다. 그래서 스크립트는 배수 옆에 편차를 같이 찍는다 —
**배수만 찍으면 노이즈를 발견으로 읽게 된다.**

→ 결론은 가설의 반대다. **TPS 로는 이 비용을 잡을 수 없다.** HOT 은 68% → 0%, 레코드 WAL 은
+75% 인데 같은 변화가 TPS 에는 3~6% 로만 비친다. 전역 지표가 국소 변화를 삼킨 것이다
(Millsap 8장, §M-3 과 같은 자리). **"TPS 안 떨어지던데요"는 측정이 아니라 지표를 잘못 고른
것이다** — 인덱스의 청구서는 `pg_stat_user_tables` 의 `n_tup_hot_upd / n_tup_upd` 와
`pg_stat_wal` 에 찍힌다. EXPLAIN 에는 안 나온다.

> **⚠️ 위 문단은 한동안 스크립트에 그대로 박혀 있었다 — 그래서 표와 어긋나도 아무도 몰랐다.**
> 2026-09-23 에 다른 장비(scale=10, CPU 4, `SECS=45`, `ROUNDS=1`)에서 `ONLY=3` 으로 돌렸더니
> 표는 `0.97 / 0.67 / 0.95 / 0.94` 인데 해석문은 `"clients=64 가 매번 가장 낮긴 했지만
> (0.89~0.93)"`, `"±1% → ±10%"`, `"HOT 은 68%→0%, WAL 은 +75%"` 를 그대로 출력했다.
> **이 실행에서 가장 낮은 것은 64 가 아니라 16 이었고, 편차 열은 전부 ±0% 였다.**
> 지금은 해석문을 전부 표에서 파생한다. 같은 설정으로 다시 돌린 결과:
>
> | 동시 클라이언트 | 기준 | 인덱스 3개 | 배수 |
> |---|---|---|---|
> | 8 | 3,403 | 3,298 | 0.97x |
> | 16 | 2,965 | 2,851 | 0.96x |
> | 32 | 2,921 | 2,684 | 0.92x |
> | 64 | 2,567 | 2,487 | 0.97x |
>
> 같은 조건 `clients=8` 에서 **HOT 89.0% → 0.0% · UPDATE 당 WAL 1,429B → 2,068B(+45%)** 인데
> TPS 는 중앙값 기준 4% 다. 결론(전역 지표가 국소 변화를 삼킨다)은 다른 장비·다른 규모에서도
> 같았다 — 그런데 **그 결론을 문장으로 박아 두면, 결론이 맞는 동안에도 근거 숫자가 틀린다.**
>
> 앞 실행의 `0.67x(clients=16)` 은 재실행에서 `0.96x` 로 돌아왔다. **한 점을 추세로 읽으면
> 안 된다**는 것이 이 표의 두 번째 교훈이고, 스크립트는 이제 최저 배수만 보지 않고 중앙값을
> 같이 뽑아 한 점이 튀면 그렇게 말한다. `ROUNDS=1` 일 때 편차 열이 ±0% 인 것도
> **안정적이라는 뜻이 아니라 폭을 모른다는 뜻**이라고 먼저 경고한다.

> **그래서 §T-8 본편의 결론은 이렇게 다듬어진다.** "인덱스를 더 만들지 말라"가 아니라
> **"갱신되는 컬럼을 인덱스에 넣을 때만 쓰기 비용을 따로 계산하라"** 다. §T-8 이 만든 결합
> 인덱스 `(l_orderkey, l_shipdate)` 는 둘 다 사실상 불변이므로 이 청구서가 없다 —
> 조회 이득 -30.1% 를 쓰기 비용 없이 가져간 경우다.

### tpcds 판 — 대리키 두 개를 합치고, 지울 수 없는 PK 와 경쟁한다

```bash
./scripts/tpcds/t8-combined-index.sh          # 기본 6라운드
./scripts/tpcds/t8-combined-index.sh 10
```

§T-6 에서 최강 필터일 때 옵티마이저가 item → store_sales 로 NL 진입한다는 것을 확인했다.
이 스크립트는 **그 probe 노드 하나**를 공략한다. 대상 쿼리는

```sql
select i_brand_id, sum(ss_ext_sales_price)
from item, store_sales
where ss_item_sk = i_item_sk and i_manager_id = 8            -- 조인키로 찾고
  and ss_sold_date_sk >= :base and ss_sold_date_sk < :base+365  -- 날짜로 버린다
group by i_brand_id order by 2 desc limit 20;
```

tpch 판과 구조가 다른 점이 둘 있다.
**첫째, 합치는 두 컬럼이 모두 대리키다**(`ss_item_sk` + `ss_sold_date_sk`).
**둘째, 선행 컬럼이 같은 좁은 인덱스가 이미 있는데 그것이 PK 다** —
`store_sales_pkey (ss_item_sk, ss_ticket_number)`. tpch 판의 결론은
"넓은 인덱스를 만들었으면 좁은 것을 지워라"였는데, 여기서는 지울 수 없다.

### 참고: 실측 결과 (store_sales 200만, PostgreSQL 16.13, 4라운드 교차 측정)

**probe 노드의 변화 (이 실습의 핵심)**

```
[기본] ->  Index Scan using store_sales_pkey on store_sales (rows=20, loops=196)
             Index Cond: (ss_item_sk = item.i_item_sk)
             Filter: ((ss_sold_date_sk >= 2451180) AND (ss_sold_date_sk < 2451545))
             Rows Removed by Filter: 80          ← 힙에서 꺼낸 뒤 80% 를 버린다
             Buffers: shared hit=20179

[결합] ->  Index Scan using idx_ss_item_solddate on store_sales (rows=20, loops=196)
             Index Cond: ((ss_item_sk = item.i_item_sk)
                          AND (ss_sold_date_sk >= 2451180) AND (ss_sold_date_sk < 2451545))
             Buffers: shared hit=4513            ← Rows Removed 행 자체가 사라졌다

[커버링] ->  Index Only Scan using idx_ss_cover on store_sales (rows=20, loops=196)
             Heap Fetches: 0                     ← 힙을 아예 건드리지 않는다
             Buffers: shared hit=1778
```

| 조건 | probe buffers | min(ms) | median(ms) |
|---|---|---|---|
| ① NL, 결합 인덱스 없음 | 20,179 | 25.72 | 27.73 |
| ② NL + 결합 인덱스 `(ss_item_sk, ss_sold_date_sk)` | 4,290 | 10.90 | 11.90 |
| ③ NL + 커버링 `… INCLUDE (ss_ext_sales_price)` | **1,543** | **2.63** | **2.88** |
| ④ NL 금지 (전부 Hash) | — | 115.05 | 126.79 |

**결론 1 — tpch 판의 "커버링은 대개 과하다"가 여기서는 뒤집힌다.**
tpch 에서는 ②→③ 의 추가 이득이 작아 "②에서 멈추라"가 답이었다.
여기서는 ③이 ②를 다시 **4.1x** 이긴다. 원인은 `Heap Fetches: 0` 이다 —
집계 대상 `ss_ext_sales_price` 까지 인덱스에 들어가 힙을 건드리지 않는다.
팩트 테이블 행이 넓을수록(store_sales 는 23컬럼) 힙 한 페이지에서 얻는 유효 행이 적어
커버링의 이득이 커진다. **tpch 에서 얻은 감각을 스타 스키마에 그대로 옮기면 안 된다.**
다만 ③은 인덱스가 하나 더 늘고 `INCLUDE` 컬럼 갱신 시 그 인덱스도 갱신된다 —
그 종류의 대가를 재는 것이 §T-9다.

**결론 2 — 지울 수 없는 PK 와 경쟁시켰더니, 규칙이 "좁은 쪽"이 아니라 "작은 쪽"이었다.**

| | 정의 | 크기 |
|---|---|---|
| `store_sales_pkey` | `(ss_item_sk, ss_ticket_number)` | 60 MB |
| `idx_ss_item_solddate` | `(ss_item_sk, ss_sold_date_sk)` | **43 MB** |

옵티마이저는 결합 인덱스를 골라 준다. 이유는 tpch 판과 **정확히 같은 규칙**이다 —
더 작은 쪽이 이긴다. 여기서는 결합 인덱스가 더 작은데,
두 번째 컬럼이 `ss_ticket_number`(bigint 8B) 대신 `ss_sold_date_sk`(integer 4B) 라
인덱스 튜플이 정렬 패딩까지 포함해 행당 약 8바이트 짧기 때문이다(2백만 행 × 8B ≈ 16 MB, 관측된 차이 17 MB).
즉 tpch 에서 "좁은 인덱스가 이긴다"고 관측된 것은 **그것이 마침 더 작았기 때문**이고,
컬럼 폭이 반대였다면 지울 수 없는 PK 에 밀려 결합 인덱스를 못 쓰는 상황이 됐을 것이다.
운이 좋았을 뿐이라는 뜻이다.

## T-9 | 10장 상자 밖 해결책 — 사전 집계와 반복 쿼리 통합

- **사전 집계(Pre-aggregation)**: ClickHouse Materialized View 실습이 그대로 대응된다.

```bash
./gradlew :clickhouse-lab:bootRun --args="experiment --name=mv"
./gradlew :clickhouse-lab:bootRun --args="run --query=q02_daily_events"     # 원본 집계
./gradlew :clickhouse-lab:bootRun --args="run --query=mv_daily_repo_stats"  # 사전 집계
```

**반복 쿼리 통합 (N번 호출 → IN 목록 1번).** 책 10장의 첫 번째 해결책을 직접 잰다.
`psql -d tpch` 에서:

```sql
\timing on

-- (a) 1,000번 개별 조회 (애플리케이션 루프를 흉내낸 것)
DO $$
DECLARE r record; v numeric;
BEGIN
  FOR i IN 1..1000 LOOP
    SELECT c_acctbal INTO v FROM customer WHERE c_custkey = i;
  END LOOP;
END $$;

-- (b) 같은 1,000건을 한 번에
SELECT count(*), sum(c_acctbal) FROM customer
WHERE c_custkey IN (SELECT generate_series(1, 1000));
```

(a)는 왕복 자체는 없지만(서버 내부 루프) **커서 실행 1,000회의 고정비**가 그대로 드러난다.
실제 애플리케이션에서는 여기에 네트워크 왕복 1,000회가 더 붙는다 — 그것이 §M-9의 주제다.

**비정규화로 필터 끌어올리기**: ClickHouse `github_events` 가 애초에 완전 비정규화된
단일 이벤트 테이블이다. 조인이 없으니 "분산 필터" 문제가 원천적으로 발생하지 않는 구조임을
`clickhouse-lab` 의 스키마에서 확인한다(책 10장 마지막 절의 극단적 실현형).

### 참고: 실측 결과 (SF=0.5, PostgreSQL 16.13) — §T-8 이 부딪힌 하한을 넘는다

§T-8 끝에서 lineitem probe 228,320 buffers 가 **인덱스로는 더 줄일 수 없는 하한**임을 확인했다
(74,024회 B-tree 하강 자체). 여기서부터는 접근 경로가 아니라 **쿼리와 모델을 바꿔야** 한다.

**먼저 문제를 정량화한다 — q03 의 필터는 3개 테이블에 흩어져 있다**

| 필터 | 위치 | 선택도 |
|---|---|---|
| `c_mktsegment = 'BUILDING'` | customer | 0.2024 |
| `o_orderdate < '1995-03-15'` | orders | 0.4866 |
| `l_shipdate > '1995-03-15'` | lineitem | 0.5384 |

독립을 가정해 곱하면 0.0499 → 149,646 행이 나와야 하는데 **실제 결과는 15,164 행**이다.
`o_orderdate` 와 `l_shipdate` 가 상관되어 있어(주문한 뒤에 배송한다) 실제 결합 선택도가
**10배 더 강하다**. Tow 2장의 *filter redundancy* 가 그대로 나타난 사례다.

즉 이 쿼리는 최종적으로 lineitem 300만 행 중 **0.505% 만** 필요로 하는데,
필터가 흩어져 있어서 그 조합에 도달하려면 이미 큰 테이블을 다 헤집은 뒤여야 한다.

**해법 A — 필터를 한 테이블로 끌어올린다 (책 10장의 처방)**

```sql
-- customer/orders 의 필터 컬럼을 lineitem 쪽으로 상속시킨다
CREATE TABLE lineitem_denorm AS
SELECT l.l_orderkey, l.l_extendedprice, l.l_discount, l.l_shipdate,
       c.c_mktsegment, o.o_orderdate, o.o_shippriority
FROM lineitem l JOIN orders o ON l.l_orderkey=o.o_orderkey
                JOIN customer c ON o.o_custkey=c.c_custkey;

CREATE INDEX idx_ld_filters ON lineitem_denorm (c_mktsegment, o_orderdate, l_shipdate);
```

세 필터가 **하나의 `Index Cond` 로 합쳐진다.** 조인은 0개가 된다.

```
->  Bitmap Heap Scan on lineitem_denorm (rows=15164)
      ->  Bitmap Index Scan on idx_ld_filters
            Index Cond: ((c_mktsegment = 'BUILDING') AND (o_orderdate < '1995-03-15')
                         AND (l_shipdate > '1995-03-15'))
            Buffers: shared hit=867        ← 인덱스 867 블록으로 15,164 행을 특정
```

**해법 B — 결과 자체를 사전 집계한다 (Materialized View)**

```sql
CREATE MATERIALIZED VIEW mv_q03 AS
SELECT l_orderkey, sum(l_extendedprice * (1 - l_discount)) AS revenue,
       o_orderdate, o_shippriority
FROM customer, orders, lineitem
WHERE c_mktsegment = 'BUILDING' AND c_custkey = o_custkey AND l_orderkey = o_orderkey
  AND o_orderdate < date '1995-03-15' AND l_shipdate > date '1995-03-15'
GROUP BY l_orderkey, o_orderdate, o_shippriority;     -- ORDER BY / LIMIT 는 뺀다
CREATE INDEX ON mv_q03 (revenue DESC, o_orderdate);
ANALYZE mv_q03;

-- 조회는 이렇게 된다 (조인 0개, 집계 0개)
SELECT l_orderkey, revenue, o_orderdate, o_shippriority
FROM mv_q03 ORDER BY revenue DESC, o_orderdate LIMIT 10;
```

> `ORDER BY` 와 `LIMIT` 을 MV 정의에서 빼는 것이 중요하다. 넣으면 상위 10건만 물질화되어
> 다른 정렬·다른 건수로는 못 쓰는 MV 가 된다. 정렬은 조회할 때 인덱스로 처리한다.

**측정값** (10라운드 교차, 세 방식 모두 결과 해시가 동일함을 먼저 검증했다)

| 방식 | 조인 | buffers | min | median |
|---|---|---|---|---|
| ① 원본 (인덱스 세트만) | 3 | 500,750 | 400.3 ms | 418.1 ms |
| ③ §T-8 최선 (결합 인덱스 2개) | 3 | 349,914 | 310.3 ms | 324.7 ms |
| ④ 반정규화 (필터 끌어올림) | **0** | **6,169** | **51.0 ms** | **53.4 ms** |
| ⑤ 사전 집계 MV | 0 | **12** | **0.1 ms** | **0.1 ms** |

③→④ 만으로 buffers 57배, 시간 6배가 줄어든다.
**§T-8 에서 인덱스를 아무리 다듬어도 못 넘던 벽을, 모델을 바꾸니 한 번에 넘는다.**

**그런데 공짜가 아니다 — 대가를 같이 잰다**

| 항목 | ④ 반정규화 | ⑤ 사전 집계 MV |
|---|---|---|
| 저장 | 테이블 220MB + 인덱스 69MB = **289MB** | 512 kB |
| (원본에 컬럼 3개만 추가한다면) | 행당 22 B × 300만 = **63MB** | — |
| 생성/갱신 비용 | — | `REFRESH` **343 ms** |
| 전파 팬아웃 | 고객 1건 변경 → **40행** 갱신 | 전체 재계산 |
| 갱신 실측 | 28.5 ms → **404.8 ms (14배)** | 343 ms |
| 적용 범위 | 이 필터 **조합**이면 재사용 가능 | **이 쿼리·이 파라미터 전용** |

⑤가 0.1ms 인 것은 사실상 답을 미리 적어둔 것이기 때문이다. 대가는 **범용성**이다 —
MV 정의에 `o_orderdate < '1995-03-15'` 가 박혀 있어서 **날짜나 세그먼트가 바뀌면 쓸 수 없다.**
조회 조건이 자유로운 화면이라면 조합마다 MV 를 만들어야 하므로 성립하지 않는다.

④의 대가는 **쓰기다.** 고객 한 명의 등급을 바꾸는 데 정규화 상태에서는 1행 28.5ms 인데,
반정규화 상태에서는 40행을 찾아 고쳐야 해서 404.8ms 가 든다 — **14배**.
Tow 가 "완벽한 트리거로 동기화하면 기능적으로는 안전하지만 공짜가 아니다"라고 한 지점이다.

**결론 6 — 인덱스가 못 넘는 벽은 모델을 바꿔야 넘는다.**
§T-8 의 교훈이 "접근 경로를 최적화하라"였다면, §T-9 의 교훈은
**"접근 경로로 못 가는 지점이 있고, 거기서는 문제의 형태 자체를 바꿔야 한다"** 이다.
다만 그 순서를 지켜야 한다 — 인덱스로 되는 것을 반정규화로 풀면
**쓰기 비용 14배를 지불하고 몇 밀리초를 사는** 나쁜 거래가 된다.
이것이 Tow 가 반정규화를 책의 맨 마지막에, "다른 방법이 없을 때만"이라고 못박은 이유다.

**반복 쿼리 통합 실측**

| 방식 | 3회 측정 |
|---|---|
| (a) 서버 내부 루프 1,000회 | 5.7 / 5.5 / 5.8 ms |
| (b) `IN` 목록 1회 | 3.5 / 2.7 / 2.8 ms |
| (a') **클라이언트 왕복** 1,000회 (TCP) | 255 / 288 / 240 ms |
| (b') 같은 것을 1회 | 66 / 70 / 71 ms |

(a)/(b) 는 서버 안에서만 도는 것이라 2배 차이지만, 실제 애플리케이션 형태인 (a')/(b') 는
**왕복 1회당 약 0.18ms × 999회 ≈ 180ms** 가 순수 오버헤드로 붙는다.
(b') 의 66ms 는 대부분 psql 기동 비용이므로, 쿼리 자체 차이는 거의 없고
**전부 왕복 비용**이라는 것이 요점이다. 원격 네트워크(RTT 0.5~1ms)라면 이 값이 5배로 뛴다 — §M-9.

> **미실행**: ClickHouse Materialized View 파트(문서 앞부분의 `clickhouse-lab` 명령)는
> 이 환경에 Docker 데몬이 없어 돌리지 못했다. 위 ⑤는 같은 개념을 PostgreSQL
> `MATERIALIZED VIEW` 로 대체 측정한 것이다.

### tpcds 판 — 팬아웃이 비대칭인 곳에서의 같은 거래

```bash
./scripts/tpcds/t9-preaggregation.sh          # 기본 6라운드
./scripts/tpcds/t9-preaggregation.sh 10
```

대상 쿼리는 §T-8 의 것에 date_dim 을 하나 더 붙여, **필터가 두 차원에 흩어지고
팩트에는 하나도 없는** 형태로 만든 것이다.

```sql
select i_brand_id, i_brand, d_year, sum(ss_ext_sales_price)
from store_sales, item, date_dim
where ss_item_sk = i_item_sk and ss_sold_date_sk = d_date_sk
  and i_manager_id = 8 and d_moy = 11 and d_year = 1999   -- 필터는 전부 차원에 있다
group by i_brand_id, i_brand, d_year;
```

store_sales 200만 행 중 최종적으로 필요한 것은 **337 행(0.017%)** 인데,
그 337 행을 팩트만 보고는 지목할 수 없다. 두 차원을 모두 거쳐야 알 수 있고
그때는 이미 팩트를 헤집은 뒤다 — 이것이 "분산된 필터"의 스타 스키마 판이다.

### 참고: 실측 결과 (store_sales 200만, PostgreSQL 16.13, 5라운드 교차)

세 방식의 결과 해시가 모두 일치함을 먼저 확인한 뒤 측정한다(빨라도 답이 다르면 의미 없다).

| 방식 | buffers | min(ms) | median(ms) |
|---|---|---|---|
| ① 스타 조인 (원본) | 21,393 | 35.64 | 36.01 |
| ② 반정규화 (조인 0개) | 325 | 1.77 | 1.80 |
| ③ 사전 집계 MV | **161** | **0.83** | **0.96** |

**대가 ① 저장** — 원본 팩트 443 MB / 반정규화 사본 255 MB / 범용 MV 108 MB.

**대가 ② 전파 팬아웃 (스타 스키마 고유)**

| 변경 | 정규화 모델 | 반정규화 모델 |
|---|---|---|
| 상품 1건의 담당자 변경 | `item` 1행 (40 ms) | `ss_denorm` **86행** (140 ms) |
| 담당자 1명 재배정 | `item` 196행 | `ss_denorm` **19,523행** (팬아웃 100배) |

tpch 에서는 customer 1행이 그 고객의 lineitem 수십~수백 행으로 번졌다.
스타 스키마는 **차원이 작고 팩트가 커서** 차원 한 행의 파급이 구조적으로 더 크다.
"빨라졌다"만 보고 끝내면 여기서 특히 위험하다.

**대가 ③ MV 갱신 — 여기서 사전에 써 둔 결론이 뒤집혔다**

| | 시간 |
|---|---|
| 반정규화 전파 (1상품, 86행) | 140 ms |
| MV `REFRESH` (범용) | **5,260 ms** |

> **자기 함정** — "③은 이미 접혀 있으니 유지도 쌀 것"이라고 해석을 먼저 적어 뒀다가
> 측정에서 뒤집혔다. 점 변경 하나를 반영하는 비용은 MV 쪽이 **38배 비싸다.**
> PostgreSQL 의 `REFRESH` 는 증분이 아니고, `CONCURRENTLY` 도 전량 재계산 후 교체다.
> **접힘은 저장량의 성질이지 갱신 비용의 성질이 아니다.**
> → 읽기만 보면 ③, 쓰기까지 보면 ②다.

**사전 집계의 진짜 손잡이는 "집계했는가"가 아니라 "어느 입도로 접었는가"다**

| MV 설계 | 행수 | 크기 | REFRESH |
|---|---|---|---|
| 범용 (필터 컬럼을 `GROUP BY` 에 남김) | 967,874 | 108 MB | 5,240 ms |
| 파라미터를 정의에 박음 (이 질문 전용) | **158** | **32 kB** | **70 ms** |

tpch 판 MV(`mv_q03`)는 파라미터가 박혀 있어서 날짜나 세그먼트가 바뀌면 못 쓰는 것이
한계였다. 그래서 tpcds 판은 반대로 필터 컬럼을 `GROUP BY` 에 남겨 범용으로 만들었는데,
**그 범용성의 대가가 3,400배 크기와 75배 REFRESH 비용**이다.
접힘이 2.1분의 1밖에 안 되는 이유는 조합 수에 있다 —
`i_brand_id` 11,483종 × 연월 60개라 그룹 수가 팩트 행수에 육박한다.
범용 MV 를 만들 때는 **먼저 group by 조합의 카디널리티를 세어 봐야 한다.**

### 트리거 동기화 — Tow 가 전제한 "완벽한 동기화"의 실제 비용

앞의 ④는 전파 비용을 **수동 UPDATE** 로 쟀다. 하지만 Tow 10장의 전제는
"엄밀히 설계된 트리거로 자동 동기화하면 기능적으로는 안전하다"는 것이다.
그 전제를 실제로 구현하고 오버헤드를 잰다.

**먼저 ④의 설계 결함을 고쳐야 한다.** ④의 `lineitem_denorm` 에는 `l_linenumber` 가 없었다.
조회 전용이면 상관없지만 **행을 특정할 수 없으므로 동기화가 불가능하다.**
반정규화 테이블을 만들 때 원본의 키를 반드시 함께 가져와야 하는 이유다.

```bash
./scripts/tpch/t9-trigger-sync.sh          # 기본 6라운드
./scripts/tpch/t9-trigger-sync.sh 10
```

이 스크립트가 반정규화 테이블(`lineitem_denorm`)과 트리거 3종을 만들고 아래 표를 낸다.
**아래의 §동시성·§나머지 두 경로 실험이 이 상태를 전제로 하므로 먼저 돌려야 한다.**
`lineitem` 300만 행을 복사하므로 첫 실행에 시간이 좀 걸린다.

**트리거 3종** (전문은 `scripts/tpch/t9-trigger-sync.sh` 안에 있다)

| 트리거 | 대상 | 하는 일 | 팬아웃 |
|---|---|---|---|
| `t_sync_li` | lineitem INSERT/UPDATE/DELETE | denorm 행 반영. **INSERT 시 상위 두 테이블을 조회해 상속 컬럼을 재계산** | 1 |
| `t_sync_ord` | orders UPDATE | 그 주문의 denorm 행에 날짜·우선순위 전파 | 약 4 |
| `t_sync_cust` | customer UPDATE | 그 고객의 모든 주문의 denorm 행에 등급 전파 | 약 38 |

**정확성 검증** — 네 가지 변경 유형을 모두 확인했다(전부 `ROLLBACK`).

| 검증 | 결과 |
|---|---|
| customer 등급 변경 → 대상 38행 | 38/38 반영 |
| orders 날짜 변경 → 대상 4행 | 4/4 반영 |
| lineitem DELETE | denorm 행 삭제됨 |
| lineitem UPDATE | 새 값 반영됨 |

**오버헤드 측정** (단일 세션 내 `\timing`, 6라운드 교차, 최소값)

| 작업 | 전파 팬아웃 | 트리거 OFF | 트리거 ON | 배수 |
|---|---|---|---|---|
| `customer` 1행 UPDATE | 38행 | 0.153 ms | 0.223 ms | **1.5배** |
| `orders` 1행 UPDATE | 4행 | 0.291 ms | 0.806 ms | **2.8배** |
| `lineitem` 1행 UPDATE | 1행 | 0.348 ms | 1.098 ms | **3.2배** |
| `lineitem` DELETE (1주문) | 4행 | 0.140 ms | 0.315 ms | 2.2배 |
| `lineitem` INSERT 약 1,200행 | 1,200행 | 14.267 ms | 34.775 ms | 2.4배 |

> **배수는 실행마다 흔들린다.** 같은 스크립트를 3라운드로 다시 돌리면
> `orders` 3.7배 / `lineitem` UPDATE 4.0배까지 올라간다(컨테이너 부하 편차).
> **안정적으로 재현되는 것은 절대 배수가 아니라 아래의 순서**다 —
> `customer`(가장 쌈) < `DELETE` < `orders` < `lineitem` UPDATE(가장 비쌈).
> 절대값이 필요하면 각자 환경에서 라운드를 늘려 재야 한다(§T-0).

**결론 7 — 비용은 팬아웃이 아니라 "위를 되짚어야 하는가"가 결정한다.**
직관적으로는 38행을 고치는 `customer` UPDATE 가 가장 비쌀 것 같지만 **1.5배로 가장 싸다.**
트리거가 한 번 발화해 38행을 **집합 단위 UPDATE** 한 번으로 처리하기 때문이다.
반대로 `lineitem` 1행 UPDATE 는 고작 1행을 고치는데 **3.2배로 가장 비싸다** —
상속 컬럼(`c_mktsegment`, `o_orderdate`, `o_shippriority`)을 채우려면
**조인 트리를 거슬러 올라가 orders 와 customer 를 매번 다시 조회해야** 하기 때문이다.

> 반정규화의 쓰기 비용을 추정할 때 팬아웃만 보면 틀린다.
> **"이 변경을 반영하려면 상속 값을 다시 유도해야 하는가"** 를 함께 봐야 한다.

**드리프트 검사** — 커밋되는 혼합 워크로드(등급 변경 50건, 주문일 변경 200건,
배송일 변경, DELETE 21주문, INSERT 51주문)를 가한 뒤 원본과 대조했다.

| 원본 기준 행수 | denorm 행수 | 누락·불일치 | 유령 행 |
|---|---|---|---|
| 3,000,583 | 3,000,583 | **0** | **0** |

**단일 세션에서는 트리거가 완벽한 동기화를 달성한다.** 다만 그 대가가
**모든 쓰기에 붙는 1.5~3.2배**이고, 이것은 조회가 있든 없든 **영구히** 지불된다.

> ⚠️ **여기까지는 단일 세션 결과다.** 아래 §동시성에서 이 결론이 뒤집힌다 —
> 위 문장을 "트리거면 안전하다"로 읽으면 안 된다.

### 동시성 — 단일 세션 결론이 뒤집히는 지점

위 드리프트 0은 **한 세션이 순차 실행**한 결과다. 여러 세션이 동시에 쓰면 어떻게 되는지
`pgbench` 로 확인한다.

```bash
./scripts/tpch/t9-concurrency.sh          # 기본 8 클라이언트 / 20초
```

**처리량** (8 clients, 20초, 좁은 키 범위에 집중시켜 경합 최대화)

| 조건 | tps | 평균 지연 | 데드락 | 동시 워크로드 후 드리프트 |
|---|---|---|---|---|
| A. 트리거 OFF | 5,702 | 2.03 ms | 0 | — |
| B. 트리거 ON (소박한 구현) | 3,562 | 3.02 ms | 0 | **0** |
| C. 트리거 ON + `FOR SHARE` | 3,593 | 2.87 ms | 0 | **0** |

동시 쓰기 처리량은 **약 1.4~1.5배 비용**(5,702 → 2,700 내외)이고 **데드락은 없었다.**

**그런데 B의 "드리프트 0" 은 안전하다는 증명이 아니다.**
워크로드가 `cust` 와 `ord` 를 독립적으로 뽑기 때문에, "T2가 고른 주문이 하필 T1이 지금
고치고 있는 고객의 것"인 경우가 거의 안 생긴다. 조건을 **겨냥해서** 다시 만들어 본다.

```
세션 A: BEGIN; UPDATE customer SET c_mktsegment='HAZARD' WHERE c_custkey=1;   -- 아직 커밋 안 함
        (트리거가 고객 1의 기존 주문들의 denorm 행을 갱신)
세션 B:        INSERT INTO lineitem (고객 1의 주문에 새 행);
        (트리거가 customer 를 읽는다 → READ COMMITTED 라 아직 옛 값이 보인다)
세션 A: COMMIT;
```

| | denorm 에 기록된 등급 | 실제 고객 등급 | 드리프트 |
|---|---|---|---|
| 소박한 트리거 | `SEG2` (옛 값) | `HAZARD` | **발생** |

**A의 갱신은 아직 없던 행을 지나쳤고, B는 아직 안 보이는 새 값을 읽었다.**
둘 다 자기 트랜잭션 안에서는 옳게 동작했는데 결과는 어긋난다 —
`READ COMMITTED` 에서 파생 데이터를 트리거로 유지할 때의 전형적인 함정이다.

**수정**: lineitem 트리거가 상위 행을 **읽을 때 잠근다.**

```sql
SELECT c.c_mktsegment, o.o_orderdate, o.o_shippriority INTO seg, od, sp
  FROM orders o JOIN customer c ON o.o_custkey=c.c_custkey
 WHERE o.o_orderkey = NEW.l_orderkey
   FOR SHARE OF o, c;        -- 동시 갱신 중이면 커밋을 기다렸다가 최신 값을 읽는다
```

같은 겨냥 실험을 다시 돌리면 `FIXED` / `FIXED` 로 **드리프트가 사라진다.**
처리량도 3,562 → 3,593 tps 로 **사실상 비용이 없다**(측정 편차 범위).

> 단 B와 C는 `FOR SHARE` 외에 구현도 달라졌으므로(`INSERT…SELECT` → `SELECT INTO` + `INSERT`)
> 둘의 tps 차이를 `FOR SHARE` 만의 효과로 읽으면 안 된다. 말할 수 있는 것은
> **"FOR SHARE 를 넣어도 처리량이 눈에 띄게 나빠지지 않았다"** 까지다.

### 나머지 두 경로 — orders / customer 트리거도 같은 병을 앓는다

위에서 고친 것은 `sync_li`(lineitem INSERT 경로) 하나뿐이다. 트리거가 **잠그지 않고
상위를 읽는 지점**을 전부 세어 보면 셋이다.

```bash
./scripts/tpch/t9-concurrency.sh          # 앞 절과 같은 스크립트다
```

앞 절의 스크립트가 H1·H2'·H3 겨냥 실험과 3경로 수정 전후 처리량을 **함께** 낸다
(별도 스크립트가 아니다). H3 만 이 하네스에서 재현되지 않으므로 위의 수동 절차로 확인한다.

| 트리거 | 잠그지 않고 읽는 것 | 상태 |
|---|---|---|
| `sync_li` | orders + customer (상속 컬럼 유도) | 위에서 `FOR SHARE` 로 수정 |
| `sync_ord` | `o_custkey` 변경 시 customer | **미점검** |
| `sync_cust` | 대상 주문 목록을 구하는 orders | **미점검** |

겹침 후보를 손으로 열거하고, 같은 행을 만져 **행 락이 직렬화해 줄 것**(H4·H5)은
실험에서 제외했다.

| # | 시나리오 | 결과 |
|---|---|---|
| **H1** | 고객 등급변경(미커밋) ∥ 주문을 **그 고객으로 이동** | **드리프트** |
| **H2** | 고객 등급변경(미커밋) ∥ 주문을 **그 고객에서 빼냄** | 안전 |
| **H2'** | 위와 **순서를 뒤집으면**(주문 이동을 먼저 열고 등급변경이 나중 커밋) | **드리프트** |
| **H3** | 주문 날짜변경(미커밋) ∥ 그 주문에 lineitem INSERT | **드리프트** |
| H4 | 같은 customer 를 두 세션이 동시 변경 | 행 락이 직렬화 (실험 생략) |
| H5 | orders 변경 ∥ 같은 주문의 lineitem DELETE | 행 락이 직렬화 (실험 생략) |

실측 예: H1 에서 주문이 고객 1로 옮겨왔는데 denorm 에는 옛 등급이 박힌다.

| | denorm 기록 | 실제 | 드리프트 |
|---|---|---|---|
| H1 (소박한 구현) | `MACHINERY` | `H1NEW` | **발생** |
| H2' (소박한 구현) | `H2REV` | `MACHINERY` | **발생** |
| H3 (소박한 구현) | `1998-06-06` | `2001-09-09` | **발생** (수동 3/3) |

**H3 를 손으로 재현하는 절차** — 터미널 두 개에 `psql -d tpch` 를 띄운다.
`KEEP=1 ./scripts/tpch/t9-trigger-sync.sh` 를 먼저 돌려 `lineitem_denorm` 과 트리거가 있어야
한다 — `KEEP=1` 없이 돌리면 **스크립트가 끝나면서 직접 지운다**(트리거가 남으면 이후 측정이
에러 없이 달라지기 때문이다). 손으로 재현이 끝나면 위 DROP 문으로 직접 정리할 것.

```sql
-- ── 준비 (아무 세션에서나) ──
DELETE FROM lineitem         WHERE l_orderkey=1 AND l_linenumber=80;
DELETE FROM lineitem_denorm  WHERE l_orderkey=1 AND l_linenumber=80;
UPDATE orders SET o_orderdate = DATE '1996-01-02' WHERE o_orderkey=1;
```

```sql
-- ── 세션 A: 주문 날짜를 바꾸고 **커밋하지 않은 채** 둔다 ──
BEGIN;
UPDATE orders SET o_orderdate = DATE '2001-09-09' WHERE o_orderkey=1;
--  ↓ 여기서 멈춘 채 세션 B 로 간다
```

```sql
-- ── 세션 B: 그 주문에 lineitem 을 넣는다 ──
-- 트리거가 상속 컬럼을 채우려고 orders 를 읽는데, 잠그지 않고 읽으므로
-- READ COMMITTED 에서 A 의 미커밋 값이 안 보이고 **옛 날짜**를 가져온다.
INSERT INTO lineitem VALUES
 (1,1,1,80,1,100.00,0.05,0.05,'N','O',
  DATE '1995-01-01',DATE '1995-01-01',DATE '1995-01-01','DELIVER','AIR','h3');
```

```sql
-- ── 세션 A: 이제 커밋 ──
COMMIT;
```

```sql
-- ── 확인 (아무 세션에서나) ──
SELECT d.o_orderdate::text AS denorm기록, o.o_orderdate::text AS 실제,
       (d.o_orderdate IS DISTINCT FROM o.o_orderdate) AS 드리프트
FROM lineitem_denorm d JOIN orders o ON d.l_orderkey = o.o_orderkey
WHERE d.l_orderkey=1 AND d.l_linenumber=80;

-- 정리
DELETE FROM lineitem WHERE l_orderkey=1 AND l_linenumber=80;
UPDATE orders SET o_orderdate = DATE '1996-01-02' WHERE o_orderkey=1;
```

위 절차를 그대로 실행해 확인한 결과다:

| denorm 기록 | 실제 | 드리프트 |
|---|---|---|
| `1996-01-02` | `2001-09-09` | **t** |

> **H3 의 재현 조건이 까다롭다.** 위처럼 두 psql 세션을 직접 띄워 수동으로 하면 재현되는데,
> `t9-concurrency.sh` 안에서는 재현되지 않는다(스크립트 출력에 `drift=f` 로 나온다).
> B 가 A 의 UPDATE **보다 먼저** 들어가면 A 의 전파가 B 의 새 행까지 덮어버려
> 드리프트가 사라지기 때문이고, 스크립트의 신호 타이밍으로는 그 창을 안정적으로 못 맞춘다.
> **H1·H2' 는 스크립트에서도 안정적으로 재현되므로**, 자동 검증은 그 둘로 하고
> H3 는 수동 절차를 스크립트 주석에 남겨 두었다.
> — 재현이 어렵다는 것이 안전하다는 뜻이 아니라는 점이 오히려 이 해저드의 위험성이다.

**H2 와 H2' 의 차이가 이 절의 핵심이다.**
같은 두 트랜잭션인데 **순서만 뒤집었더니 한쪽은 안전하고 한쪽은 깨진다.**

- **H2(안전)**: A의 트리거가 주문 X의 denorm 행을 먼저 갱신하고 **락을 쥔 채** 있으므로,
  B의 트리거가 같은 행에 오다가 **막힌다.** A가 커밋하면 B가 깨어나 최신 상태로 덮어쓴다 →
  **뒤에 쓴 쪽이 옳은 값을 쓴다.**
- **H2'(위험)**: B가 먼저 락을 쥐고, A가 뒤에서 기다렸다가 **나중에** 덮어쓴다.
  그런데 A가 쓰는 값은 "고객 1의 새 등급"이고, 주문 X는 이미 고객 2로 떠났다 → 어긋난다.
- **H1(위험)**: 아예 **경합이 없다.** A의 subquery 는 아직 고객 1 소유가 아닌 주문 X를
  대상에서 제외하므로 A는 X의 denorm 행을 건드리지 않는다. 직렬화해 줄 락이 없으니
  B가 혼자 옛 값을 쓰고 끝난다.

> **여기서 얻는 판별법**: 두 트랜잭션이 **같은 denorm 행에서 경합하면** DB가 직렬화해 주지만,
> **한쪽이 그 행을 "내 대상이 아니다"라고 건너뛰면** 아무도 직렬화해 주지 않는다.
> 파생 데이터 트리거를 검토할 때 **"이 갱신이 놓치는 행은 무엇인가"** 를 물어야 하는 이유다.

**수정** — 세 경로 모두 상위를 **잠그고** 읽게 한다.

```sql
-- sync_ord: 고객이 바뀔 때 그 고객 행을 잠근다 (H1)
SELECT c_mktsegment INTO seg FROM customer WHERE c_custkey=NEW.o_custkey FOR SHARE;

-- sync_cust: 훑을 주문 목록을 잠근다 (H2') — 훑는 중에 주문이 빠져나가는 것을 막는다
UPDATE lineitem_denorm SET c_mktsegment=NEW.c_mktsegment
 WHERE l_orderkey IN (SELECT o_orderkey FROM orders WHERE o_custkey=NEW.c_custkey FOR SHARE);
```

세 시나리오를 다시 돌리면 **전부 드리프트가 사라진다**(H1 `H1FIX`/`H1FIX`,
H2' `MACHINERY`/`MACHINERY`, H3 `2001-09-09`/`2001-09-09`).

**대가** (8 clients / 20초)

| 구현 | tps | 지연 | 데드락 | 드리프트 |
|---|---|---|---|---|
| 트리거 OFF | 5,702 | 2.03 ms | 0 | — |
| 소박한 구현 | 3,562 | 3.02 ms | 0 | 0 (겨냥하면 발생) |
| `sync_li` 만 수정 | 3,593 | 2.87 ms | 0 | 0 (H1·H2' 잔존) |
| **3경로 전부 수정** | **3,297** | **3.65 ms** | **0** | **0** |

정합성을 끝까지 지키면 처리량이 5,702 → 3,297 로 **약 1.8배 비용**이 된다.
`sync_li` 만 고친 상태(3,593)보다 21% 더 느리다 — **나머지 두 경로의 락이 공짜가 아니다.**
데드락은 어느 구성에서도 발생하지 않았다.

### `FOR SHARE` 의 락 범위 — 대형 고객에서 얼마나 비싼가

`sync_cust` 는 **한 고객의 주문 전체**를 `FOR SHARE` 로 잠근다. TPC-H 의 자연 분포는
고객당 평균 10건 / 최대 25건으로 편중이 없지만, 실무에는 주문 수천 건짜리 대형 계정이 있다.
그 상황을 만들어(주문을 한 고객에게 몰아서) 락 범위의 비용을 측정했다.

```bash
./scripts/tpch/t9-lock-range.sh
```

**① 단일 세션에서도 공짜는 아니다 — 잠그는 행 수에 비례해 붙는다**

| 고객1 주문수 | denorm 행 | naive | `FOR SHARE` | 배수 |
|---|---|---|---|---|
| 10 | 30 | 3.4 ms | 3.4 ms | 1.01배 |
| 100 | 412 | 11.6 ms | 7.5 ms | 0.65배 (편차) |
| 1,000 | 3,954 | 32.3 ms | 46.0 ms | 1.42배 |
| 5,000 | 20,075 | 153.6 ms | 222.9 ms | **1.45배** |

3.4ms → 153.6ms 로 늘어난 몸통은 **denorm 행 자체를 갱신하는 비용**이 맞다.
하지만 같은 행 수에서 naive 와 `FOR SHARE` 를 비교하면 1,000건 이상에서 **1.4~1.5배**가 붙는다 —
5,000행 잠금에 약 **+69ms**. 행 공유 락을 5,000개 획득하는 비용은 실재한다.

> 처음에는 이 값을 "0.96~1.17배, 사실상 공짜"로 적었다. 재측정에서 뒤집혔다(정정 목록 12번).
> 다만 **결론의 방향은 그대로**다 — 단일 세션의 +69ms 는 아래 ②의 경합 비용(+2,677ms)에 비하면
> 여전히 작다. 지배적인 것은 락 획득 비용이 아니라 **락을 기다리는 쪽**이다.

**② 비용의 대부분은 경합에서 나온다**

고객1이 주문 5,000건을 가진 상태에서, 그중 **한 주문**을 다른 세션이 건드리면:

| `sync_cust` 구현 | 무관한 `UPDATE orders` 소요 |
|---|---|
| naive | 58 ms |
| `FOR SHARE` | **2,735 ms** (약 47배) |

그 트랜잭션은 고객 등급과 아무 상관이 없는데도 **등급 변경 트랜잭션이 커밋할 때까지 통째로 막힌다.**

**③ 그런데 대기 시간은 고객 크기에 비례하지 않는다**

고객1의 주문을 100 / 1,000 / 5,000 으로 바꿔가며 재도 피해자의 대기는 모두 2.5초 안팎이었다.
당연하다 — 대기 길이는 **앞선 트랜잭션이 얼마나 오래 열려 있는가**로 결정되지
잠긴 행이 몇 개인지와 무관하다. **고객 크기가 키우는 것은 대기 길이가 아니라 "막히는 범위"** 다.

**④ 그래서 처리량 손해는 "워크로드가 잠긴 범위와 겹치는 비율"을 따라간다**

워크로드의 주문 키 범위를 1~5,000 으로 고정하고, 그중 고객1 소유 비율만 바꿔 측정했다
(8 clients / 12초, 5% 확률로 고객1 등급 변경 + 나머지는 그 범위의 주문 갱신).

| 고객1 주문수 | 워크로드 적중률 | naive tps | `FOR SHARE` tps | 손해 |
|---|---|---|---|---|
| 50 | 1% | 7,691 | 8,093 | 0.95배 (편차 범위) |
| 500 | 10% | 391 | 390 | 1.00배 |
| 5,000 | 100% | 67.8 | 27.5 | **2.47배** |

> **정정 — 위 "손해" 열의 100% 값은 재현되지 않는다.** 이 표의 2.47배를 근거로
> "적중률이 낮으면 공짜, 겹치면 급격히 비싸진다"를 결론 9 로 적었는데,
> **같은 조건 SF=0.5 에서 5회를 재니 이렇게 나왔다:**
>
> | 적중률 | 5회 측정값 | 최대/최소 |
> |---|---|---|
> | 1% | 0.95 / 0.94 / 1.01 / 0.97 / 0.99 | **1.1배 (안정)** |
> | 10% | 1.00 / 0.98 / 1.18 / 1.21 / 1.08 | 1.2배 |
> | **100%** | **2.47 / 0.50 / 2.07 / 1.05 / 1.85** | **4.9배** |
>
> 1%·10% 는 안정적인데 **100% 만 0.50~2.47 로 흔들린다.** 원인은 표본 크기다 —
> 100% 조건은 tps 가 40~90 이라 12초 측정에 트랜잭션이 500~1,000건밖에 안 담긴다
> (1% 조건은 6만 건이 넘는다). 거기에 100% 에서는 naive 도 `FOR SHARE` 도 같은 지점에서
> 직렬화되므로(팬아웃 자체가 병목) 락이 더 보탤 것이 적어, 남은 차이가 잡음에 묻힌다.
>
> SF=10 에서는 0.99 가 나왔다 — 규모 차이라기보다 같은 불안정 구간 안의 한 값으로 읽는 것이 맞다.
> 스크립트는 이제 이 조건의 트랜잭션 수를 세서 **2,000건 미만이면 "이 배수는 믿지 말 것"**
> 을 같이 찍는다.

**그런데 8회 측정에서 한결같은 것이 하나 있다 — `naive` 열의 100% 값이다.**

| | 1% | 10% | 100% | 1%→100% |
|---|---|---|---|---|
| 장비 A (SF=0.5, 5회) | 5,662~7,691 | 306~391 | **44.5~72.4** | 79~130배 |
| 장비 B (SF=0.5, 1회) | 761 | 566 | **83.6** | 9배 |
| 장비 B (SF=10, 2회) | 742~866 | 524~684 | **63.4~80.2** | 9~14배 |

**100% 열은 규모도 장비도 안 가리고 44~84 tps 다.** 당연하다 — 그 조건에서 하는 일은
고객1 의 denorm 20,075 행을 갱신하는 것이고, 그 행수는 `setsize 5000` 이 만들어 내므로
SF 와 무관하게 같다. **구조가 정하는 바닥값**이다.

반대로 **1% 열은 장비가 정한다** — 761 vs 5,700, 7.5배 차이가 난다. 같은 장비 B 에서는
SF=0.5 와 SF=10 이 거의 같으므로(761 / 742·866) 규모가 아니라 **클라이언트·전송 경로**
쪽이다. 경합이 없는 구간에서는 서버가 한가해서 병목이 바깥에 있고, 경합이 생기면
서버 쪽 일이 지배해 환경 차가 사라진다.

그래서 붕괴 배수 자체(9배냐 130배냐)는 환경 함수이고, **"편중이 생기면 두 자릿수 배 가까이
무너진다"는 방향만 예외 없이 재현된다.** 읽을 때 믿을 값은 배수가 아니라 100% 열이다.
**락을 아예 안 써도 편중이 생기면 처리량이 무너진다.** 결론 9 의 근거는 `FOR SHARE`
손해 배수가 아니라 이쪽이어야 했다.

여기서 `FOR SHARE` 손해 배수보다 더 중요한 것이 **naive 열의 절대값**이다 —
7,691 → 391 → 67.8. **락을 아예 안 써도 1%→10% 구간에서 이미 20배가 무너진다.**
즉 편중의 주된 피해는 락이 아니라 **팬아웃 자체**(등급 1건 변경 = denorm 2만 행 갱신)이고,
`FOR SHARE` 가 거기에 얼마를 더 보태는지는 위에서 보듯 실행마다 다르다.
**락을 빼는 것은 이 문제의 해법이 아니다.**

**결론 9 — 정합성 락의 비용은 "무엇을 잠그느냐"가 아니라 "누가 그걸 건드리느냐"다.**
같은 `FOR SHARE` 가 어떤 서비스에서는 공짜이고 어떤 서비스에서는 처리량을 반 토막 낸다.
판단 기준은 락 범위의 절대 크기가 아니라 **그 범위가 실제 쓰기 트래픽과 얼마나 겹치는가**이며,
이것은 스키마가 아니라 **워크로드를 봐야 알 수 있다.**

### 격리수준을 올리면 어떻게 되는가 — `FOR SHARE` 수정본의 나머지 절반

위 검증은 전부 `READ COMMITTED` 에서였다. 상위 격리수준에서도 성립하는지가 숙제로 남아 있었다.

```bash
./scripts/tpch/t9-isolation-levels.sh          # 전부 (약 3분)
ONLY=1 ./scripts/tpch/t9-isolation-levels.sh   # 겨냥 해저드만
```

**① 같은 해저드, 세 격리수준 — 드리프트 열만 보면 안 된다**

A 가 고객1의 등급을 바꾸고 커밋하지 않은 사이, B 가 주문1을 고객1로 옮긴다
(→ 트리거가 `customer` 를 `FOR SHARE` 로 읽는다):

| 격리수준 | B 의 쓰기 | 파생 테이블 |
|---|---|---|
| READ COMMITTED | **성공** | 일치 |
| REPEATABLE READ | **실패 (40001)** | 일치 |
| SERIALIZABLE | **실패 (40001)** | 일치 |

오른쪽 열만 보면 셋 다 안전해 보인다. **RR/SER 에서 드리프트가 없는 것은 안전해서가 아니라
쓰기가 아예 일어나지 않아서다.** `FOR SHARE` 는 RC 에서 "기다렸다가 새 값을 읽는" 장치인데,
스냅숏이 고정된 RR/SER 에서는 같은 자리가 그대로 `could not serialize access due to concurrent
update` 가 된다. **상위 격리수준은 이 문제를 풀지 않는다 — 정합성 문제를 가용성 문제로 옮긴다.**

**② 부하에서 — 실패율과 재시도 비용** (고객 50명으로 좁혀 경합, 8 clients / 8초)

> ⚠️ **이 절의 이전 측정치는 전부 폐기했다.** 측정 트랜잭션 안의
> `DELETE FROM lineitem WHERE l_linenumber = 90+:client_id AND l_comment='t9iso'` 가
> lineitem PK 의 선행 컬럼(`l_orderkey`)을 못 써서 **인덱스를 통째로 순회하고 있었다.**
> SF=0.5 에서 회당 92.6ms, SF=10 에서 1.72초(`pg_stat_statements` 실측, 467회 평균).
> 트랜잭션 안에 그게 있으면 TPS 는 격리수준이 아니라 그 순회가 정한다.
> 실험 행 전용 부분 인덱스(`ON lineitem(l_linenumber) WHERE l_comment='t9iso'`)로
> 고쳤고 **0.115ms — 805배** 가 됐다. 아래는 고친 뒤 다시 잰 값이다.
>
> 옛 문서가 "SF=10 에서 TPS 가 142 → 9 로 떨어지는 것은 파생 테이블이 6,000만 행이라
> 트리거의 갱신이 디스크로 나가기 때문"이라고 적었는데 **그 인과는 틀렸다.**
> 8 clients ÷ 1.72초 = 4.6 tps 가 그 9 tps 의 정체다. 느린 이유를 데이터 규모에서 찾았지만
> 실제 원인은 쿼리 계획이었다 — **숫자가 맞아 보인다고 설명까지 맞는 것은 아니다.**

| 격리수준 | 재시도 | TPS | 실패 | 실패율 | 재시도 수 |
|---|---|---|---|---|---|
| READ COMMITTED | 없음 (`--max-tries=1`) | 261 | **0** | 0.0% | 0 |
| READ COMMITTED | 있음 (`--max-tries=10`) | 297 | 0 | 0.0% | 0 |
| REPEATABLE READ | 없음 | 1237 | **448** | 4.3% | 0 |
| REPEATABLE READ | 있음 | 440 | 2 | 0.1% | 116 |
| SERIALIZABLE | 없음 | 2099 | **1735** | 9.4% | 0 |
| SERIALIZABLE | 있음 | 925 | 52 | 0.7% | 374 |

**TPS 열을 생산성으로 읽으면 정확히 반대로 읽는다.** 실패한 트랜잭션은 일찍 죽으므로 싸다.
그래서 SERIALIZABLE·재시도없음이 표에서 제일 빠르다(2099 tps) — **더 많이 한 게 아니라
더 빨리 포기한 것이다**(실패 1735건). 고친 뒤에야 보이게 된 대비가 이것이다:

- `READ COMMITTED` 는 **실패가 0 이고 가장 느리다(261 tps).** 못 해서가 아니라 **기다려서**다 —
  `FOR SHARE` 가 앞 트랜잭션의 커밋을 기다린다. RR/SER 은 스냅숏이 고정돼 있어 기다리지 않고
  **죽는다.** 그래서 5~8배 빠르다. 같은 축으로 비교할 수 있는 값이 아니다.
- `REPEATABLE READ` 는 실패 448건(4.3%)이 생기고, 재시도하면 거의 전부 복구된다(남은 실패 2건).
  대신 TPS 가 1237 → 440 으로 **64% 준다.** 실패하던 트랜잭션이 이제 끝까지 가기 때문이다
  (기다림 포함). **재시도 없음의 높은 TPS 는 잃은 일을 세지 않은 값이었다.**
- `SERIALIZABLE` 은 실패가 **RR 의 3.9배**다. RR 은 "내가 잠근 행이 그 사이 바뀌었다"만 잡지만
  SER 은 **읽기-쓰기 의존성까지** 잡기 때문이다. 재시도를 붙여도 52건이 10번을 다 쓰고 실패했다.

> **재현성**: SF=0.5 에서 두 번 실행했고 값이 붙는다 — RC 276/261, RR 실패 381/448,
> SER 실패 1647/1735, SER÷RR 배수 4.3/3.9. 배수는 스크립트가 측정에서 계산해 찍는다.
> **고치기 전 6회 측정에서 나온 6~11배는 폐기한다** — 순회가 지배하던 조건의 값이다.

**③ 실패가 잔해를 남기는가 — 아니다. 그게 위험하다**

직렬화 실패를 낸 뒤(실측 2,028~2,183건 — 스크립트가 그 회차의 합계를 찍는다) 파생 테이블 불일치는 **0 행**이었다. 실패한 트랜잭션은 통째로
롤백되므로 트리거가 쓴 파생 행도 같이 사라진다. 그래서 상위 격리수준의 대가는 "깨진 데이터"가
아니라 **안 된 일**이고, **정합성 점검으로는 이 손실이 안 잡힌다.** 재시도 정책이 필요한지는
데이터를 봐서 알 수 없고 실패율을 재야 안다.

> **결론 10 — 격리수준을 올리는 것은 파생 데이터 정합성 문제의 해법이 아니다.**
> 세 수준 모두 파생 테이블을 깨뜨리지 않지만, RC 는 기다렸다 쓰고 RR/SER 은 실패하고 물러난다.
> 이 워크로드에서는 `RC + FOR SHARE` 가 이미 정합성을 주므로 올려서 **새로 얻는 것이 없고
> 비용만 있다.** 그리고 **재시도 정책 없는 애플리케이션에 `SERIALIZABLE` 을 켜는 것은 설정
> 변경이 아니라 사고다** — 실측 14~27% 의 쓰기가 조용히 사라진다.

실무적 함의: 대형 계정이 존재하고 그 계정의 주문에 쓰기가 몰리는 시스템이라면,
행 단위 `FOR SHARE` 대신 **다른 정합성 전략**(변경 큐 + 비동기 전파 + 정합성 배치,
또는 애초에 그 컬럼을 반정규화하지 않기)을 검토해야 한다.
→ 그 대안을 실제로 구현해 잰 것이 다음 절이다.

### 대안 — 변경 큐 + 비동기 전파는 무엇을 사고 무엇을 파는가

```bash
./scripts/tpch/t9-change-queue.sh          # 8 clients / 15초
```

동기 트리거를 **변경 큐 + 백그라운드 워커**로 바꿔, 같은 데이터·같은 워크로드에서 비교했다.

```sql
-- 큐 적재 트리거: 팬아웃만큼 일하지 않고, 키 하나만 남기고 즉시 끝난다
CREATE FUNCTION enq_cust() RETURNS trigger AS $$
BEGIN
  IF NEW.c_mktsegment IS DISTINCT FROM OLD.c_mktsegment THEN
    INSERT INTO denorm_queue(kind,k1) VALUES ('cust', NEW.c_custkey);
  END IF; RETURN NEW;
END $$ LANGUAGE plpgsql;

-- 워커: 배치를 claim 하고 **진실을 다시 읽어** 덮어쓴다
WITH claimed AS (
  DELETE FROM denorm_queue WHERE id IN (
    SELECT id FROM denorm_queue ORDER BY id LIMIT batch FOR UPDATE SKIP LOCKED)
  RETURNING kind,k1,k2,enq_at)
SELECT ... array_agg(DISTINCT k1) FILTER (WHERE kind='cust') ... FROM claimed;

UPDATE lineitem_denorm d SET c_mktsegment = cu.c_mktsegment
  FROM orders o JOIN customer cu ON o.o_custkey = cu.c_custkey
 WHERE d.l_orderkey = o.o_orderkey AND cu.c_custkey = ANY(ck)
   AND d.c_mktsegment IS DISTINCT FROM cu.c_mktsegment;
```

**이 설계에서 정합성을 만드는 것은 두 가지 성질이고, 둘 다 필수다.**

1. **큐에는 값이 아니라 키만 넣는다.** 워커가 적용 시점에 진실을 다시 읽으므로
   멱등하고 순서에 무관하다. 큐가 재정렬되든 중복되든 결과가 같다.
   값을 큐에 실었다면 순서 보장이 필요해지고, 그 순간 큐는 락만큼 비싸진다.
2. **원본 변경과 큐 INSERT 가 같은 트랜잭션에서 커밋된다.**
   워커가 큐 항목을 볼 수 있다는 것은 그 변경도 이미 커밋되어 보인다는 뜻이다.
   그래서 워커는 **낡은 값을 읽는 것이 원리적으로 불가능**하다.
   §T-9 동시성 절에서 본 `READ COMMITTED` 경쟁이 여기서는 단순한 **지연**이 된다.

> 이것이 트랜잭셔널 아웃박스(transactional outbox)가 이중 쓰기(dual write)와
> 결정적으로 다른 지점이다. 큐를 외부 브로커에 직접 쏘면 성질 2가 깨지고,
> 그 순간 "메시지는 갔는데 DB는 롤백" 또는 그 반대가 생긴다.

**① 쓰기 경로 지연** (고객 등급 1건 변경, 5회 최소값)

| 고객1 주문수 | denorm 행 | 동기 naive | 동기 `FOR SHARE` | 큐 | 큐/naive |
|---|---|---|---|---|---|
| 10 | 68 | 4.4 ms | 4.4 ms | 2.4 ms | 0.55배 |
| 100 | 450 | 6.9 ms | 7.8 ms | 2.5 ms | 0.36배 |
| 1,000 | 3,992 | 32.7 ms | 43.7 ms | 2.3 ms | 0.07배 |
| 5,000 | 20,113 | 147.7 ms | 222.3 ms | 2.3 ms | **0.02배** |

동기 트리거는 팬아웃에 비례해 커지고, 큐는 **팬아웃과 무관하게 2.3ms 상수**다.
단 이 시점에 파생 테이블은 아직 안 고쳐졌다 — **일이 사라진 게 아니라 미뤄졌을 뿐이다.**

**② 피해 반경** (5,000주문 고객의 등급 변경 트랜잭션이 열린 동안, 무관한 `UPDATE orders`)

| 동기 naive | 동기 `FOR SHARE` | 큐 |
|---|---|---|
| 2,712 ms | 2,863 ms | **735 ms** |

여기서 앞 절의 이해가 하나 교정된다 — **`FOR SHARE` 를 빼도 대형 고객에서는 어차피 막힌다.**
naive 도 `lineitem_denorm` 2만 행을 갱신하며 행 락을 잡고, 그것이 `sync_ord` 경로와 겹치기 때문이다.
락을 피하는 방법은 `FOR SHARE` 를 빼는 것이 아니라 **경로 자체를 임계 경로 밖으로 옮기는 것**이다.
(큐도 0은 아니다. 큐 테이블과 공용 자원에서 경합이 남는다.)

**③ 처리량 — 자연 분포에서는 큐가 이기지 않는다**

| 구성 | 자연 분포 tps | 대비 | 편중 tps | 대비 |
|---|---|---|---|---|
| A. 트리거 없음(정합성 포기) | 4,932 | 1.00배 | 6,073 | 1.00배 |
| B. 동기 naive | 3,521 | 1.40배 | 48.8 | **124배** |
| C. 동기 `FOR SHARE` | 3,225 | 1.53배 | 24.4 | **249배** |
| D. 큐 (워커 OFF) | 4,660 | 1.06배 | 6,268 | 0.97배 |
| E. 큐 (워커 ON) | 3,308 | 1.49배 | **4,051** | 1.50배 |

이 표가 이 실습의 핵심이고, 읽는 법이 세 가지다.

- **자연 분포에서 E(3,308)와 C(3,225)는 사실상 같다.** 큐는 처리량을 사주지 않는다.
  총 일의 양이 같기 때문이다. 큐가 사주는 것은 **쓰기 지연(①)과 피해 반경(②)** 이다.
- **편중이 생겨야 갈린다.** 동기는 124~249배로 무너지고 큐는 1.50배를 유지한다(E는 C 대비 **166배**).
  무너지는 이유는 락 그 자체가 아니라 **모든 트랜잭션이 20만 행짜리 전파 트랜잭션 뒤에
  줄을 서기** 때문이며, 큐는 그 줄서기를 없앤다.
- **D(워커 OFF)를 시스템 처리량으로 읽으면 안 된다.** D가 보여주는 것은 애플리케이션 체감 지연뿐이고,
  남은 드리프트는 "틀렸다"가 아니라 "아직 안 됐다"이다. 비교 대상은 E다.

> ⚠️ **앞 절의 "편중 시 2.21배"와 여기 "249배"는 모순이 아니라 구성이 다르다.**
> 락 범위 실험은 `sync_cust` **한 경로만** 설치했고, 여기는 3경로를 모두 설치했다.
> `sync_ord` 가 `customer` 행을 `FOR SHARE` 로 읽으므로 **주문 갱신 전부가 등급 변경 뒤에 줄을 선다.**
> 경로를 하나 더 붙였을 뿐인데 손해가 2배에서 249배가 됐다 —
> **반정규화 유지 비용은 경로 수에 선형이 아니라 경로 간 상호작용에 지배된다.**
> 트리거를 하나씩 검증하고 안심하면 안 된다는 뜻이다.

**④ 미뤄진 일은 어디로 갔나** (편중 워크로드, 워커 1개 / 배치 1,000 / 4 CPU)

| 배치 수 | 큐 항목 | 실작업 키 | 합침 절감 | 평균 지연 | 최대 지연 |
|---|---|---|---|---|---|
| 99 | 97,347 | 90,748 | 6.8% | **4,424 ms** | **6,652 ms** |

부하 종료 시점 큐 잔량 37,253건 → 소진까지 5,184ms, 최종 드리프트 0.
**지연창 4~7초**가 큐가 판 대가다. 합침 절감이 6.8%로 낮은 것은 **항목 수 기준**이기 때문이고
(`ord`/`line` 키는 대부분 서로 다르다), 실제 절감은 `cust` 경로에 몰려 있다 —
한 배치의 `cust` 항목 수십 건이 `array_agg(DISTINCT ...)` 로 원소 1개가 되어
2만 행짜리 UPDATE 를 **한 번만** 돌게 만든다. 동기 트리거였다면 수십 번 돌 일이다.
**큐의 진짜 절감은 "미룸"이 아니라 "합침"에서 나온다.**

**⑤ 정합성** — §T-9 동시성 절의 H1 경쟁을 큐에서 그대로 재현했다.
전파 전 드리프트 40,226 → `denorm_drain()` 2회 후 **0**.
성질 2 때문에 워커는 낡은 값을 읽을 수 없고,
동기 naive 의 **정합성 문제가 큐에서는 가시성 문제**로 성질이 바뀐다.

**⑥ 워커가 죽으면 드리프트는 무한정 남는다.**
큐 유실을 시뮬레이션하니 44,070건이 영구히 어긋났다. 전량 대사(reconciliation)로 복구되며
**300만 행 풀스캔 3,262ms**. 즉 **큐는 대사 배치를 대체하지 않고 요구한다.**
"비동기라서 싸다"가 아니라 "비동기라서 운영 대상이 하나 늘었다"가 정확한 서술이다.

**결론 10 — 큐는 비용을 없애지 않는다. 임계 경로 밖으로 옮기고 배치로 합칠 뿐이다.**

| | 산 것 | 판 것 |
|---|---|---|
| 변경 큐 + 비동기 전파 | 쓰기 지연 상수화(2.3ms, 팬아웃 무관)<br>피해 반경 축소(2,863 → 735ms)<br>편중 하 처리량 유지(24 → 4,051 tps) | **4~7초 지연창**<br>큐·워커라는 운영 대상<br>상시 대사 배치(3.3초/300만 행)<br>**"읽는 쪽이 낡은 값을 견디는가"라는 새 요구사항** |

그리고 팬아웃 자체가 감당 불가라면 큐도 못 구한다 — 처리량 대신 **지연이 무한정 늘 뿐**이다.

→ 그래서 실무의 질문은 "정합성이 중요한가"가 아니다. 그건 언제나 중요하다.
실제 질문은 **"읽는 쪽의 지연 예산이 얼마인가"** 이고, 그것이 전략을 고른다.

| 지연 예산 | 선택 |
|---|---|
| 0 (읽는 즉시 최신이어야 함) | 동기 + `FOR SHARE`. 대신 편중을 감당할 수 있어야 한다 |
| 초 단위 허용 | 변경 큐 + 비동기 전파 + 대사 배치 |
| 어느 쪽도 감당 못 함 | **그 컬럼을 반정규화하지 않는다** (§T-8의 인덱스로 돌아간다) |

### 큐 튜닝 — 지연창은 손잡이로 줄이는 값이 아니라 "구간"이다

```bash
./scripts/tpch/t9-queue-tuning.sh          # 8 clients / 12초 / -R 800 / 3(핵심축 5) 라운드
```

앞 절의 4.4초는 **설정 하나(워커 1 / 배치 1,000)의 결과**였다. 두 손잡이를 축으로 훑는다.
이 실습은 산포가 커서 **중앙값과 범위를 함께** 내야 판단이 선다.

**① 배치 크기** (편중, 워커 1개, `-R 800`, 5라운드 교차)

| 배치 | 지연 중앙값 | 지연 범위 | 최대 지연 | 잔량 |
|---|---|---|---|---|
| 100 | 1,581 ms | 166~8,746 | 2,218 ms | 2,991 |
| 500 | 1,278 ms | 239~3,466 | 2,190 ms | 2,942 |
| 2,000 | **121 ms** | **53~249** | 1,112 ms | 261 |

중앙값 차이(13배)보다 **범위**가 중요하다. 작은 배치의 166~8,746ms 는 "느리다"가 아니라
**따라잡기가 불안정하다**는 뜻이다 — 따라잡으면 수백 ms, 한 번 밀리면 적체가 스스로를 키워
수천 ms 로 간다(쌍봉 분포). 배치 2,000 은 중앙값이 낮을 뿐 아니라 **범위가 좁다.**

**② 워커 수** (편중, 배치 2,000, `-R 800`, 5라운드 교차)

| 워커 | 지연 중앙값 | 지연 범위 | 잔량 |
|---|---|---|---|
| 1 | 309 ms | 89~774 | 1,931 |
| 2 | 267 ms | 184~371 | 1,186 |
| 4 | 447 ms | 232~995 | 3,346 |

1개와 2개는 **범위가 겹쳐 구분되지 않고**, 4개는 오히려 나쁘다.
같은 고객1의 denorm 행을 두고 서로 기다리는 데다, 4 CPU 를 8개 클라이언트와 나눠 갖는다.

**③ 자연 분포 대조** (배치 2,000, `-R 800`)

| 워커 | 지연 중앙값 | 지연 범위 | 잔량 | 합침배수 |
|---|---|---|---|---|
| 1 | **81 ms** | 73~176 | 66 | 1.2배 |
| 2 | 182 ms | 148~246 | 0 | 1.3배 |
| 4 | 601 ms | 386~824 | 0 | 1.6배 |

여기서 두 가지가 드러난다.
- **워커를 늘리면 여기서도 지연이 는다**(81 → 182 → 601). 핫키가 없으니 행 경합이 아니라
  순수한 CPU 경합이다. 즉 "워커를 늘리면 빨라진다"는 **어느 분포에서도 성립하지 않았다.**
- **편중 자체가 자릿수를 바꾸지는 않는다.** 워커 1개 기준 자연 81ms vs 편중 121~309ms 로
  같은 자릿수다. 자릿수를 바꾸는 것은 편중이 아니라 **따라잡지 못하게 되는 것**이다.

**④ 배치는 상한인가, 목표인가** (자연 분포, 저부하 `-R 200`, 워커 1개)

| 배치 | 지연 중앙값 | 지연 범위 |
|---|---|---|
| 100 | 59 ms | 58~227 |
| 2,000 | 57 ms | 14~58 |

사실상 같다. 워커가 배치가 차기를 기다리지 않고 `LIMIT batch` 로 **있는 만큼** 가져가기 때문이다.
**즉 batch 는 상한이지 목표가 아니고, 크게 잡아 손해가 없다.**
(배치가 찰 때까지 기다리는 설계였다면 여기서 큰 배치가 훨씬 불리하게 나왔을 것이다.
 큐를 직접 구현한다면 이 성질을 유지하는 것이 중요하다.)

**⑤ 포화 부하** (편중, 워커 1개, 무제한)

| 배치 | 부하 tps | 평균 지연 | 배치 횟수 | 배치당 항목 | **총 처리항목** | 적체 |
|---|---|---|---|---|---|---|
| 100 | 4,456 | 6,189 ms | 62 | 1,308 | 81,096 | 55,542 |
| 500 | 4,301 | 4,895 ms | 122 | 620 | 75,640 | 44,718 |
| 2,000 | 4,224 | 3,122 ms | 68 | 1,142 | 77,656 | 35,813 |

배치를 20배 키워도 **총 처리항목이 거의 같다**(7.6~8.1만). 배치당 항목이 늘면 배치 횟수가
그만큼 준다. **포화에서 배치 크기는 용량을 사주지 않는다.**

**결론 11 — 지연창은 손잡이로 연속적으로 줄이는 값이 아니라 "구간"이다.**

| 구간 | 지연 | 판별 |
|---|---|---|
| 따라잡는 중 | 수십~수백 ms, 범위 좁음 | 잔량이 0 으로 돌아온다 |
| 밀리기 시작 | 중앙값 수천 ms, 꼬리는 그 몇 배 | 잔량이 계속 남는다 |
| 포화 | 수렴하지 않음 | 적체가 단조 증가한다 |

배치 크기가 하는 일은 지연을 줄이는 게 아니라 **그 경계를 옮기는 것**이고,
워커 수는 어느 분포에서도 도움이 되지 않았다.
그래서 운영 지표는 "지연 몇 ms 목표"가 아니라 **"지금 따라잡고 있는가"** 여야 한다.
그 지표가 무너지면 손잡이가 아니라 **모델**을 봐야 한다 — 팬아웃을 줄이거나 핫 계정을 쪼개거나.

> ⚠️ **비교는 같은 스윕 안에서만 유효하다.** ①의 (워커1·배치2000)은 121ms, ②의 같은 조건은
> 309ms 로 2.5배 차이가 났다. 라운드 교차는 **스윕 내부의** 시간대 드리프트만 지운다.
> 스윕끼리의 절대값을 비교하면 안 되고, 축 하나를 바꾼 표 안에서만 읽어야 한다.

### 워커를 어떻게 깨울 것인가 — 폴링 / NOTIFY / 고정 창 / 적응형 창

```bash
pip install psycopg2-binary
./scripts/tpch/t9-notify-vs-poll.sh          # 8 clients / 12초 / 3 라운드
```

앞 절 ④에서 저부하 지연이 배치 100/2,000 둘 다 57~59ms 로 **배치와 무관하게 바닥이 잡혔다.**
용의자는 워커의 20ms 고정 sleep 이었고, 여기서 검증한다.

**왜 워커를 클라이언트로 내보냈는가.** plpgsql 로는 알림을 기다릴 수 없다 —
`pg_sleep()` 은 NOTIFY 로 깨지 않으므로 "알림이 올 때까지 블록"을 서버 안에서 표현할 방법이 없다.
그래서 워커를 파이썬으로 옮기되 **네 방식이 완전히 같은 코드·같은 `denorm_drain()`** 을 쓰게 했다.
각각 다른 언어로 짜면 깨우는 방식이 아니라 언어와 왕복 비용을 비교하게 된다.
①② 는 **전부 NOTIFY 를 발행하는 트리거**로 돌려 쓰기 경로를 동일하게 맞췄다.

겨루는 네 방식:
- **폴링** — 큐가 비면 고정 간격으로 잠들었다 다시 본다
- **NOTIFY** — 알림이 올 때까지 블록한다
- **고정 창(디바운스)** — 알림으로 깨우되 창 동안 더 모았다가 한 번에 처리
- **적응형 창** — 창 대신 **drain 사이 최소 간격**을 보장한다. 기다릴 시간을 *계산*하므로
  직전 drain 이후 이미 간격만큼 지났으면 한 톨도 안 기다린다.
  파라미터의 의미가 "얼마나 기다릴까"가 아니라 **"초당 몇 번까지 DB 를 찌를까"** 다.

```python
# 적응형: 기다릴 시간을 계산한다 — 한산하면 0, 바쁘면 자동으로 모인다
if a.mode == 'adaptive' and last_drain:
    wait = a.min_interval_ms / 1000.0 - (time.monotonic() - last_drain)
    if wait > 0:
        time.sleep(wait); conn.poll(); del conn.notifies[:]
```

네 방식을 **같은 스윕 안에서** 쟀다 — 스윕이 다르면 절대값을 비교할 수 없기 때문이다.

```python
# 놓친 알림이 없도록 순서가 중요하다.
#  1) 이미 도착해 버퍼에 있는 알림을 먼저 확인한다(있으면 즉시 재시도)
#  2) 없으면 소켓에서 기다린다. drain 과 select 사이에 도착한 알림은 소켓 버퍼에 남아
#     select 가 곧바로 readable 로 보고하므로 유실되지 않는다
conn.poll()
if conn.notifies:
    del conn.notifies[:]; continue
if select.select([conn], [], [], min(0.5, remaining))[0]:
    conn.poll(); del conn.notifies[:]
```

**① 저부하** (`-R 50`, 자연 분포, 배치 2,000, 3라운드 교차)

| 깨우는 방식 | 지연 중앙값 | 최대 지연 | 왕복 | 빈 폴링 | 배치당 항목 |
|---|---|---|---|---|---|
| 폴링 20 ms | 12 ms | 195 ms | 933 | 556 | 4.4 |
| **NOTIFY** | **2 ms** | 7 ms | 1,222 | 608 | 2.9 |
| 고정창 5 ms | 6 ms | 14 ms | 920 | 460 | 3.6 |
| 고정창 20 ms | 15 ms | 43 ms | 640 | 325 | 5.2 |
| **적응형 5 ms** | **3 ms** | 11 ms | **871** | 354 | 3.1 |
| 적응형 20 ms | 12 ms | 33 ms | 498 | 118 | 4.4 |

**가설이 확정됐다.** 지연 바닥이 폴링 간격의 절반이다. 앞 절에서 배치를 20배 바꿔도
꿈쩍 않던 값이 sleep 을 바꾸자 그대로 따라 움직였다.

**고정 창은 여기서 손해다** — 한산할 때는 창 안에 모일 것이 애초에 없어서 창이 그냥
기다림이 된다(지연이 창의 약 절반으로 붙는다: 5→6, 20→15 ms).
**적응형이 그 손해를 없앤다. 같은 파라미터에서 고정 창을 두 축 모두 이긴다** —
5ms: 지연 6→3 ms · 왕복 920→871 / 20ms: 지연 15→12 ms · 왕복 640→498.

**② 중부하** (`-R 800`) — 여기서 판이 뒤집힌다.

| 깨우는 방식 | 지연 중앙값 | 최대 지연 | 왕복 | 빈 폴링 | 배치당 항목 |
|---|---|---|---|---|---|
| 폴링 20 ms | 9 ms | 46 ms | 2,066 | 378 | 13.2 |
| NOTIFY | 2 ms | 30 ms | **7,078** | 1,905 | 4.4 |
| 고정창 5 ms | 3 ms | 37 ms | 4,213 | 737 | 6.4 |
| 고정창 20 ms | 9 ms | 25 ms | 1,988 | 365 | 13.9 |
| **적응형 5 ms** | 6 ms | 34 ms | **1,380** | **4** | 16.2 |
| 적응형 20 ms | 15 ms | 67 ms | 438 | **2** | 51.7 |

지연 순서는 그대로다 — 워커가 따라잡는 한 큐는 자주 비고, 비어 있는 동안은
"언제 깨느냐"가 곧 "언제 반영되느냐"다. 깨우는 간격은 **건강한 구간 전체에서** 지연을 지배한다.

**그런데 왕복 열에서 NOTIFY 가 7,078 로 압도적으로 많다.** 트랜잭션마다 알림이 하나씩
나가므로 알림 기반이 사실상 **트랜잭션 속도의 바쁜 폴링으로 퇴화**했다
(배치당 4.4항목 — 잘게 쪼개 일한다). "알림 기반은 조용하다"는 통념과 반대다.

고정 창이 그 지점을 고치고(5ms: 지연 +1ms 에 왕복 7,078 → 4,213),
**적응형은 한 발 더 간다 — 빈 폴링이 4 와 2 로 사실상 0 이다**(고정 창은 737/365).
페이싱 덕에 깨어날 때는 이미 일이 쌓여 있어 **헛왕복 자체가 사라진다.**
배치당 항목이 4.4 → 16.2 → 51.7 로 커지는 것이 그 기전이다.

곡선으로 보면 **적응형 5ms(6ms/1,380)가 고정창 20ms(9ms/1,988)와 폴링 20ms(9ms/2,066)를
두 축 모두에서 이긴다.** 같은 파라미터끼리는 적응형이 더 공격적으로 모을 뿐이다.

**③ NOTIFY 는 공짜가 아니다** (포화 부하, 워커 없이 쓰기 경로만)

| | tps | 범위 |
|---|---|---|
| 큐 INSERT 만 | 3,963 | 3,908~4,067 |
| 큐 INSERT + `pg_notify` | 2,526 | 2,518~2,587 |
| **쓰기 경로 비용** | **1.57배** | |

payload 를 비워 한 트랜잭션의 동일 알림이 하나로 합쳐지게 했는데도 이 값이다.

**결론 12 — 배치와 깨우는 간격은 경쟁 관계가 아니라 서로 다른 구간의 손잡이다.**

| 구간 | 지배 요인 | 듣는 손잡이 |
|---|---|---|
| 따라잡는 중(건강) | **깨우는 간격** | NOTIFY / 짧은 폴링 |
| 적체(불건강) | **처리 용량** | 배치·모델 (앞 절 ⑤) |

NOTIFY 는 처리량 대책이 아니라 **응답성 대책**이며, 심지어 처리량을 1.57배 깎는다.
**적체가 문제인 상황에 붙이면 오히려 악화된다.**

**결론 13 — 깨우는 방식의 파라미터는 고정값으로 두면 반드시 한쪽 구간에서 틀린다.**

| | 한산(`-R 50`) | 바쁨(`-R 800`) |
|---|---|---|
| NOTIFY 단독 | 최선(2 ms) | 왕복 폭증(7,078) |
| 고정 창 | 손해(모을 것이 없는데 기다린다) | 이득 |
| **적응형 창** | **고정 창을 두 축 모두 지배** | **빈 폴링 0 수렴** |

고정 창은 부하 구간마다 답이 갈리므로 **한 값으로 두 구간을 다 감당하지 못한다.**
부하가 오르내리는 시스템에서는 어느 값을 골라도 한쪽에서 틀린 값이 된다.
적응형은 대기 시간을 *계산*해 그 딜레마를 없앤다.

다만 적응형도 공짜가 아니다. 부하가 높으면 **페이싱이 곧 지연**이 되므로
(5ms → 6ms, 20ms → 15ms) 값은 **허용 지연**을 보고 정해야 한다.
그리고 부하가 높아지면 "창을 두고 모으는 것"과 "주기적으로 훑는 것"이 같은 동작으로
수렴한다 — 고정창 20ms(9ms/1,988)와 폴링 20ms(9ms/2,066)가 거의 겹치는 것이 그 증거다.

**큐 깊이 신호는 기각됐다.** "적응형은 시간만 보므로 일이 쌓여 있어도 기다린다 —
깊이를 보면 피할 수 있지 않은가"라는 가설로, drain 이 남은 깊이를 함께 돌려주고
(추가 왕복 없음) 깊이 ≥ 임계치면 페이싱을 건너뛰는 `qdepth` 모드를 같은 스윕에서 쟀다.

| 구간 | 적응형 5ms | 큐깊이 5ms | 판정 |
|---|---|---|---|
| 한산 `-R 50` | 4ms / 왕복 883 | 4ms / 왕복 878 | 동일 — 신호 발화 없음 |
| 바쁨 `-R 800` | 5ms / 왕복 1,420 | 6ms / 왕복 1,295 | 동일(편차 범위) |
| 버스트 소진 (2만 건 적체) | 1,508~1,818ms | 1,900~1,927ms | 이득 없음 |

정상 구간에서는 페이싱 간격 동안 쌓이는 항목(~4건)이 임계치에 한참 못 미쳐 발화 자체가
없고, 버스트에서는 이론상 절약(페이싱 × 배치 수 ≈ 180ms)이 배치 작업 시간(1.5~1.9초)에
묻힌다. 임계치를 발화하게 낮추면 NOTIFY 로 돌아갈 뿐이다.

**결론 14 — 합침은 기다림 그 자체다. 기다림을 건너뛰면 합침도 같이 사라진다.**
왕복 절감(모아서 크게)과 지연 절감(즉시 처리)은 같은 손잡이의 양끝이라, 신호를 하나 더
단다고 둘 다 가질 수는 없다. 페이싱 값은 **읽는 쪽의 허용 지연**으로 정한다.

실무 조합은 **NOTIFY + 적응형 페이싱 + 타임아웃 폴링 병행**이다.
NOTIFY 는 저장되지 않으므로 워커가 죽어 있는 동안 발행된 알림은 사라진다 —
알림만 믿으면 재시작 직후 남은 큐를 영영 못 집는다.
**큐 테이블이 진실이고 알림은 힌트일 뿐**이라는 원칙을 지켜야 한다.

### ⑤ NOTIFY 가 폴링보다 나빠지는 경계는 어디인가

```bash
ONLY=5 ./scripts/tpch/t9-notify-vs-poll.sh 8 10 1
```

①은 `-R 50` 에서 NOTIFY 가 최선이라 했고 ②는 `-R 800` 에서 NOTIFY 의 왕복이 제일 많다고 했다.
그 사이를 훑어 경계를 찾았다. 비교 상대는 **폴링 1ms**(지연 바닥이 가장 낮은, 가장 공격적인 폴링).

| 목표 | 달성 tps | NOTIFY 왕복 | 폴링 1ms 왕복 | 적응형 5ms 왕복 |
|---|---|---|---|---|
| -R 50 | 49 | 873 | 6,759 | 727 |
| -R 200 | 199 | 2,428 | 4,794 | 885 |
| -R 800 | 797 | 3,001 | 3,436 | 717 |
| **-R 1600** | **1,599** | **1,541** | **1,564** | 256 |
| -R 3200 | 2,432 | 241 | 528 | 139 |

**경계는 초당 1,000~1,600 커밋 부근이다.** 그 아래에서는 NOTIFY 가 왕복도 적고 지연도 낮다.
정체는 간단하다 — **폴링의 왕복은 시간이 정하고(부하와 무관), NOTIFY 의 왕복은 트랜잭션 수가
정한다.** 그래서 커밋 속도가 폴링의 **실제 왕복률**을 넘어서는 순간 역전된다.
(간격이 1ms 라고 초당 1,000회가 되지 않는다 — 왕복 자체에 시간이 걸려 이 장비에서는 약 680회였다.
경계를 정하는 것은 설정값이 아니라 그 실측 왕복률이다.)

높은 쓰기율에서 NOTIFY 의 왕복이 **다시 줄어드는** 것도 보인다. 커밋이 빨라지면 한 번 깨어나는
사이에 알림이 여러 개 쌓여 자연스럽게 합쳐지기 때문이다. 적응형은 전 구간에서 평평하다 —
**이 경계 자체를 없앤다.**

> 이 절의 절대 지연값은 회차에 따라 흔들린다. 이 실습이 `lineitem` 에 행을 넣었다 지우기를
> 수만 번 반복해 **테이블이 부풀기 때문**이다. 여러 번 돌리면 drain 이 느려져 낮은 쓰기율에서도
> 잔량이 붙는다 — 측정이 아니라 누적 상태를 재게 된다. 그래서 절 시작에 `VACUUM (ANALYZE)` 를
> 돌린다. **왕복 열의 추세와 교차 지점은 그 드리프트와 무관하게 재현된다.**

### ⑥ 적체 구간 — 기전까지 규명. 그리고 중간에 내가 틀렸다

```bash
ONLY=6 ./scripts/tpch/t9-notify-vs-poll.sh 8 10 3
```

⑤까지는 잔량이 0 이었다(워커가 계속 따라잡았다). **적체는 쓰기율만 올려서는 안 만들어진다** —
이 장비의 pgbench 로는 워커를 못 이긴다(`-R 3200` 에서도 대개 0). **항목 하나를 비싸게** 만든다:
주문 5,000건을 고객 1에게 몰면 그 고객 등급 변경 **1건이 파생 약 20,000행 갱신**이 된다.

| 깨우는 방식 | 달성 tps | 지연 중앙 | 왕복 | 잔량 | cust 배치 | cust 합 |
|---|---|---|---|---|---|---|
| NOTIFY | 404 | 37 ms | 939 | 4 | 112 | 8,754 ms |
| 폴링 20ms | 389 | 34 ms | 383 | 18 | 115 | 8,439 ms |
| 적응형 5ms | 395 | 35 ms | 347 | 91 | 110 | 8,768 ms |

**기전 — 오른쪽 두 열이 답이다.**

이 워크로드에서 비싼 일은 **단 하나**다. `denorm_drain` 을 문장 단위로 계측해 보면:

| 문장 | 시간 | 갱신 행수 |
|---|---|---|
| **고객 등급 전파 UPDATE** | **9,714 ms** | 889,092 |
| 주문 전파 UPDATE | 241 ms | 15,156 |
| lineitem UPSERT | 88 ms | 3,913 |
| 큐 claim (DELETE…RETURNING) | 43 ms | – |
| 큐 깊이 count | 8 ms | – |

**drain 시간의 약 97% 가 한 문장이다.** 그리고 `drain` 은 한 배치 안의 같은 고객을 `DISTINCT` 로
접어 UPDATE 를 **한 번만** 한다. 그래서 총 비용 = **(cust 항목이 들어 있던 배치 수) × 회당 비용**
이고, 배치 안에 그 고객이 1건 있든 10건 있든 값이 같다.

세 방식의 `cust 배치` 가 110~115 로 같고 `cust 합` 도 8.4~8.8초로 같다 — **세 방식이 같은 일을
한다.** 그 합계가 측정 시간(10초)에 육박하니 워커는 **100% 포화**다. 그 상태에서 잔량을 정하는 것은
깨우는 방식이 아니라 **비싼 항목의 도착률 × 항목당 비용**이고, **깨우기로는 손댈 수 없는 값이다.**

> ⚠️ **정정 — 이 절을 한 번 반대로 적었다.** 처음 ⑥을 만들었을 때 세 방식을 **고정 순서로 1회씩**
> 쟀고, 항상 맨 앞이던 NOTIFY 가 지연 123~135ms 로 혼자 나빠 보였다. 그래서 "예상이 반증됐다 —
> 적체 구간에서 방식 차이가 가장 크게 벌어지고 NOTIFY 가 최악이다"로 썼다. **틀렸다.**
> 3라운드 교차로 다시 재니 34~37ms 로 셋이 구분되지 않는다. 계측판 `drain` 으로도, 배치 간격
> 분해로도 같은 결론이었다. **순서가 만든 값이었고, §T-0 원칙 6(교차 측정)을 스스로 어겨서 생긴
> 오답이다.** 이 랩이 §T-8 에서 똑같은 실수를 한 번 하고 원칙으로 적어 둔 바로 그것이다.

→ **처음 가설이 맞았다: 적체 구간에서는 깨우는 방식이 의미를 잃는다.**
실무 규칙도 그에 맞춰 바뀐다 — 밀리기 시작하면 **깨우는 방식을 바꾸는 것은 답이 아니다.**
손댈 곳은 **항목당 비용**(팬아웃이 큰 전파를 쪼개거나 증분화)이거나 **도착률**이다.
①②(따라잡는 구간)에서는 깨우는 방식이 지연을 지배했다 —
**같은 손잡이가 구간에 따라 전부이기도 하고 아무것도 아니기도 하다.**

> **이 절이 오래 재현되지 않았던 이유가 밝혀졌다 — pgbench 워크로드 파일의 `END;` 누락이다.**
> `BEGIN;` 으로 열고 커밋이 없으면 매 반복의 쓰기가 연결 종료 시 통째로 롤백된다. 그런데
> **pgbench 는 "failed 0" 으로 보고하고 tps 도 정상으로 찍는다.** 그러면 큐가 비고 워커가
> 아무 일도 안 하는데 출력은 "지연 0 / 왕복 2" 라 **고장이 아니라 결과처럼 보인다.**
> 한 줄이 없어서 절 하나를 원인도 모른 채 통째로 지웠던 것이다.
> 같은 유형을 찾으려고 `t9-*.sh` 의 pgbench 파일 8개를 전부 훑었고, 문제는 그 하나뿐이었다.

**결론 8 — 파생 데이터의 정합성은 단일 세션 테스트로 보증되지 않는다.**
소박한 트리거는 순차 실행에서 3,000,583행 전부를 정확히 맞췄지만,
동시성에서는 **조용히 어긋난다.** 더 나쁜 것은 무작위 워크로드로는 그 사실이 드러나지도
않았다는 점이다(드리프트 0이 나왔다). **정합성 결함은 부하 테스트가 아니라
"이 두 트랜잭션이 겹치면 어떻게 되는가"를 손으로 따져서 찾아야 한다.**

그리고 이것은 §T-9 반정규화의 비용 항목에 하나를 더한다 —
**설계 난이도.** 조회를 6배 빠르게 만드는 대가로, 동시성 하에서 옳은 트리거를
설계하고 검증할 책임이 생긴다.

**그래서 §T-9의 최종 손익은 이렇게 읽어야 한다.**

| | 얻는 것 | 잃는 것 |
|---|---|---|
| ④ 반정규화 + 동기 트리거 | 조회 324.7 → 53.4 ms (**6배**) | 모든 쓰기 **1.5~3.2배**, 저장 289MB, 스키마 결합도 상승,<br>편중 시 처리량 **최대 249배** 붕괴 |
| ④' 반정규화 + 변경 큐 | 위와 같은 조회 이득 +<br>쓰기 지연 상수화, 편중 내성 | 쓰기 **1.49~1.50배**, **4~7초 지연창**,<br>큐·워커·대사 배치라는 운영 부담 |

읽기:쓰기 비율이 압도적으로 읽기 쪽이고, 그 조회가 자주 실행되며,
다른 방법(§T-8의 인덱스)으로는 목표를 못 맞출 때에만 성립하는 거래다.
셋 중 하나라도 아니라면 하지 않는 편이 낫다.

그리고 셋을 만족해서 하기로 했다면, **네 번째 질문이 남는다 — 읽는 쪽의 지연 예산.**
그 답이 동기와 큐를 가른다. 조회 이득(6배)은 두 경로가 같고, 갈리는 것은 전부 쓰기 쪽이다.

---

# PART 2. Cary Millsap 《Optimizing Oracle Performance》

## M-1 | 1·2장 Method R — "중요한 행위의 가장 큰 응답시간 요소부터"

이 랩의 모든 실습에 적용할 **작업 순서 원칙**:

1. 목표를 "시스템을 빠르게"가 아니라 "q05를 3초→1초로"처럼 특정 쿼리+수치로 명세한다
   (책의 '악마의 제니 테스트': 캐시히트율 99% 달성해도 q05가 안 빨라지면 실패다).
2. 그 쿼리의 응답시간 분해(`EXPLAIN ANALYZE`의 노드별 actual time)에서 가장 큰 항목부터 공략한다 — 암달의 법칙.
3. 개선 후 반드시 같은 조건에서 재측정한다 (`run --warmup=1 --iterations=3`이 그 용도).

**잘못된 명세 체험** — "buffer hit ratio를 올리자"는 목표가 왜 실패하는지 직접 확인한다:

```bash
# ① 기준선 측정
./gradlew :tpch:bootRun --args="run --db=postgres --query=q09 --iterations=5"

# ② docker/postgres/postgresql.conf 에서 shared_buffers 를 1GB → 4GB 로 수정
#    (docker-compose.yml 의 shm_size 도 함께 늘려야 할 수 있다)
cd docker && docker compose restart postgres && cd ..

# ③ 워밍업을 충분히 준 뒤 재측정 → hit ratio 는 올라가지만 시간은?
./gradlew :tpch:bootRun --args="run --db=postgres --query=q09 --warmup=3 --iterations=5"
./gradlew :pgbench-lab:bootRun --args="monitor"   # hit_pct 확인
```

q09는 정렬·집계 비용이 지배하므로 버퍼를 늘려도 거의 안 빨라진다.
반면 §T-8의 결합 인덱스 하나가 훨씬 큰 효과를 낸다.
**"전역 지표 개선 ≠ 내 쿼리 개선"** 을 몸으로 확인하는 실습이며,
책 2장의 '악마의 제니 테스트'가 걸러내려던 바로 그 명세 오류다.
실험 후 `shared_buffers` 는 원복한다.

## M-2 | 3·5·6장 확장 SQL 트레이스(10046)의 현대적 대응

책의 트레이스 통계 c(CPU), e(경과), p(물리읽기), cr(논리읽기)는 PostgreSQL에서 이렇게 얻는다:

```sql
-- 세션 수준 "트레이스" 켜기. 이 세션에서만 적용되며 재시작이 필요 없다.
LOAD 'auto_explain';
SET auto_explain.log_min_duration = 0;   -- 모든 쿼리 (ms 단위, 0 = 전부)
SET auto_explain.log_analyze = on;
SET auto_explain.log_buffers = on;
SET auto_explain.log_nested_statements = on;   -- 함수 내부 쿼리까지 (10046의 dep>0 에 대응)

-- 이후 이 세션에서 실행하는 모든 쿼리의 계획이 서버 로그에 남는다
SELECT count(*) FROM lineitem WHERE l_shipdate > date '1998-01-01';
```

```bash
# 로그 확인 (다른 셸에서)
docker logs --tail 50 tuninglab-postgres
```

주의: `LOAD 'auto_explain'` 은 **현재 세션에만** 적용된다.
모든 세션을 자동으로 추적하려면 `docker/postgres/postgresql.conf` 의
`shared_preload_libraries` 에 `auto_explain` 을 추가하고 재시작해야 한다
(기본 설정에는 `pg_stat_statements` 만 들어 있다).
책 6장이 경고한 "타인 세션 트레이스"와 같은 구도다 — 내 세션은 쉽고, 남의 세션은 준비가 필요하다.

| 10046 통계 | EXPLAIN (ANALYZE, BUFFERS) 대응 |
|---|---|
| e (경과시간) | actual time / Execution Time |
| c (CPU) | e - I/O Timings (track_io_timing=on) |
| p (물리읽기) | Buffers: shared read |
| cr (논리읽기) | Buffers: shared hit |
| r (행수) | actual rows |

책 6장의 경고("행위의 시작~끝 전체를 수집하라")는 `pg_stat_statements_reset()` 후
**정확히 대상 작업만** 실행하고 조회하는 습관으로 대응한다: pgbench-lab의 `reset-stats` 명령이 그 용도.

## M-3 | 8장 V$ 뷰의 한계와 올바른 사용

pgbench 실습으로 재현: 전역 뷰(pg_stat_database)만 보면 놓치는 것을 확인한다.

```bash
./gradlew :pgbench-lab:bootRun --args="reset-stats"
./gradlew :pgbench-lab:bootRun --args="run --clients=8 --seconds=30 --scale=10"
./gradlew :pgbench-lab:bootRun --args="monitor"
```

`monitor`의 첫 섹션(전역 hit ratio)은 좋아 보여도, pg_stat_statements 섹션(문장 단위)에서
특정 UPDATE가 시간을 독식하는 걸 볼 수 있다 — "집계 데이터에서 세부를 유추할 수 없다"(1장 원칙)의 재현.

## M-4 | 9장 대기열 이론 — R = S + W, 무릎(knee) 찾기

**핵심 실습.** 동시성을 늘려가며 TPS와 latency 곡선을 그린다:

```bash
for c in 1 2 4 8 16 32 64; do
  ./gradlew :pgbench-lab:bootRun --args="run --clients=$c --seconds=20 --scale=10"
done
# 각 결과의 TPS, p95, p99를 표로 기록
```

관찰 포인트 (책의 M/M/m 곡선 그대로):

- 무릎 이전: TPS 선형 증가, p95 안정 (S만 존재)
- 무릎 근처: TPS 증가 둔화, p95가 서서히 상승 (W 발생 시작)
- 무릎 이후: TPS 정체/하락, **p99가 폭증하고 변동성 급증** (W 지배)

> **⚠️ "무릎 = CPU 코어 수" 로 읽지 마라.** 여기 `clients ≤ CPU 코어수` 라고 적어 뒀었고,
> 아래 pgbench 표에서도 무릎이 정확히 4(코어 수)에 왔기 때문에 **교과서 그대로**라고
> 결론지었다. 그 뒤 같은 질문을 다른 워크로드·다른 장비에 던져 보니 **아니었다.**
> 무릎의 위치는 **"한 트랜잭션이 CPU 를 붙잡는 비율"** 이 정한다 — 실측은 아래에 있다.

sysbench-lab에서 동일 실험(`--threads` sweep)을 하고, `--hot=true`를 켜면
서비스 채널(m)이 CPU가 아니라 **행 락 1개**로 줄어든 극단적 대기열이 된다 — errors(락 대기) 폭증 관찰.

### 참고: 실제 측정값 (PostgreSQL 16.13, **4 CPU 코어**, scale=10 / accounts 100만, 20초씩)

| clients | TPS | avg | p95 | p99 | max | W = R − S |
|---|---|---|---|---|---|---|
| 1 | 1,327 | 0.75 ms | 1.09 | 1.47 | 25.7 | — (기준 S=0.75) |
| 2 | 2,699 | 0.74 | 1.04 | 1.40 | 39.5 | ~0 |
| **4** | **4,642** | 0.86 | 1.39 | 2.01 | 25.4 | 0.11 ms (13%) |
| 8 | 4,367 | 1.81 | 3.66 | 5.64 | 45.7 | 1.06 ms (59%) |
| 16 | 4,520 | 3.45 | 7.42 | 11.61 | 54.6 | 2.70 ms (78%) |
| 32 | 3,463 | 8.71 | 23.53 | 41.18 | 124.0 | 7.96 ms (91%) |
| 64 | 3,103 | 18.02 | 59.08 | 105.35 | 316.6 | **17.27 ms (96%)** |

**이 워크로드·이 장비에서는 무릎이 CPU 코어 수(4)와 같은 자리에 왔다.**
다만 **그게 일반 규칙이 아니라는 것**이 뒤에 나온다(바로 아래 표).

- **1→4**: TPS 가 1,327 → 4,642 로 **3.50배**(선형에 가깝다). 그동안 avg 는 0.75 → 0.86 으로
  거의 움직이지 않는다. 응답시간이 **전부 S**이고 W 가 없다는 뜻이다.
- **4→8**: TPS 는 오히려 줄었는데(4,642 → 4,367) avg 는 **2배**가 된다(0.86 → 1.81).
  더 내지 못하는 처리량을 대기로 지불하기 시작하는 지점 — 이것이 무릎이다.
- **8→64**: TPS 는 **33% 하락**(4,642 → 3,103)하는데 p99 는 **52배 폭증**(2.01 → 105.35).

**무릎 이후에 동시성을 늘리는 것은 손해가 아니라 순손실이다.** clients=64 는 clients=4 보다
처리량이 적으면서 p99 는 52배 나쁘다. Millsap 의 `R = S + W` 에서 W 가 응답시간의 96% 를
차지하는 구간이며, 이때 튜닝해야 할 것은 쿼리가 아니라 **동시성 그 자체**다.

> 커넥션 풀 크기를 코어 수의 몇 배로 잡는 관행이 왜 위험한지가 이 표에 있다.
> 풀을 키우면 "더 많이 받을 수 있다"가 아니라 "더 오래 기다리게 한다"가 된다.

### 그런데 무릎은 코어 수가 아니다 — 세 번 재 보고 알았다

위 표 하나만 보고 **"무릎 = 코어 수"** 라고 적었다. 같은 질문을 워크로드와 장비를 바꿔
던져 보니 **코어 수의 1배에서 16배까지 흩어진다.**

| 워크로드 | 엔진 / 장비 | 코어 | 규모 | 무릎 | 코어 대비 |
|---|---|---|---|---|---|
| `pgbench` tpcb-like (5문장, 쓰기 위주) | PostgreSQL 16.13 | 4 | scale=10 | **4** | ×1 |
| `sysbench` `oltp_read_write` (14문장 중 10이 읽기) | MySQL 8.0.46 | 4 | 4표×10만 | **8~16** | ×2~4 |
| `pgbench` tpcb-like | PostgreSQL | 32 | scale=2000 | **128** | **×4** |
| `sysbench` `oltp_read_write` | MySQL 8.4.11 | 32 | 4표×10만 | **512** | **×16** |

마지막 줄(MySQL 32코어)은 세 번의 독립 실행이 모두 512 를 가리켰다(`1.28x/1.56x`, `1.29x/1.54x`,
`0.98x/2.03x` — 판정 기준은 `TPS× < 1.3` 이면서 `지연× > 1.5`).

**무릎을 정하는 것은 코어 수가 아니라 "한 트랜잭션이 CPU 를 붙잡는 비율"이다.**
그 비율을 바꾸는 축이 **둘** 있다.

- **문장 구성.** `tpcb-like` 는 5문장이 거의 다 쓰기라 도는 내내 CPU 를 쥔다.
  `oltp_read_write` 는 14문장 중 10이 읽기라 버퍼 풀에서 끝나고 **CPU 가 비는 순간**이
  생긴다 — 그 틈을 다른 스레드가 메우므로 무릎이 뒤로 밀린다.
- **규모.** 같은 `pgbench` 라도 데이터가 캐시를 넘으면 **I/O 를 기다리는 동안 CPU 를 놓는다.**
  위 표의 `pgbench` 32코어 줄이 그렇다 — `clients=1` 의 avg 가 4코어·`scale=10` 의
  0.75ms 에서 2.95ms 로 4배이고, 무릎은 4 에서 128 너머로 갔다.

그래서 **"쓰기 위주면 무릎이 코어 수"** 도 규칙이 못 된다. 같은 `tpcb-like` 인데
캐시에 들어가느냐 아니냐로 자리가 배수로 움직인다.

> **그래서 "커넥션 풀 = 코어 수 × N" 은 N 을 무엇으로 잡든 위험하다.** 위험한 것은
> 숫자가 아니라 **워크로드를 안 보고 정하는 것**이다. 같은 장비에서도 워크로드가 바뀌면
> 무릎이 배수로 움직인다. 재고 정해야 한다.

**그리고 짧은 스윕으로는 무릎을 못 찾는다.** 코어 32 장비에서 `…64` 까지만 훑으면 끝까지
`TPS× > 지연×` 라 무릎 근처에도 못 간다. 그런데 표는 멀쩡해 보이고 "최대 TPS 는 스레드
64" 라는 문장이 무릎처럼 읽힌다 — **측정이 아니라 스윕 길이가 만든 결론**이다.
`sysbench` 판 스크립트는 이제 스윕의 마지막 칸에서 최대가 나오면 그렇다고 말한다(§M-4/6/7 MySQL 판).

### 같은 pgbench 를 32코어에서 — 무릎이 128 너머로 갔다 (그리고 짐작이 틀렸다)

바로 위에 *"`tpcb-like` 의 CPU 점유가 높으니 코어 수 가까이 나오리라 짐작된다"* 고
적어 뒀었다. **재 보니 아니었다.** PostgreSQL, **32코어**, `scale=2000`(accounts 2억), 20초씩:

| clients | TPS | avg | p95 | p99 | max | 직전 TPS× | 직전 지연× |
|---|---|---|---|---|---|---|---|
| 1 | 338.6 | 2.95 | 3.63 | 4.94 | 19.4 | – | – |
| 2 | 521.7 | 3.83 | 4.78 | 7.44 | 25.6 | 1.54x | 1.30x |
| 4 | 979.4 | 4.07 | 5.89 | 7.63 | 14.9 | 1.88x | 1.06x |
| 8 | 1,987.6 | 4.00 | 5.74 | 7.68 | 16.8 | 2.03x | 0.98x |
| 16 | 3,929.7 | 4.01 | 5.95 | 8.37 | 19.7 | 1.98x | 1.00x |
| 32 | 7,045.6 | 4.39 | 7.14 | 9.23 | 29.6 | 1.79x | 1.09x |
| 64 | 11,120.8 | 5.37 | 9.31 | 12.81 | 31.5 | 1.58x | 1.22x |
| **128** | **14,936.3** | 7.36 | 12.30 | 15.66 | 46.7 | 1.34x | 1.37x |
| 160 | 15,605.8 | 8.40 | 13.53 | 17.92 | 54.93 | 1.04x | 1.14x |
| 184 | 16,102.0 | 9.01 | 14.50 | 18.70 | 58.28 | 1.03x | 1.07x |
| ~~256~~ | ~~12,820.4~~ | ~~12.04~~ | ~~24.18~~ | ~~33.93~~ | ~~95.9~~ | — | **무효(아래)** |

**이중배수 판정식(`TPS× < 1.3` 이면서 `지연× > 1.5`)은 여전히 못 건다** — 128→256 이
무효라 정식 배수 비교가 끊긴다. 그런데 **160·184 는 128 의 배수가 아니다.** 그 덕에
다른 잣대로 잴 수 있다 — **클라이언트 하나를 늘릴 때마다 TPS 가 얼마나 붙는가**(한계 TPS).

| 구간 | 클라이언트당 한계 TPS |
|---|---|
| 32→64 | 127.4 |
| 64→128 | 59.6 |
| **128→160** | **20.9** |
| 160→184 | 20.7 |

128 이전까지는 클라이언트를 늘릴 때마다 개당 60~250 의 TPS 가 붙었는데, **128 을 넘는
순간 20.9 로 3배 가까이 꺼지고, 160→184 에서도 20.7 로 거의 그대로 유지된다.** 이중배수
판정식이 못 잡은 걸 이 방법이 잡았다 — **무릎은 128 이다.** 4코어에서 4(×1)였던 무릎이
여기서는 128(×4)로 옮겨 갔다. 같은 벤치마크·같은 엔진인데 자리가 다르다.

> **왜 두 방법을 같이 쓰는가.** 이중배수 판정식은 "무릎을 넘었다"를 **한 줄에서** 확정하는
> 데 강하지만, 배수로 재지 않은 지점(여기서는 256 이 무효라 못 채운 자리)에는 못 미친다.
> 한계 TPS 는 배수가 아니어도 되므로 **빈 자리를 메운다.** 한쪽이 못 걸 때 다른 쪽으로
> 대는 것이지, 어느 한쪽이 항상 더 맞다는 뜻이 아니다.

> **다만 두 가지가 동시에 다르다 — 코어 수(4→32)와 규모(`scale=10`→`2000`).**
> 그래서 이 차이를 코어 수만으로 설명하면 안 된다. 오히려 규모 쪽 단서가 표에 있다:
> `clients=1` 의 avg 가 **0.75ms → 2.95ms** 로 4배다. `scale=2000` 은 accounts 2억이라
> 버퍼 풀에 안 들어가고, 트랜잭션이 **I/O 를 기다리는 동안 CPU 를 놓는다.**
> 그 틈을 다른 클라이언트가 메우므로 무릎이 뒤로 밀린다 — `oltp_read_write` 에서 읽기가
> CPU 를 놓아 주던 것과 **같은 메커니즘**이다. `S` 가 커지면 무릎도 뒤로 간다.

**⚠️ 256 은 측정이 아니다 — 워커 56개가 죽었는데 `errors=0` 으로 찍혔다.**

```
worker died: Connection is not available, request timed out after 10000ms
             (total=200, active=200, idle=0, waiting=38)     × 56줄
committed=256588, errors=0, TPS=12820.4
```

풀은 `clients+2`=258 을 요청했는데 서버 `max_connections`(200)에서 막혔고, 남은 워커 56개가
`connectionTimeout`(10초) 뒤에 죽었다. **죽은 워커는 커넥션을 못 얻어 트랜잭션을 시작도
못 했으므로 `errors` 에 안 잡힌다.** 22% 의 워커가 절반 시간 죽어 있던 실행이 깨끗한
측정처럼 나왔고, 그대로 표에 넣으면 **"256 에서 꺾였다"** 로 읽힌다 —
**풀이 막힌 것을 무릎으로 읽는 것이다.** MySQL 판에서 `max_connections`·`ulimit -n` 에
걸렸던 것과 같은 부류이고, 이번에는 그 실패가 **에러로도 안 잡혔다**는 점이 더 나쁘다.

`pgbench-lab` 을 고쳤다:

- 돌리기 전에 `max_connections` / 사용 중 수 / `superuser_reserved_connections` 를 재서
  모자라면 **멈추고** 필요한 값을 말한다. PostgreSQL 의 `max_connections` 는 **재시작이
  필요한** 설정이라 스크립트가 올려 줄 수 없다 — 올려 주는 대신 방법을 말한다(`--force=1` 로 강행 가능).
- 죽은 워커를 세고, 있으면 **`[무효] 워커 N/clients 가 도중에 죽었다 — 위 TPS 는
  clients=N 의 측정이 아니다`** 를 찍는다. 워커마다 쏟아지던 로그는 첫 줄만 남긴다.

> **더 잴 수도 있다(선택):** 무릎 위치는 나왔지만, 256 이상에서 한계 TPS 가 더 떨어지는지
> (완전히 바닥나는지) 또는 어딘가에서 다시 **꺾이는지**(§M-4 MySQL 판의 2,048 처럼)는
> 아직 모른다. 궁금하면 서버 `max_connections` 를 올리고 **재시작**해야 한다:
>
> ```sql
> ALTER SYSTEM SET max_connections = 600;   -- 현재 200
> ```
> ```bash
> sudo systemctl restart postgresql
> for c in 256 512 1024; do
>   ./gradlew :pgbench-lab:bootRun --args="run --clients=$c --seconds=20 --scale=2000"
> done
> ```
>
> (`--scale` 은 적재량이 아니라 **키 범위**다 — 적재한 scale 과 같은 값을 줘야 한다.)

## M-5 | 10장 자원 프로필 4단계 가이드라인

모든 튜닝 실습에서 지킬 순서 (책 그대로):

1. **응답시간 기여 내림차순으로**: EXPLAIN ANALYZE에서 actual time 최대 노드부터.
2. **호출 횟수 제거가 먼저**: 인덱스로 latency를 줄이기 전에, 그 접근이 애초에 필요한지
   (불필요한 조인/컬럼/반복 호출 제거 — §M-11).
3. **그다음 경합 제거**: 락(§M-4 hot-row), WAL flush(§M-6), checkpoint(§M-7).
4. **하드웨어(메모리 증설 = shared_buffers/buffer_pool 확대)는 마지막**.
   실습: 위 1~3을 안 하고 buffer만 4GB로 올렸을 때 vs 인덱스 하나 추가했을 때의 효과 비교.

## M-6 | 11장 + 12장 사례1·3 — 커밋 비용과 왕복(SQL*Net) 제거

**커밋 비용(log file sync) 측정.** 커밋마다 WAL을 디스크에 내리는 비용을 껐다 켜며 비교한다.

PostgreSQL — `synchronous_commit` 은 **재시작 없이 세션/전역 단위로 바꿀 수 있다**:

```bash
# ① 기준선 (synchronous_commit = on)
./gradlew :pgbench-lab:bootRun --args="init --scale=10"
./gradlew :pgbench-lab:bootRun --args="run --clients=8 --seconds=30 --scale=10"
```

```sql
-- ② psql -d pgbench_lab 에서 전역으로 끄기 (재시작 불필요)
ALTER SYSTEM SET synchronous_commit = off;
SELECT pg_reload_conf();
SHOW synchronous_commit;
```

```bash
# ③ 재측정 → TPS 상승폭이 곧 '커밋당 fsync 대기 시간'의 값어치다
./gradlew :pgbench-lab:bootRun --args="run --clients=8 --seconds=30 --scale=10"
```

```sql
-- ④ 원복 (반드시!)
ALTER SYSTEM RESET synchronous_commit;
SELECT pg_reload_conf();
```

> `ALTER SYSTEM` 은 **트랜잭션 블록 안에서 실행할 수 없다.** 대화형 psql 에서 한 줄씩 치면
> 문제없지만, `psql -c "ALTER SYSTEM ...; SELECT pg_reload_conf();"` 처럼 한 번에 묶으면
> `cannot run inside a transaction block` 으로 실패한다. 스크립트로 돌린다면 `-c` 를 나눠야 한다.

### 참고: 실제 측정값 (8 clients / 30초, 각 설정 2회)

| `synchronous_commit` | TPS | avg | p99 |
|---|---|---|---|
| `on` (기본) | 2,521 / 2,597 | 3.15 / 3.05 ms | 9.52 / 9.44 ms |
| `off` | **5,320 / 6,003** | 1.49 / 1.32 ms | 5.95 / 4.88 ms |

**처리량 2.2배, 지연 절반.** 이 차이가 곧 **커밋마다 WAL 을 디스크에 내리는 값**이다
(오라클의 `log file sync` 에 해당). 두 설정을 각각 2회 재서 구간이 겹치지 않는 것을 확인했다.

주의: `off` 는 성능 옵션이 아니라 **내구성 옵션**이다. 크래시 시 마지막 몇 백 ms 의
커밋된 트랜잭션이 사라질 수 있다(데이터 파일 자체는 깨지지 않는다).
"2.2배" 는 공짜가 아니라 **그 위험의 가격**이다.

MySQL — `innodb_flush_log_at_trx_commit` 도 동적으로 바꿀 수 있다:

```sql
-- docker exec -it tuninglab-mysql mysql -u root -proot sysbench_lab
SET GLOBAL innodb_flush_log_at_trx_commit = 2;   -- 1(기본) → 2
-- sysbench-lab run 재측정 후
SET GLOBAL innodb_flush_log_at_trx_commit = 1;   -- 원복
```

**내구성 트레이드오프를 반드시 함께 기록할 것.**
`synchronous_commit = off` 는 크래시 시 최근 커밋 일부가 사라질 수 있고(단, 데이터 파일은 일관),
`flush_log_at_trx_commit = 2` 는 OS 크래시 시 최대 1초 분량의 트랜잭션을 잃는다.
책 4장의 '사전 동의(Informed Consent)' — 성능 이득과 리스크를 함께 제시하라는 원칙이 여기 적용된다.

## M-7 | 7장 + 실습 — 체크포인트 압력과 미계상 시간

체크포인트는 WAL이 `max_wal_size` 를 넘으면 강제로 발생한다(requested checkpoint).
이걸 일부러 자주 터뜨려 응답시간이 어떻게 요동치는지 본다.

```sql
-- ① psql -d pgbench_lab. 재시작 없이 축소 가능
ALTER SYSTEM SET max_wal_size = '256MB';
SELECT pg_reload_conf();
SELECT checkpoints_timed, checkpoints_req FROM pg_stat_bgwriter;   -- 시작값 기록
```

```bash
# ② 부하 실행
./gradlew :pgbench-lab:bootRun --args="run --clients=16 --seconds=60 --scale=10"
./gradlew :pgbench-lab:bootRun --args="monitor"    # checkpoints_req 증가분 확인

# ③ 로그에서 체크포인트 발생 간격 확인 (log_checkpoints=on 이라 전부 남는다)
docker logs tuninglab-postgres 2>&1 | grep -i checkpoint | tail -20
```

```sql
-- ④ 원복 후 재측정하여 p99 차이를 비교
ALTER SYSTEM RESET max_wal_size;
SELECT pg_reload_conf();
```

> PostgreSQL 17 부터 체크포인트 카운터가 `pg_stat_bgwriter` 에서 **`pg_stat_checkpointer`** 로
> 옮겨졌다. 16 이하는 `pg_stat_bgwriter` 를 본다.

### 참고: 실제 측정값 (16 clients / 60초, scale=10)

| `max_wal_size` | TPS | p99 | **max** | 강제 체크포인트(req) 증가 |
|---|---|---|---|---|
| 1GB (기본) | 3,438 | 15.51 ms | **69.4 ms** | +1 |
| 256MB | 3,023 | 17.07 ms | **3,745.9 ms** | **+6** |

**여기서 봐야 할 것은 TPS 도 p99 도 아니다.** TPS 는 12% 줄었을 뿐이고 p99 는 10% 밖에
안 움직였다. 그런데 **max 가 69ms 에서 3.7초로 54배** 뛰었다.

이것이 Millsap 이 말한 **"미계상 시간(unaccounted-for time)"** 의 실물이다 —
평균도 p99 도 멀쩡한데 어떤 트랜잭션 하나가 3.7초를 멈춰 서 있었다.
쿼리 실행계획 어디에도 그 3.7초는 나타나지 않는다. 체크포인터가 더티 버퍼를 쏟아내는 동안
그 트랜잭션이 I/O 뒤에 줄을 섰을 뿐이다.

**교훈**: 사용자 민원은 평균이 아니라 max 에서 나온다. p99 만 보는 대시보드는
이런 스톨을 통째로 놓친다. `max_wal_size` 를 줄이는 것은 디스크를 아끼는 대신
**응답시간의 꼬리를 사는 것**이며, 그 가격이 이 표다.

관찰 포인트: `checkpoints_req` 가 `checkpoints_timed` 보다 많아지면 WAL 용량이 부족하다는 신호다.
평균 TPS보다 **p99가 먼저 무너지는 것**에 주목한다 — 체크포인트 중에만 느려지기 때문이다.

책 7장의 "비실행 시간(Ready-to-run 큐 대기)"은 clients 를 코어 수의 4배 이상으로 올렸을 때
p99가 실제 작업량으로 설명되지 않게 커지는 현상으로 체험한다.

## M-4/6/7 을 MySQL/InnoDB 로 — 같은 세 질문, 다른 엔진

```bash
./scripts/sysbench/m4-m7-mysql.sh          # 전부 (약 8분)
ONLY=1 ./scripts/sysbench/m4-m7-mysql.sh   # 무릎 sweep 만
```

sysbench 가 없으면 `apt-get install -y sysbench`, 데이터가 없으면 스크립트가 만든다.

> **절대 TPS 를 나란히 놓으면 안 된다.** sysbench 의 `oltp_read_write` 는 한 트랜잭션이
> 14문장(읽기 10 + 쓰기 4)이고 pgbench 의 tpcb-like 는 5문장이다. 비교할 수 있는 것은
> 무릎의 **위치**와 손잡이의 **배수**다 — 그리고 §M-6 에서 그 배수마저 워크로드가 정한다는 게 나온다.

**① 무릎은 두 엔진 모두 코어 수(4)에 있었다. 다른 것은 증상이다**

| 스레드 | TPS | avg | p99 | max | 직전 TPS× | 직전 지연× |
|---|---|---|---|---|---|---|
| 1 | 237.9 | 4.20 | 5.88 | 10.7 | – | – |
| 2 | 488.0 | 4.09 | 6.21 | 11.8 | **2.05x** | 0.97x |
| **4** | 776.0 | 5.15 | 9.06 | 26.5 | **1.59x** | 1.26x |
| 8 | 942.7 | 8.47 | 15.55 | 25.4 | 1.21x | **1.64x** |
| 16 | 1071.8 | 14.90 | 31.37 | 43.6 | 1.14x | 1.76x |
| 32 | 1134.4 | 28.10 | 65.65 | 86.0 | 1.06x | 1.89x |
| 64 | 1082.2 | 58.70 | 127.81 | 218.8 | 0.95x | 2.09x |

오른쪽 두 열이 무릎을 가리킨다. **4→8 에서 처음으로 `TPS× < 지연×` 가 된다** — 그 뒤로는 더 넣은
동시성이 처리량이 아니라 대기열 길이로만 간다. pgbench 에서도 무릎은 4였다(코어 수).

**증상은 다르다.** pgbench 에서는 4→8 에서 **TPS 가 실제로 줄었는데**(4,642 → 4,367), 여기서는
안 줄고 32까지 완만히 오르다 **포화**한다. `oltp_read_write` 는 14문장 중 10이 읽기라 버퍼 풀에서
끝나고, 그 사이 CPU 가 비는 순간을 추가 스레드가 메우기 때문이다.

→ **무릎은 코어 수가 아니라 "한 트랜잭션이 CPU 를 붙잡는 비율"이 정한다.** 이 워크로드에서는
그 비율이 낮아 우연히 같은 자리에 왔다. 그리고 **TPS 만 보면 무릎을 못 찾는다** — 포화 구간에서
TPS 는 계속 최고치이기 때문이다. "커넥션 풀 = 코어 수 × N" 같은 고정 규칙이 위험한 이유다.

> **⚠️ 코어가 많으면 위 목록(…64)으로는 무릎에 닿지 못한다 — 그리고 `THREADS=` 는 한동안
> 조용히 무시됐다.** 2026-09-23, CPU 32개 장비(MySQL 8.4.11)에서
> `THREADS="1 2 4 8 16 32 64 128 256"` 를 주고 돌렸는데 표는 64 에서 끝났다. 루프에
> `for th in 1 2 4 8 16 32 64` 가 **박혀** 있었기 때문이다. 무시됐다는 사실이 출력 어디에도
> 없어서, **잘린 스윕이 정상 결과처럼 보였다.**
>
> | 스레드 | TPS | avg | 직전 TPS× | 직전 지연× |
> |---|---|---|---|---|
> | 16 | 607.4 | 26.31 | 2.03x | 0.99x |
> | 32 | 938.9 | 34.01 | 1.55x | 1.29x |
> | 64 | **1566.6** | 40.75 | 1.67x | 1.20x |
>
> 끝까지 `TPS× > 지연×` 다 — **무릎 근처에도 못 갔다.** 그런데도 스크립트는
> `"최대 TPS 는 스레드 64 에서 나왔다"` 만 찍었다. 그 문장을 무릎으로 읽으면
> **측정이 아니라 스윕 길이를 결론으로 삼는 것**이 된다.
>
> 고친 것 셋: (1) `THREADS` 를 실제로 읽고 **쓰는 목록을 헤더에 찍는다**,
> (2) 무릎을 `TPS× < 1.3 이면서 지연× > 1.5` 인 첫 줄로 **판정해서 말한다**,
> (3) **스윕의 마지막 칸에서 최대가 나오면** "무릎에 닿지 못했다"고 말하고 다음 목록을 제안한다.
> 덤으로 스윕 앞에 버리는 워밍업을 한 번 넣었다 — 첫 칸이 차가우면 두 번째 줄의 배수가
> 터무니없이 커진다(실측 `SECS=5`: 1스레드 18.77 tps·max 2,007ms → 2스레드 **12.15x**).
> 워밍업 뒤 같은 조건에서 1스레드는 251.8 tps·max 10.9ms 였다.

> **⚠️ 그리고 256 스레드부터는 붙지도 못한다 — `max_connections` 기본값이 151 이다.**
> 고친 목록으로 다시 돌렸더니 128 까지 재고 256·512 는 `?` 가 찍혔다. sysbench 는 스레드마다
> 연결을 하나 열기 때문에 `FATAL: error 1040: Too many connections` 로 죽는다.
> **그런데 더 나쁜 것은 그 빈 칸을 스크립트가 읽었다는 점이다** — 빈 값이 0 으로 읽혀
> `"처리량이 128 이후 줄긴 했지만…"` 이라는 판정이 나왔다. **재지 못한 것을 재서 줄었다고
> 말한 것이다.** 이 랩에서 반복된 그 부류의 가장 노골적인 형태다.
>
> 고친 것: (1) 스윕 **전에** `max_connections` 를 재서 부족하면 이 실행 동안만 올리고
> 끝나면 되돌린다(내구성 설정과 같은 방식), (2) 권한이 없어 못 올리면 **잴 수 없는 칸을
> 목록에서 빼고** 그 사실과 필요한 값을 말한다, (3) 그래도 실패한 칸은 `측정실패` 로 찍고
> **계산에서 제외**한 뒤 `⚠️ 재지 못한 칸이 있다` + 사유(`error 1040: Too many connections`)를
> 먼저 말한다, (4) 실패 때문에 스윕이 끊긴 경우에는 "더 늘려서 다시 재라"가 아니라
> **"먼저 그 사유를 고쳐라"** 라고 말한다.
>
> 부수적으로 두 가지가 더 나왔다. 사유 문자열이 `$(run1 ...)` 서브셸 안에서 변수에 담겨
> 호출한 쪽에는 **빈 채로 도착했다**(파일로 바꿨다 — 이 랩에 이미 적혀 있던 함정이다).
> 그리고 다음 목록 제안이 실패한 칸을 그대로 끌고 가 `THREADS="1 2 4 256 8 16 32"` 처럼
> 순서가 뒤엉킨 채 나왔다 — **성공한 칸의 최댓값에서** 이어 붙이도록 고쳤다.
>
> **그리고 벽이 하나 더 있었다 — `max_prepared_stmt_count`(기본 16,382).** 연결 수를 넘긴
> 뒤 CPU 32 장비에서 다시 돌렸더니 256 까지는 재고(3,657 tps) **512 만
> `FATAL: mysql_stmt_prepare() failed`** 로 죽었다. sysbench 는 스레드마다 준비문을
> 여러 개 잡는다 — 이 환경에서 `Prepared_stmt_count` 를 실측하니 32스레드에 1,184개,
> **스레드당 37개**였고 `9×tables+1`(tables=4)과 정확히 맞았다.
> 256×37 = 9,472 는 들어가고 **512×37 = 18,944 는 안 들어간다.** 경계가 그것이다.
>
> 스크립트는 이 값을 **추정하지 않는다** — 버리는 워밍업을 돌리는 동안
> `Prepared_stmt_count` 를 샘플링해서 스레드당 개수를 **재고**, 모자라면 이 실행 동안만
> 올렸다가 되돌린다(`max_connections` 와 같은 방식). 표본이 스레드가 다 붙기 전에
> 찍힐 수 있으므로 `9×tables+1` 을 바닥으로 쓴다 — **적게 잡으면 적게 올려서 또 죽는다.**
>
> CPU 4개 이 환경에서 `THREADS="1 2 4 8 16 32 64 128 256 512"` 전 구간이 돌아간다:
> 무릎 16, 최대 TPS 는 32, 512 에서 `0.88x / 2.17x`(avg 557ms · max 1,786ms).
> 끝나고 `max_connections` 151 / `max_prepared_stmt_count` 16,382 로 돌아와 있었다.
>
> **⚠️ 세 번째 벽은 서버가 아니라 클라이언트에 있었다 — `ulimit -n`.**
> 두 상한을 넘긴 뒤 CPU 32 장비에서 1024 를 넣었더니 512 까지 재고(4,588 tps) 1024 만
> `FATAL: error 2004: Can't create TCP/IP socket (24)` 로 죽었다. **24 는 EMFILE
> (Too many open files)** — sysbench 프로세스가 소켓을 더 못 연 것이다. 리눅스 기본
> soft 한도가 1024 라 정확히 거기서 걸린다. `SET GLOBAL` 로는 못 고친다.
> bash 는 soft 를 hard 까지 올릴 수 있으므로 스크립트가 자기 프로세스에서 올린다.
> hard 가 모자라면 `ulimit -n` / `limits.conf` 를 안내하고 잴 수 없는 칸을 뺀다.
>
> **이 벽은 개발 컨테이너에서 안 보였다** — 거기는 soft 가 20,000 이라 1024 스레드가
> 그냥 돌아갔다. **내 환경이 더 관대해서 못 잡은 결함이다.** 앞의 두 벽은 재현이 됐는데
> 이것만 안 됐고, 그래서 "여기서 1024 까지 통과했다"는 확인이 **통과의 근거가 못 됐다.**
>
> **세 벽 다 "튜닝 실습이 기본값에 막힌" 사례다.** 그리고 셋 다 증상이 같았다 —
> 표에 빈 칸이 하나 생기고, 나머지는 멀쩡해 보인다.

**무릎을 잡았다 — CPU 32 에서는 512 다 (코어 수의 16배)**

`THREADS="1 2 4 8 16 32 64 128 256 512 1024 2048"`, 실패한 칸 없음:

| 스레드 | TPS | avg | p99 | max | 직전 TPS× | 직전 지연× |
|---|---|---|---|---|---|---|
| 64 | 2,025.6 | 31.51 | 55.82 | 95.5 | 2.04x | 0.98x |
| 128 | 3,384.0 | 37.72 | 97.55 | 190.6 | 1.67x | 1.20x |
| 256 | **4,959.5** | 51.31 | 121.08 | 275.0 | 1.47x | 1.36x |
| **512** | 4,850.2 | 103.98 | 272.27 | 516.7 | **0.98x** | **2.03x** |
| 1024 | 4,370.1 | 228.89 | 816.63 | 2,005.7 | 0.90x | 2.20x |
| 2048 | 2,431.8 | 788.04 | 3,267.19 | 6,726.1 | 0.56x | 3.44x |

512 에서 처음으로 `TPS× < 1.3` 이면서 `지연× > 1.5` 가 되고, **그 뒤 세 칸이 단조로
악화한다.** 세 번의 실행이 모두 512 를 가리켰다(`1.28x/1.56x`, `1.29x/1.54x`, `0.98x/2.03x`).
4 코어 장비에서 무릎이 4~16 이었던 것과 나란히 놓으면, 무릎이 코어 수에 비례해 움직이되
**코어 수 자체가 아니라는** 이 절의 주장이 두 장비에서 같은 방향으로 나온다.

> **⚠️ 그리고 여기서 여섯 번째 해설문이 깨졌다 — "TPS 는 꺾이는 대신 포화한다".**
> 위 표는 **4,959 → 2,431 로 절반이 됐다(-51%).** 포화가 아니라 꺾인 것이다.
> 짧은 스윕(…64)에서는 이 문장이 늘 맞았다 — **포화처럼 보이는 구간이 먼저 오기
> 때문**이다. `oltp_read_write` 는 14문장 중 10이 읽기라 버퍼 풀에서 끝나고, 그 사이
> CPU 가 비는 순간을 추가 스레드가 메운다. **그 여유가 다 차야 비로소 꺾인다.**
>
> 예전 문장은 "안 꺾인다"를 **이 워크로드의 성질**로 설명했는데, 실제로는
> **스윕 길이의 문제**였다. 지금은 최대와 마지막을 견줘 꺾였는지 재서 말하고,
> 안 꺾인 실행에서는 "스윕이 짧아서 안 꺾인 것일 수도 있다"는 단서를 단다.
>
> **이 절 하나에서 박아 둔 해설문이 여섯 번 깨졌다.** 그리고 여섯 번 다
> 같은 모양이다 — **짧은 스윕·작은 장비에서 맞았던 문장이 조건이 바뀌자 표와
> 어긋났고, 표 바로 밑에 붙어 있어서 표에서 나온 말처럼 읽혔다.**

> **⚠️ 벽은 결국 다섯이었고, 뒤로 갈수록 성격이 달라졌다.**
>
> | | 벽 | 기본값 | 증상 | 스크립트가 하는 일 |
> |---|---|---|---|---|
> | 1 | `THREADS` 가 루프에 박혀 있음 | – | 목록이 조용히 무시됨 | 읽고, **쓰는 목록을 헤더에 찍는다** |
> | 2 | `max_connections` | 151 | `error 1040` | 재서 올리고 되돌린다 |
> | 3 | `max_prepared_stmt_count` | 16,382 | `mysql_stmt_prepare() failed` | 스레드당 개수를 **재서** 올린다 |
> | 4 | `ulimit -n` (클라이언트) | soft 1024 | `error 2004 (24)` / **`Cannot find benchmark`** | soft 를 hard 까지 올린다 |
> | 5 | 워커 초기화 30초 | 코드 고정 | `failed to initialize within 30 seconds` | **못 올린다** — `TABLES` 를 줄이라고 말한다 |
>
> 4번은 메시지가 **거짓말을 한다.** 워커마다 lua 를 다시 여는데 그 `open` 이 EMFILE 로
> 실패하면 "파일이 없다"고 말한다 — 파일은 멀쩡하다. 실측(1024스레드): `ulimit -n`
> 1088·1400 에서 나오고 2304 에서 사라진다. 그래서 파일이 실제로 있으면 사유를
> **"파일 서술자 고갈(EMFILE)이다"** 로 바꿔 찍는다.
>
> 5번만 **성격이 다르다.** `sysbench --help` 에 timeout 류 옵션이 하나도 없고 30 이
> 코드에 박혀 있어 올릴 수가 없다. 그리고 **부하에 좌우돼서 재현이 안 된다** — 4코어
> 컨테이너에서 1024·2048 이 어떤 때는 죽고 어떤 때는 통과했다. 인식기는 가짜 sysbench
> 스텁으로 확인했지만, **조건 자체의 발생은 앞의 넷처럼 값을 맞춰 부를 수 없었다.**
> 1~4 와 5 는 근거의 강도가 다르다.
>
> 여유값도 두 번 틀렸다. 서술자를 `스레드+64` 로 잡았는데 워커가 소켓 말고 lua 도 열어서
> **`스레드×2+256`** 이 필요했고, 연결을 `스레드+20` 으로 잡았는데 앞 칸의 연결이 다 닫히기
> 전에 다음 칸이 시작돼 1024 칸에서 `Max_used_connections` 가 **1,201**(상한 1,200)까지 갔다.
> **`스레드+25%+50`** 으로 바꿨다.



**② 커밋 비용 — MySQL 은 커밋마다 두 군데에 fsync 한다**

PostgreSQL 의 `synchronous_commit` 은 WAL 하나를 내리느냐지만, MySQL 은 **redo 와 binlog** 둘이다.

| redo fsync | binlog fsync | TPS | 배수 |
|---|---|---|---|
| 켬 (`=1`) | 켬 (`=1`) | 928.0 | 1.00x |
| 켬 (`=1`) | 끔 (`=0`) | 980.1 | 1.06x |
| 끔 (`=2`) | 켬 (`=1`) | 947.2 | 1.02x |
| 끔 (`=2`) | 끔 (`=0`) | 1037.1 | **1.12x** |

둘 다 꺼도 1.12배다. PostgreSQL 은 2.2배였다. **왜 작은가 — 가설을 둘 세우고 둘 다 쟀다.**

| 워크로드 | 스레드 | 둘 다 켬 | 둘 다 끔 | 배수 |
|---|---|---|---|---|
| 읽기+쓰기 (`oltp_read_write`) | 8 | 884.2 | 1044.4 | 1.18x |
| 쓰기만 (`oltp_write_only`) | 8 | 1643.9 | 3021.4 | **1.84x** |
| 쓰기만 | **1** | 606.2 | 1097.2 | **1.81x** |

- **(가) 그룹 커밋 가설 — 기각.** 8스레드라 fsync 가 여러 트랜잭션에 나눠 물린 것이라면,
  혼자 도는 1스레드에서 배수가 훨씬 커야 한다. 1.84 vs 1.81 로 **같다.**
- **(나) 커밋 비중 가설 — 채택.** 같은 손잡이가 읽기 섞인 트랜잭션에서 1.18배, 쓰기만 하면
  1.84배다. PostgreSQL 의 2.2배(tpcb 5문장)와 같은 동네로 온다.

→ **커밋 내구성의 "값"은 엔진이 아니라 트랜잭션에서 커밋이 차지하는 비율이 정한다.**
두 벤치마크의 배수를 나란히 놓고 "엔진이 다르다"고 읽으면 틀린다 — 손잡이의 효과를 비교하려면
**트랜잭션 구성부터 맞춰야 한다**(§T-0).

> **⚠️ ①을 고친 뒤 ②③도 같은 식으로 훑었더니 다섯이 더 나왔다.** 그중 하나는
> **출력을 아무리 들여다봐도 안 보이는 종류**다.
>
> 1. **`b+0*1.3`** — 위 (가) 판정에 30% 여유를 두려던 식인데, awk 는 `*` 가 `+` 보다
>    먼저라 **`b+0`, 즉 그냥 `b`** 다. 여유가 **한 번도 적용된 적이 없고**, `W1` 이 `W8`
>    보다 조금이라도 크면 "지지된다"가 찍혔다. 표와 대조해도 안 보인다 — 출력이 늘
>    그럴듯하기 때문이다. 앞의 여섯과 성격이 다른 첫 결함이다.
> 2. **"(나)가 맞다" 가 조건 없이** 찍혔다. (가)는 재서 갈랐는데 (나)만 무조건이었다.
>    지금은 지지 / 방향만 맞음 / 미지지 셋으로 가른다.
> 3. **빈 칸을 0 으로 읽는 구멍이 ②③에 그대로 남아 있었다** — ①에서만 고쳤었다.
>    `run1` 이 실패하면 *"redo 만 꺼서 **배**, binlog 만 꺼서 **배**"* 처럼 숫자 없는
>    판정문이 남는다.
> 4. **③이 redo 용량을 `SET GLOBAL` 로 걸고 되읽지 않은 채** 표 왼쪽 열에 찍고 있었다.
>    *"8MB 에서 이렇게 나빠졌다"* 의 8MB 가 사실이 아닐 수 있다. 실측: `1MB` 를 넣으면
>    서버가 최소값 `8MB` 로 올려 받는다 → 이제 **실제 값으로 찍고 경고한다.**
> 5. **데이터가 하나도 없는데 결론 문단이 찍혔다.** 가짜 sysbench 로 전 칸을 실패시키니
>    표가 전부 `?` 인데 *"그래서 이 절의 결론은 … 커밋이 차지하는 비율이 정한다"* 가
>    그대로 나왔다. 잰 게 있을 때만 찍는다(안전 경고문은 항상 찍는다).
>
> 그리고 ②의 *"PostgreSQL 의 … 2.2배였다"* 에 **이번 실행에서 잰 값이 아니라는 단서**를
> 달았다 — 같은 문단에서 잰 값과 안 잰 값이 나란히 있으면 둘 다 이번 측정처럼 읽힌다.

**③ redo 압력 — 방향이 같다. 평균은 조금, 최악은 자릿수로**

InnoDB 의 대응 손잡이는 `innodb_redo_log_capacity` 이고, **8.0.30 부터 동적이라 재기동이 필요 없다.**

| redo 용량 | TPS | p99 | max | redo 기록량(8초) |
|---|---|---|---|---|
| 1024 MB | 1,749.2 | 9.56 | **25.4 ms** | 91 MB |
| 8 MB | 1,361.1 | 12.98 | **367.1 ms** | 60 MB |

TPS −22%, p99 +36%, **max 14.5배.** PostgreSQL 은 TPS −12%, p99 +10%, max 54배였다.
배수 크기는 다르지만 **모양이 같다 — 평균은 조금 나빠지고 최악은 자릿수로 나빠진다.**
이건 엔진 문제가 아니라 "로그 공간을 좁히면 스톨이 생긴다"는 구조 문제다.

> **압력을 안 만들고 결론을 쓸 뻔했다.** 처음엔 기본 워크로드로 1GB vs 64MB 를 쟀는데
> 차이가 없었다(TPS 932 vs 922, max 33 vs 26). `Innodb_os_log_written` 이 양쪽 다 같았다 —
> **64MB 조차 남아돌아서 로그를 한 번도 안 감은 것이다.** 쓰기 전용 워크로드와 8MB 로 바꾸니
> 그제야 드러났다. 그래서 표에 **redo 기록량 열을 같이 둔다** — 그 값이 용량을 여러 번 감을
> 만큼 나와야 "압력을 걸었다"고 말할 수 있다. 없는 압력에서 "영향 없음"은 결과가 아니다.

## M-8 | 12장 사례2 — LIO 7,000 → 7 재현

책의 사례(0건을 반환하는 UPDATE가 실행당 7,000 LIO를 쓰다가, 결합 인덱스 추가 후 7로 줄고
전체 시간이 42분 → 수 초가 된 사례)를 랩에서 그대로 재현한다.

`docker exec -it tuninglab-postgres psql -U tuner -d pgbench_lab` 접속 후:

```sql
-- 인덱스 없는 100만 행 테이블 준비
DROP TABLE IF EXISTS demo_accounts;
CREATE TABLE demo_accounts AS
  SELECT g AS aid, 0 AS abalance, repeat('x', 80) AS filler
  FROM generate_series(1, 1000000) g;

-- ① 인덱스 없음 → Seq Scan
--    EXPLAIN ANALYZE 는 UPDATE 를 실제로 수행하므로 반드시 트랜잭션으로 감싸 되돌린다
BEGIN;
EXPLAIN (ANALYZE, BUFFERS) UPDATE demo_accounts SET abalance = abalance + 1 WHERE aid = 500000;
ROLLBACK;

-- ② 인덱스 추가 후
CREATE INDEX ON demo_accounts (aid);
BEGIN;
EXPLAIN (ANALYZE, BUFFERS) UPDATE demo_accounts SET abalance = abalance + 1 WHERE aid = 500000;
ROLLBACK;

DROP TABLE demo_accounts;   -- 정리
```

실측 결과(SF 무관, 100만 행 기준):

| | 스캔 | buffers (LIO) |
|---|---|---|
| 인덱스 없음 | Seq Scan | hit=2,051 read=13,376 → **15,427** |
| 인덱스 있음 | Index Scan | hit=7 read=3 → **10** |

**15,427 → 10.** 책의 "7,000 → 7"이 1,500배 감소였는데 여기서는 1,540배다.
20년이 지나도 같은 크기의 문제가 같은 방법으로 해결된다는 점이 이 실습의 요점이다.

`BEGIN`/`ROLLBACK` 을 빼먹으면 EXPLAIN ANALYZE 가 실제로 행을 갱신해 버려
두 번째 실행부터 결과가 달라진다 — §T-0 ①의 "한 번에 한 변수" 원칙이 여기서도 적용된다.

## M-9 | 12장 사례3 + 11장 황금률 — 1행씩 vs Array Processing

"1행 단위 DML 금지"를 로더로 정량 재현한다:

```bash
# 배치 크기를 바꿔가며 같은 데이터 로드 시간 비교 (tpch supplier 등 작은 테이블 추천)
./gradlew :tpch:bootRun --args="load --db=postgres --batch=1"      # row-by-row (사례3의 안티패턴)
./gradlew :tpch:bootRun --args="load --db=postgres --batch=5000"   # array processing
```

추가 비교: JDBC URL에서 `reWriteBatchedInserts=true`(PG) / `rewriteBatchedStatements=true`(MySQL)를
제거하고 다시 측정 → 드라이버 수준 배치 재작성이 왕복 횟수를 줄이는 효과를 분리 측정할 수 있다.
이것이 책 8장의 "SQL*Net message from client는 아이들 이벤트가 아니다"의 실체다.

## M-10 | 11장 — LIO 상위 커서 찾기 (V$SQL 대응)

```sql
-- pgbench_lab DB에서 부하 실행 후
SELECT calls, rows, shared_blks_hit + shared_blks_read AS lio,
       round((shared_blks_hit + shared_blks_read)::numeric / nullif(calls,0), 1) AS lio_per_call,
       left(query, 70) AS query
FROM pg_stat_statements
ORDER BY lio DESC LIMIT 10;
```

`lio_per_call`이 비정상적으로 큰 문장이 책 11장의 "LIO 높은 커서" — §M-8 방식으로 인덱스를 검토한다.

## M-11 | 황금률 종합 — "필요 없는 일은 하지 않는다"

| 책의 금지 항목 | 랩에서의 확인 방법 |
|---|---|
| 읽지 않는 데이터 조회 | `SELECT *` vs 필요한 컬럼만 — ClickHouse에서 극대화(컬럼 저장이라 차이가 수십 배) |
| 1행 단위 DML | §M-9 배치 실습 |
| 루프 내 반복 파싱 | PreparedStatement 재사용(랩 워커 코드가 재사용 구조) vs 매번 새 Statement |
| 동일 값 UPDATE | `UPDATE ... SET x = x` 도 WAL/redo를 쓴다 — pg_stat_statements로 확인 |
| 불필요한 정렬 | §T-7의 UNION vs UNION ALL |

---

# 종합 실습 코스 (권장 순서)

| 주차 | 실습 | 책 근거 |
|---|---|---|
| 1 | T-0, T-1, T-2: 측정 위생, 실행계획 읽기, 풀스캔↔인덱스 전환점 | Tow 1~3장 |
| 2 | T-3, T-4: 조인 방식, 인덱스 무력화, 통계 | Tow 2·4장 |
| 3 | T-5, T-6: 필터 비율 계산, 조인 순서, star join 다이어그램 | Tow 5·6장 |
| 4 | T-7, T-8: 아우터 조인/서브쿼리/UNION, 결합 인덱스 | Tow 7·9장, Millsap 사례4 |
| 5 | M-1~M-3: Method R, 트레이스 대응, 전역 지표의 함정 | Millsap 1~8장 |
| 6 | M-4, M-7: 동시성 sweep으로 무릎 찾기, checkpoint 압력 | Millsap 7·9장 |
| 7 | M-6, M-8, M-9: 커밋 비용, LIO 재현, Array Processing | Millsap 11·12장 |
| 8 | T-9 + ClickHouse 실험 3종: 사전 집계, 압축, 정렬 키 | Tow 10장 |

# PART 3. 책 밖의 주제

두 책이 나온 2003년에는 없던 질문이지만, 두 책의 도구(계획 읽기·측정 위생·LIO)로 답할 수 있는 주제다.

## X-1 | 멀티테넌시 분리 — 세 가지 격리 전략은 어디서 갈리는가

한 DB 에 여러 고객(테넌트)을 담는 방법은 셋이다. 어느 것이 옳은지는 책에 없고, 흔한 조언은
"풀 모델이면 `tenant_id` 선두 복합 인덱스가 사실상 필수" 정도다. 그 조언이 맞는 곳과 틀리는 곳을
같은 데이터로 잰다. **테넌트 = 매장(`ss_store_sk`)**, store_sales 200만 행이 12개 테넌트로 나뉜다.

| | 전략 | 격리 수단 | 이 실습에서의 형태 |
|---|---|---|---|
| A | 공유 테이블 + `tenant_id` 컬럼 (풀 모델) | `WHERE` 절, 선택적으로 RLS | `mt_shared` + `(tenant_id, 날짜)` 복합 인덱스 |
| B | 공유 테이블 + LIST 파티션 | **없음** — 파티션은 성능 장치다 | `mt_part`, 테넌트당 파티션 1개, 로컬 날짜 인덱스 |
| C | 테넌트별 스키마 (브리지 모델) | `search_path` | `mt_t1..mt_t12.store_sales`, 각각 날짜 인덱스 |
| D | 테넌트별 DB/인스턴스 | 프로세스·자원 | 범위 밖 — ⑥이 D 가 필요한 이유를 보여준다 |

verify-lab 의 DB-13 은 4행짜리 표로 RLS 의 **정확성**을 검증한다. 여기서는 200만 행에서
**성능과 운영 비용**을 잰다 — 같은 주제의 다른 질문이다.

```bash
./scripts/tpcds/mt-tenant-isolation.sh          # 전부 (약 2분), 각 측정 4회 최소값
ONLY=36 ./scripts/tpcds/mt-tenant-isolation.sh  # ③⑥만
KEEP=1  ./scripts/tpcds/mt-tenant-isolation.sh  # 객체를 남겨 psql 로 직접 본다
```

스크립트가 세 전략의 사본을 만들고(각 3초, 160MB), RLS 용 일반 롤 `mt_app` 을 만들어 여섯 가지를
잰 뒤 전부 지운다. 질문은 하나로 고정한다 — **"테넌트 3 의 1999년 6월 매출"**.

### 참고: 실측 결과 (store_sales 200만, 12 테넌트, PostgreSQL 16, 4 CPU, 4회 최소값)

**① 테넌트 범위 조회 — 여기서는 갈리지 않는다**

| 전략 | 스캔 | buffers | min |
|---|---|---|---|
| A 공유 + 복합 인덱스 | Bitmap Heap Scan on mt_shared | 643 | 2.60 ms |
| A + RLS (`mt_app`) | 〃 | 643 | 2.83 ms |
| B 파티션 (프루닝) | Bitmap Heap Scan on **mt_part_3** | 542 | 2.75 ms |
| C 스키마 (`search_path`) | Bitmap Heap Scan on store_sales | 542 | 1.82 ms |

세 전략 모두 결국 "날짜 인덱스로 이 테넌트의 6월"을 읽는다. A 는 복합 인덱스의 선두 컬럼이,
B 는 프루닝이, C 는 스키마가 테넌트를 골라낸다. B·C 의 buffers 가 조금 적은 것은 인덱스가
테넌트 몫만 담아 작기 때문이다. **격리 전략은 단일 테넌트 조회 성능으로 고르는 게 아니다** —
아래가 갈리는 곳이다.

**② RLS 오버헤드 — 1.00x, 그리고 정책은 조건을 빼먹은 쿼리에도 붙는다**

```
One-Time Filter: ((current_setting('app.tenant', true))::integer = 3)
Index Cond: ((tenant_id = 3) AND (ss_sold_date_sk >= 2451331) AND (ss_sold_date_sk <= 2451360))
```

정책 조건 `tenant_id = current_setting(...)::int` 는 실행 시 평가되지만 등호라 `Index Cond` 로
들어간다 — 복합 인덱스를 그대로 탄다. 2.80 → 2.81 ms. 더 중요한 것은 `tenant_id` 를 **안 쓴**
쿼리에도 정책이 `tenant_id` 조건을 넣어 같은 인덱스를 태운다는 점이다. 그것이 RLS 의 존재 이유다.

**③ WHERE 누락 유출 — 파티션은 격리가 아니다**

| 전략 | 조건 없는 `count(*)` | 판정 |
|---|---|---|
| A 공유 테이블 | 2,000,000 | **유출** |
| A + RLS | 166,658 | 격리됨 |
| B 파티션 | 2,000,000 | **유출** |
| C 스키마 | 166,658 | 격리됨 |

프루닝은 조건이 있을 때만 일어난다. 조건이 없으면 전 파티션을 훑는다 — 성능 장치이지 보안 장치가
아니다. 격리를 주는 것은 RLS(정책이 강제로 붙는다)와 스키마(남의 테이블이 이름에 없다)뿐이고,
C 도 `mt_t7.store_sales` 처럼 스키마를 명시하면 뚫리므로 권한(GRANT)까지 나눠야 완성된다.

**④ 교차 테넌트 집계 — "테넌트 선두 복합 인덱스"는 가로지르는 질문엔 없는 것과 같다**

"전 매장 6월 매출 상위":

| 전략 | min | buffers | 스캔 | 쿼리 |
|---|---|---|---|---|
| A 공유 테이블 | 40.7 ms | 18,776 | **Parallel Seq Scan** | 133자 |
| B 파티션 | 24.5 ms | 6,299 | Bitmap Heap Scan ×12 | 133자 |
| C 스키마 | 13.1 ms | 6,331 | Bitmap Heap Scan ×12 | **1,601자** (`UNION ALL` ×12) |
| A + 날짜 인덱스 하나 더 | 22.5 ms | 6,305 | Bitmap Heap Scan | 133자 |

`(tenant_id, 날짜)` 복합 인덱스는 날짜만 있는 조건을 못 탄다 — 선두 컬럼이 빠지면 PostgreSQL 16 은
인덱스를 건너뛰며 못 읽는다. 그래서 A 는 풀스캔이다. 날짜 인덱스를 **하나 더** 주면 B·C 수준이
되는데, 그 대가가 인덱스 총량이다: A 27 MB vs B·C 14 MB. **B·C 는 인덱스 하나로 두 질문을 다
받는다** — 테넌트 축을 물리 배치가 대신하기 때문이다. 대신 C 는 테넌트가 늘 때마다 쿼리가
길어지고 새 테넌트를 빠뜨리면 조용히 틀린 답이 나온다.

**⑤ DDL 팬아웃 — 인덱스 하나 추가**

| 전략 | DDL 횟수 | 시간 |
|---|---|---|
| A 공유 테이블 | 1 | 1,031 ms |
| B 파티션 | 1 (12 파티션 자동 전파) | 635 ms |
| C 스키마 | **12** | 1,219 ms |

시간보다 횟수다. C 는 하나라도 빠지면 그 테넌트만 느린 채 남아 "간헐적" 성능 문제가 된다.
B 는 부모에 한 번 만들면 전파된다 — C 의 운영 부담 없이 C 의 물리 분리를 얻는다.

**⑥ 시끄러운 이웃 — 물리 배치와 CPU 를 분리해서 잰다**

⑥-1 이웃(테넌트 7) 2세션이 **자기 테넌트 전체를 집계**하는 동안, 피해자(테넌트 3) 1세션의 처리량:

| 전략 | 이웃 조회의 페이지 / 워커 | 혼자 | 이웃 동시 | 감소 |
|---|---|---|---|---|
| A 공유 | **16,550** / 3 (Parallel Bitmap) | 1,013 tps | 749 tps | **1.35x** |
| B 파티션 | 1,558 / 1 (Parallel Seq) | 1,006 tps | 842 tps | 1.20x |
| C 스키마 | 1,600 / 0 (Seq) | 1,027 tps | 1,129 tps | 0.91x |

⑥-2 이웃이 **순수 CPU 부하**(`generate_series` 합, 테넌트 데이터 무관)를 4세션(=CPU 수)으로 돌릴 때:

| 전략 | 혼자 | 이웃 동시 | 감소 |
|---|---|---|---|
| A 공유 | 1,045 tps | 750 tps | 1.39x |
| C 스키마 | 963 tps | 843 tps | 1.14x |

두 표를 같이 읽어야 한다. ⑥-2 에서는 A 도 C 도 느려진다(둘의 차이는 실행 간 편차 안이다 —
두 번 재서 한 번은 A 가, 한 번은 C 가 더 컸다). **같은 인스턴스 안에서는 어떤 전략도 CPU 를
나눠 쓰는 것을 막지 못한다.** 격리는 이름공간의 격리이지 자원의 격리가 아니고, 자원 격리는
인스턴스를 나눠야(D) 얻는다.

그런데 ⑥-1 에서는 같은 "자기 테넌트 전체 집계"인데 피해자가 겪는 정도가 다르다. 이유는 이웃
조회의 **페이지 수와 프로세스 수**다. A 에서는 테넌트 7 의 행이 힙 18,752 페이지 중
**16,404 페이지에 걸쳐** 흩어져 있어 10배의 페이지를 워커 셋이 훑는다. B 는 페이지가 C 와 같은데
병렬 계획을 받아 워커를 하나 띄운다(같은 크기의 C 는 직렬이다 — 파티션의 성질이 아니라 비용 모델이
임계 근처에서 갈린 것이고, 어느 쪽이 병렬을 받는지는 장비·설정의 값이다). C 는 둘 다 적다.

> **풀 모델의 진짜 시끄러운 이웃 문제는 CPU 가 아니라 흩어짐이다.** 테넌트 단위 배치 작업이
> 많다면 `tenant_id` 로 `CLUSTER` 하거나 B 로 간다 — §T-2 의 클러스터링 실험과 같은 원리다.

### 정리 — 무엇으로 고르는가

| 질문 | 답이 가리키는 쪽 |
|---|---|
| 테넌트를 가로지르는 질문이 자주 오는가 | 자주 → A/B. C 는 `UNION ALL` 이 테넌트 수만큼 자란다 (④) |
| 조건 누락이 보안 사고가 되는가 | 그렇다 → RLS 또는 C. B 는 막아 주지 않는다 (③) |
| 테넌트 단위 배치·집계가 무거운가 | 그렇다 → B/C, 또는 A + `CLUSTER`. 흩어진 A 는 이웃에게 10배 피해 (⑥-1) |
| 테넌트 수가 수백을 넘는가 | C 의 DDL·스키마 관리 팬아웃이 운영 사고가 된다 (⑤) |
| 한 테넌트가 자원을 독점하면 안 되는가 | 셋 다 못 막는다 → D (⑥-2) |

### tpch 판 — 테넌트 키가 팩트에 **없을** 때

```bash
./scripts/tpch/mt-tenant-isolation.sh          # 전부 (약 40초)
ONLY=125 ./scripts/tpch/mt-tenant-isolation.sh # ①②⑤만
```

위 tpcds 판은 테넌트(매장)가 팩트에 **직접** 있다 — `store_sales.ss_store_sk`. 그래서 RLS 정책도
파티션 키도 복합 인덱스도 바로 쓸 수 있었다. tpch 는 그 전제가 없다:

```
lineitem  →  orders(o_custkey)  →  customer(c_nationkey)  →  nation
            ↑ 테넌트(국가)는 팩트에서 2조인 떨어져 있다
```

그래서 tpch 판의 첫 질문은 "어느 전략이 나은가"가 아니라 **"격리를 논하기 전에 무엇을 먼저
지불해야 하는가"** 다. 답은 §T-9 의 그것 — 비정규화다. 전략은 N(정규화 그대로) /
A(`l_nationkey` 를 lineitem 에 내림) / B(A + LIST 파티션 25개) / C(국가별 스키마 25개).

**① 테넌트 범위 조회 — tpcds 와 달리 여기서는 갈린다**

SF=10(lineitem 5,999만 행), 4라운드 **교차** 측정 — 전략을 번갈아 돌고, buffers 는 최소
시간이 나온 바로 그 실행의 값이다:

| 전략 | 조인 | buffers | min(ms) | 편차 |
|---|---|---|---|---|
| N 정규화 | **2** | hit 383,882 + read 1,645,148 = **2,029,030** | 3,291.3 | ±14% |
| A 비정규화 | 0 | read 424,670 | 1,279.5 | ±23% |
| A + RLS | 0 | read 424,670 (**A 와 바이트 단위로 같다**) | 1,313.2 | ±10% |
| B 파티션 | 0 | read 29,391 | 119.4 | ±12% |
| C 스키마 | 0 | read 29,440 | 114.6 | ±6% |

tpcds 에서는 ①이 전략과 무관하게 2~3ms 였다. 여기서는 N 의 조인 2개가 테넌트 조회
**한 번마다** 붙는다. 테넌트 키가 팩트에 없다는 것은 조회 경로의 문제로 먼저 나타난다.

읽는 법 세 가지:

- **A vs A+RLS 는 시간으로 말하면 안 된다.** 2.6% 차이는 양쪽 편차(±10~23%) 안이다.
  대신 buffers 가 **바이트 단위로 같다** — RLS 정책이 A 의 접근량을 1페이지도 늘리지
  않았다. 테넌트 키가 그 행에 있으면 RLS 는 `WHERE` 한 줄과 같은 계획이 된다.
  ③에서 볼 정규화 상태의 RLS(서브플랜 4개)와 대비되는 값이다.
- **A vs B/C 는 14.4배**(424,670 : 29,391). SF=0.5 에서 14.3배였다 — **스케일 불변**이다.
  같은 행을 읽는데 페이지 수가 다르다면 그건 캐시도 계획도 아니고 **행이 흩어져 있다**는
  뜻이다. 비정규화만으로는 이 흩어짐이 안 없어진다.
- **N 의 편차가 SF=0.5 의 ±214~326% 에서 ±14% 로 내려앉았다.** 교차 측정이 서로의
  캐시를 날리는 벌은 데이터가 `shared_buffers` 보다 훨씬 커지면 사라진다 — 어차피
  아무도 캐시에 못 남는다. 편차가 크면 측정이 고장 난 게 아니라 **그 수치가 캐시에
  의존한다는 보고**고, 여기서는 그 의존이 없어졌다.

SF=0.5(고정 순서, 옛 측정)에서는 N 99.5 / A 61.7 / A+RLS 66.7 / B 31.0 / C 23.7 ms 였다.
순서 차이는 뒤의 ⑥에서 결론 하나를 뒤집는다.

**② 비정규화 입장료** — 백필 6초, 사본 331MB(원본 700MB 와 합쳐 1,031MB).
사본이 원본보다 작은 것은 실습에 필요한 컬럼만 가져왔기 때문이고, 운영에서는 원본에 컬럼을
**추가**하므로 원본이 커진다. `ADD COLUMN` 자체는 즉시지만 값을 채우는 UPDATE 는 전 행
재기록이라 테이블이 한 번 두 배가 된다.

**③ RLS 는 정규화 상태에서 구조적으로 불가능하다**

```
public.lineitem 의 컬럼 중 nation 관련: **없음**

CREATE POLICY ... USING (l_nationkey = 1)
→ ERROR:  column "l_nationkey" does not exist
```

조인을 넣은 정책(`l_orderkey IN (SELECT ... JOIN customer ...)`)은 문법상 가능하지만,
그 정책이 계획에 조인·서브플랜 노드 **4개**를 밀어 넣는다. 그리고 그 비용은
**그 테이블을 읽는 모든 쿼리**에 붙는다. RLS 는 "테넌트 키가 그 행에 있다"를 전제한다.

**④ WHERE 누락 유출** — tpcds 와 같은 결론이다. N·A·B 는 3,000,491 행 전부, A+RLS 와 C 는
123,225 행. 파티션은 격리가 아니다. 다만 tpch 에서는 그 RLS 를 쓰려고 ②를 먼저 지불했다.

**⑤ 테넌트 이동 — tpcds 에는 없던 축이고, 여기가 tpch 판의 핵심이다**

매장은 다른 매장이 되지 않지만 **고객은 국가를 옮긴다.** 그러면 그 고객의 과거 매출 행이
전부 다른 테넌트로 재분류돼야 한다. 고객 4789(100행)를 국가 5 → 7 로 옮길 때:

| 전략 | 서버 시간 | 건드리는 파티션 |
|---|---|---|
| **N 정규화** — `customer` 1행만 | **0.164 ms** | — |
| A 비정규화 — 그 고객의 팩트 행 전부 | 1.811 ms | — |
| B 파티션 — 옛 국가 모름 | 1.577 ms | **25개** |
| B 파티션 — 옛 국가 앎 | 1.106 ms | 1개 |

`li_p_7` 에 100행이 실제로 도착한다 — **행이 파티션을 넘는다**(내부적으로 DELETE+INSERT).

**N 이 한 자릿수 배로 압도한다.** ①에서 2조인 값을 치른 그 정규화가, ⑤에서는 정확히 그
이유로 이득이 된다. A·B 는 §T-9 의 전파 문제를 그대로 물려받는다 — 비정규화로 산 조회
속도의 청구서다.

프루닝의 가치는 **인덱스가 있느냐에 달렸다.** 위 표는 `o_custkey` 인덱스가 있는 상태라
프루닝을 못 해도 파티션마다 싸게 찾는다. 지우고 다시 재면:

| | 서버 시간 | |
|---|---|---|
| 인덱스 없이 옛 국가 모름 | **277.3 ms** | 25개 파티션 전부 Seq Scan |
| 인덱스 없이 옛 국가 앎 | 15.2 ms | 1개 |

인덱스가 있으면 1.4배, 없으면 **18배**. §T-3 의 "NL 이 무너지는 조건은 필터 폭이 아니라
안쪽 인덱스의 부재"와 같은 구조다. 그리고 테넌트 이동은 보통 "이 고객을 옮겨라"로 시작하지
옛 국가를 모른 채 시작한다 — 프루닝을 받으려면 **애플리케이션이 옛 테넌트를 기억해야** 하고,
그 요구는 스키마 선택이 애플리케이션에 떠넘긴 숙제다.

**⑥ 교차 테넌트 집계**

SF=10, 4라운드 교차 측정:

| 전략 | min(ms) | 편차 | buffers | 쿼리 길이 |
|---|---|---|---|---|
| N 정규화 (2조인) | 9,373.6 | ±6% | 1,533,670 | 184자 |
| A 비정규화 | 2,674.2 | ±11% | 740,132 | 80자 |
| B 파티션 | 4,018.7 | ±14% | 740,153 | 80자 |
| C 스키마 | 2,604.4 | ±22% | 741,024 | **1,978자** (`UNION ALL` ×25) |

**A vs B 가 이 표의 유일한 깨끗한 비교다.** buffers 가 0.003% 차이인데 시간은 1.50배 —
읽는 양이 같으므로 그 1.50배는 접근 경로가 아니라 **파티션 `Append` 자체의 값**이다.
25개 자식을 열고 각각의 부분집계를 모으는 비용이고, 테넌트 수에 비례해 자란다. ①에서
B 를 14.4배 빠르게 만든 그 파티션이, 전 테넌트를 훑는 질문에서는 반대로 청구서를 낸다.

**정정 — C 가 제일 빠르다는 옛 결론은 측정 노이즈였다.** SF=0.5 고정 순서에서는
C 186.4 / A 229.7 ms 로 C 가 19% 앞섰다. SF=10 교차 측정에서 C 2,604 (±22%) 와
A 2,674 (±11%) 는 **구분되지 않는다** — 차이 2.6% 가 편차 안이다. 앞의 것은
§T-0 원칙 6 이 경고하는 바로 그 편향(고정 순서 + 단발 측정)이었다.

그리고 C 는 애초에 A 와 같은 쿼리 모양이 아니다. `UNION ALL` 25갈래 각각이 상수
nationkey 를 달고 있어 **`GROUP BY` 를 구조적으로 건너뛴다.** 같은 일을 더 빨리 하는 게
아니라 다른 일을 한다. 그런데도 A 와 같은 시간에 도착한다는 것은 C 가 이 축에서
사는 게 없다는 뜻이다 — 대신 국가가 하나 늘 때마다 이 1,978자를 고쳐야 하고, 빠뜨리면
조용히 틀린 합계가 나온다.

방향 자체는 tpcds 와 같다. 다만 테넌트가 25개라 C 의 부담이 더 크다.

### MySQL / InnoDB 판 — 엔진을 바꾸면 같은 전략이 같은 값을 갖는가

```bash
./scripts/restore-lab.sh --mysql                 # MySQL 쪽 선행 조건 (데이터 + **인덱스**)
./scripts/tpch/mt-tenant-isolation-mysql.sh      # 전부 (SF=0.5 기준 약 3분)

SAMPLE=3000000 ./scripts/tpch/mt-tenant-isolation-mysql.sh   # 큰 적재에서 표본만
FORCE=1        ./scripts/tpch/mt-tenant-isolation-mysql.sh   # 규모 가드 무시
ONLY=2         ./scripts/tpch/mt-tenant-isolation-mysql.sh   # ②만 — 준비도 A·A′ 만 만든다
```

> **규모 주의.** lineitem 복사본 3개 + 테넌트별 DB 25개를 만든다. SF=0.5(300만 행)에서
> 준비 215초 / 약 1.9GB 인데, SF=10(6,000만)이면 **1시간대 / 40GB** 다. 1,000만 행을
> 넘으면 스크립트가 추정치를 찍고 멈추므로 `SAMPLE` 이나 `FORCE` 로 고른다.
> 표본은 `l_orderkey % N` 으로 솎아 테넌트 분포를 보존한다 — `LIMIT` 으로 뜨면
> 조인 순서에 따라 국가 몇 개만 들어와서 **측정 대상 테넌트가 0행이 된다**(실제로 그랬다).
>
> **`ONLY` 는 준비도 줄인다.** 고를 절이 안 쓰는 복사본은 만들지 않는다 —
> `① 전부 · ② A·A′ · ③ A · ④ 전부 · ⑤ (없음) · ⑥ A·A′·B`.
> SF=0.5 에서 전부 215초 / `ONLY=2` 91초 / `ONLY=5` 0초.
> 제일 비싼 단계는 C(테넌트별 DB 25개)다 — `li_a` 를 보조 인덱스로 훑어 PK 로
> 되찾아가는, **②에서 재는 바로 그 느린 패턴**을 25번 반복하기 때문이다.
> SF=10 전체 실행에서 `li_a` 하나 만드는 데만 2시간 넘게 걸렸다(10.6GB/11.9GB, 7,388초).

> `--mysql` 을 먼저 돌린다. MySQL 쪽은 PostgreSQL 과 별도로 적재해야 하고, `load` 는 됐는데
> `index --db=mysql` 이 안 돈 상태가 실제로 있었다 — 그 상태로 재면 **에러 없이 숫자만**
> 틀린다(정정 8번과 같은 함정). `--mysql` 이 행수와 인덱스 수를 같이 본다.

앞의 두 판이 "테넌트 키가 팩트에 있는가"를 물었다면, 이 판은 **"엔진이 바뀌면 같은 전략이 같은
값을 갖는가"** 를 묻는다. 답은 아니오다. 같은 데이터(lineitem 300만, 국가 25개), 같은 메모리
(buffer pool 1GB = shared_buffers 1GB)로 맞춰도 PostgreSQL 실습에서는 나올 수 없는 것이 넷 나온다.

전략에 하나가 더 생긴다 — **A′(테넌트를 PK 선두로)**. PostgreSQL 에서는 의미 없는 구분이지만
InnoDB 에서는 PK 가 곧 물리 배치다.

**① 테넌트 범위 조회 — PostgreSQL 판과 순서가 뒤집힌다**

| 전략 | 계획 | min |
|---|---|---|
| N 정규화 (2조인) | Nested loop inner join | 195 ms |
| A 비정규화 (보조 인덱스) | Index lookup using k_ten | **303 ms** |
| A′ 테넌트가 PK 선두 | Index lookup using **PRIMARY** | **46 ms** |
| B 파티션 | Index lookup using PRIMARY | 52 ms |
| C 테넌트별 DB | Table scan | 39 ms |

PostgreSQL tpch 판에서는 N 이 제일 느렸다(99.5ms vs A 61.7ms). 여기서는 **N 이 A 를 이긴다** —
비정규화를 하고도 더 느려졌다. InnoDB 의 보조 인덱스는 행 위치가 아니라 **PK 값**을 담으므로,
A 는 테넌트 행 12만 개를 찾은 뒤 PK 로 클러스터드 인덱스를 12만 번 되찾아간다. 그 랜덤 접근이
조인 두 번보다 비싸다. **"비정규화하면 빨라진다"가 InnoDB 에서는 PK 를 어떻게 잡느냐에 달렸다.**

**② 클러스터드 PK — A vs A′ 가 6배**

| | min |
|---|---|
| A `PK=(l_orderkey,l_linenumber)` + `KEY(l_nationkey,…)` | 287 ms |
| A′ `PK=(l_nationkey,l_orderkey,l_linenumber)` | **48 ms** |

tpcds 판 ⑥에서 "풀 모델의 진짜 문제는 CPU 가 아니라 흩어짐"이라고 했고, PostgreSQL 에서 그
해법은 `CLUSTER`(일회성, 이후 다시 흐트러진다)였다. InnoDB 에서는 **PK 설계가 곧 물리 배치라
그 상태가 유지된다.** 엔진이 주는 것이다.

**그 대가 — 같은 인덱스 하나를 견줘야 보인다**

> **⚠️ 여기에 "주장과 반대 방향의 표"가 붙어 있었다.** "PK 가 넓어지면 보조 인덱스도 넓어진다"
> 밑에 표 총량(`index_length`)을 찍었는데, `li_a` 에는 테넌트 보조 인덱스 `k_ten` 이 하나 더
> 있어서 **총량은 오히려 PK 가 좁은 A 가 크게 나온다**(SF=0.5 실측: A 268MB / A′ 169MB).
> 각주로 "개수가 달라 총량을 비교하면 안 된다"고 적어 두었지만, 그러면 표가 주장을 하나도
> 뒷받침하지 못한다. 지금은 **양쪽에 똑같이 있는 `k_cust(o_custkey)` 한 개만** 견준다 —
> 정의도 행 수도 같고 다른 것은 담고 있는 PK 뿐이다.

| 인덱스 (`mysql.innodb_index_stats`) | li_a (PK 2컬럼) | li_ac (PK 3컬럼) |
|---|---|---|
| PRIMARY | 349.0 MB | 348.0 MB |
| **k_cust (o_custkey)** | **141.8 MB** | **168.9 MB** |
| k_ten (l_nationkey, l_shipdate) | 125.9 MB | — |

같은 `k_cust` 가 **1.19배 넓어졌다.** PK 가 `(l_orderkey,l_linenumber)` 에서
`(l_nationkey,l_orderkey,l_linenumber)` 로 늘어난 몫이다 — InnoDB 의 보조 인덱스는 행 위치가
아니라 **PK 값**을 담기 때문이다. **A′ 의 이득은 공짜가 아니다.** 보조 인덱스를 많이 쓰는
워크로드에서는 이게 청구서다.

**③ RLS 가 없다 — 그리고 대체물은 성질이 다르다**

```
CREATE VIEW ... WHERE l_nationkey = @app_tenant
→ ERROR 1351 (HY000): View's SELECT contains a variable or parameter
```

뷰에 세션 변수를 직접 못 쓰므로 저장 함수를 한 겹 끼운다. 그렇게 만든 뷰는 동작한다
(tenant=3 → 123,225행, tenant=7 → 117,475행). 그리고 앱 계정이 원본 테이블을 직접 읽으면
`ERROR 1142: SELECT command denied`.

**격리가 뷰가 아니라 권한에서 나온다는 것이 핵심이다.** PostgreSQL 의 RLS 는 테이블에 붙어
누가 어떻게 오든 적용되지만, 여기서는 앱 계정이 원본 테이블에 `SELECT` 권한을 갖는 순간 방어가
통째로 사라진다. 그리고 그 권한은 흔히 "마이그레이션 때문에" 또는 "배치 때문에" 주어진다.

**⑤ 파티션 제약 — PostgreSQL 에는 없는 규칙**

```
PARTITION BY LIST (l_nationkey), PRIMARY KEY (l_orderkey, l_linenumber)
→ ERROR 1503 (HY000): A PRIMARY KEY must include all columns in the table's partitioning function
```

**파티션 키는 모든 유니크 키에 포함돼야 한다.** 그래서 MySQL 에서 "테넌트로 파티션한다"는 결정은
자동으로 "테넌트를 PK 에 넣는다"는 결정이고, InnoDB 에서 그것은 곧 ②의 물리 배치 변경이다.
**세 결정이 하나로 묶여 있다.** PostgreSQL 에서는 셋이 서로 독립이었다 — 파티션하면서 PK 를
그대로 둘 수 있다. 선택지가 엔진에 의해 줄어든 것이다.

**⑥ 테넌트 이동 — ②의 청구서. 단 규모에 따라 다르다**

| (가) 점 이동 (고객 1명, 119행) | 회당 |
|---|---|
| N 정규화 — `customer` 1행 | 0.97 ms |
| A 비정규화 | 5.13 ms |
| A′ PK 선두 | 4.26 ms |
| B 파티션 | 4.83 ms |

| (나) 대량 이관 (국가 하나, 121,257행) | 시간 | 보조 인덱스 |
|---|---|---|
| A 비정규화 | 4,426 ms | 2개 |
| A′ PK 선두 | **6,791 ms** | **1개** |
| B 파티션 | 3,248 ms | 1개 |

점 이동에서는 네 전략이 사실상 같다 — 100여 행짜리 작업에서 과장하면 안 된다. 갈리는 것은
대량 이관이고, **A′ 가 보조 인덱스를 하나 더 적게 갖고도 A 보다 1.5배 느리다.** InnoDB 에서
PK 를 바꾸는 UPDATE 는 제자리 수정이 아니라 클러스터드 인덱스에서 지우고 다시 넣는 일이고,
그 행을 가리키던 보조 인덱스 엔트리도 새 PK 값으로 고쳐야 한다. 인덱스 수로 설명되지 않는
몫이 그것이다.

> 조회를 위해 테넌트를 PK 선두에 놓는 결정은 **테넌트가 잘 안 바뀔 때** 옳다. tpcds 의
> 매장이라면 좋은 선택이고, 고객의 국가처럼 움직이는 축이라면 ②의 이득(6배)과 (나)의 비용을
> 워크로드 비율로 저울질해야 한다.

> **⚠️ 위 두 문장은 한동안 스크립트에 박혀 있었다 — 맞는 동안에도 근거는 재지 않았다.**
> `"②에서 A′ 가 이긴 그 결정의 청구서"` 는 `ONLY=6` 으로 ②를 건너뛴 실행에서도, A′ 가 진
> 실행에서도 그대로 찍혔다. `"A′ 가 A 보다 느린데 **보조 인덱스가 하나 더 적은데도**"` 는
> 방향(A′>A)도 인덱스 수 관계(A′<A)도 **둘 다 가정**이었다 — 우연히 맞았을 뿐이다.
> 지금은 `S_RATIO`·`BULK_RATIO`·실제 인덱스 수를 재서 말한다. 2026-09-23 재실행(같은 SF=0.5,
> CPU 4)에서는 ② 9.7배 · (나) A 8,378ms / A′ 14,926ms / B 5,596ms → **A′/A 1.78배**,
> 보조 인덱스 A 2개 / A′ 1개로 세 값 모두 확인된 채 찍혔다. 같은 실행의 (가) 점 이동은
> N 1.75 / A 9.50 / A′ 14.47 / B 6.48 ms 로 **A′ 가 가장 비쌌다** — 위 표(A′ 4.26ms 로 가장 쌈)와
> 순서가 다르다. 한 자릿수 ms 구간이라 장비가 바뀌면 순서가 바뀐다는 뜻이고, 그래서 스크립트는
> (가)에서 최댓값이 누구인지도 매번 재서 말한다.

**재현 — 다른 버전·다른 규모·다른 접속 경로에서 같은 것이 나오는가**

위 표는 MySQL 8.0.46(호스트 설치, 호스트 클라이언트, SF=0.5 전체)이다. 같은 스크립트를
**MySQL 8.4.11**(Docker, `docker exec` 클라이언트, SF=10 에서 `SAMPLE=3000000` — 원본
5,999만 행에서 `l_orderkey % 20` 으로 솎은 300만 행)로 돌린 결과다.

②는 **서버 시간**(`EXPLAIN ANALYZE`)으로 잰다. 벽시계로 재면 클라이언트 왕복이 섞이는데,
`docker exec` 는 프로세스를 하나 더 띄우므로 그 몫이 호스트 클라이언트보다 크다.

| ② A vs A′ | 환경 | A | A′ | 배수 |
|---|---|---|---|---|
| SF=0.5 전체 | 8.0.46 / 호스트 / 벽시계 | 459 ms | 88 ms | 5.2x |
| 1/11 표본 | 8.0.46 / 호스트 / 서버 | 20.5 ms | 3.82 ms | 5.4x |
| **SF=10 1/20 표본** | **8.4.11 / docker / 서버** | **171 ms** | **21.9 ms** | **7.8x** |

| ⑥(나) 대량 이관 | A (보조 2개) | A′ (보조 **1개**) | B 파티션 | A′/A |
|---|---|---|---|---|
| 8.0.46 / SF=0.5 전체 | 6,740 ms | 9,906 ms | 5,869 ms | 1.47 |
| **8.4.11 / SF=10 1/20 표본** | **2,638 ms** | **3,256 ms** | **2,464 ms** | **1.23** |
| 8.4.11 / 같은 조건 재실행 | 1,982 ms | 2,805 ms | 1,950 ms | 1.42 |

**②의 7.8배는 같은 환경에서 두 번 독립적으로 나왔다**(171/21.9 와 158/20.2). 벽시계 값은
두 실행 사이에 15% 가까이 움직였는데 서버 시간 배수는 소수점까지 같았다 — 왕복비를
빼고 재는 것의 값이 여기서 보인다. ⑥(나)의 A′/A 는 1.23 → 1.42 로, SF=0.5 의 1.47 과
같은 구간에 들어온다.

> **배수를 고정값으로 외우면 안 된다 — 버퍼 풀 상태에 크게 의존한다.** A 의 비용은
> 흩어진 행을 되찾는 랜덤 접근이라 그 페이지가 캐시에 있으면 싸고 없으면 디스크로 나간다.
> ①을 먼저 돌려 데운 실행에서 7.8배가 두 번 나왔고, `ONLY=26` 으로 ①을 건너뛴 차가운
> 실행에서는 **26~28배**였다. 스크립트가 ①을 건너뛴 실행에는 그 경고를 같이 찍는다.
> 바뀌지 않는 것은 배수가 아니라 **방향**이다.

**배수는 환경 함수이고, 방향은 아니다.** ②의 5~8배와 ⑥의 "A′ 가 보조 인덱스를 하나 더
적게 갖고도 더 느리다"가 버전·규모·접속 경로를 바꿔도 그대로 나온다. 그리고 두 실행 모두에서
**B(파티션)가 대량 이관에서 제일 빠르다** — 파티션 간 이동이 한 테이블 안에서 PK 를 바꾸는
것보다 싸다. §X-1 tpch(PostgreSQL) 판 ⑥에서 파티션이 청구서를 냈던 축과 반대 방향이다.

왕복비 계기가 스스로를 검증한 것도 기록해 둔다. 8.4.11 실행의 헤더가 왕복 55ms 를 찍었는데:

| | ① 벽시계 | ② 서버 | 차 |
|---|---|---|---|
| A | 236 ms | 171 ms | 65 ms |
| A′ | 74 ms | 21.9 ms | 52 ms |

두 독립 측정의 차가 모두 헤더의 55ms 근처다 — `벽시계 = 서버 + 왕복`이 실제로 성립한다.
왕복비를 빼고 보면 A′ 19 / B 20 / C 15ms 로 **셋은 구분되지 않고** A 만 9배 위에 있다.

> **표본 실행에서 N 은 다른 모집단이다.** `SAMPLE` 은 복사본 A·A′·B·C 에만 적용된다 —
> N 은 원본 `lineitem → orders → customer` 를 그대로 조인하는 전략이라 손대지 않기 때문이다.
> 그래서 8.4.11 실행의 ①에서 N 이 122,632ms 로 찍혔는데, 그건 전략이 나빠서가 아니라
> **20배를 읽어서**다(④가 N 만 59,997,159행을 돌려준 것이 증거다. 나머지는 2,998,730행).
> 스크립트가 이제 그 행에 `※` 를 붙이고 해석에서 N 을 뺀다. **①의 N-vs-A 역전을 보려면
> `SAMPLE` 없이 돌려야 한다** — SF=10 전체는 준비만 약 70분, 디스크 40GB 다.

**④ WHERE 누락 유출** — 결론은 같다. N·A·A′·B 전부 3,000,491행 유출, 격리되는 것은
테넌트별 DB(C)와 뷰+권한뿐이다. 파티션은 여기서도 격리가 아니다.

> **MySQL 에서는 스키마 = 데이터베이스다.** 그래서 '테넌트별 스키마'(C)와 '테넌트별 DB'(D)의
> 경계가 PostgreSQL 만큼 뚜렷하지 않다. 위 표의 C 는 실제로는 DB 25개다.

### TPC-DS × MySQL — 네 번째 칸: PK 설계로 흩어짐을 없앨 수 있는가

```bash
./scripts/restore-lab.sh --mysql                  # 선행 조건 (여기서 인덱스 누락이 실제로 잡혔다)
./scripts/tpcds/mt-tenant-isolation-mysql.sh      # 전부 (약 2분 15초)
ONLY=123 ./scripts/tpcds/mt-tenant-isolation-mysql.sh
KEEP=1   ./scripts/tpcds/mt-tenant-isolation-mysql.sh
```

앞의 세 칸이 남긴 것: tpcds × PG 는 **진짜 문제가 흩어짐**이라고 했고(⑥), PostgreSQL 의 처방은
`CLUSTER` — 일회성이라 쓰기가 쌓이면 다시 흐트러진다. tpch × MySQL 은 **PK 선두가 그 흩어짐을
구조로 없애지만 테넌트 이동이라는 청구서를 받는다**고 했다(대량 이관 1.5배). 이 칸은 그 둘이
만나는 자리다 — tpcds 의 테넌트는 **매장**이고, 매장은 다른 매장이 되지 않으므로 청구서가 없다.
**이상적인 조건에서 PK 설계만으로 충분한가**가 이 판의 질문이다.

| | 전략 | 이 실습에서의 형태 |
|---|---|---|
| A | 원본 PK + 테넌트 보조 인덱스 | `PK(ss_item_sk, ss_ticket_number)` + `KEY(ss_store_sk, ss_sold_date_sk)` |
| A′ | 테넌트를 PK 선두로 | `PK(ss_store_sk, ss_item_sk, ss_ticket_number)` + `KEY(ss_sold_date_sk)` |
| B | A′ + LIST 파티션 12개 | `PARTITION BY LIST (ss_store_sk)` |
| C | 테넌트별 DB | `mt_s1..mt_s12.store_sales` |

**① 좁은 범위(한 매장의 한 달)에서는 갈리지 않는다**

| 전략 | min |
|---|---|
| A 원본 PK + 보조 인덱스 | 38 ms |
| A′ 테넌트가 PK 선두 | 50 ms |
| B 파티션 | 40 ms |
| C 테넌트별 DB | 42 ms |

보조 인덱스 `(store, date)` 가 이 질문에 딱 맞아 A 도 적은 행만 만진다. 오히려 A′ 가 조금 느리다.
**물리 배치는 좁은 범위에서 값을 못 낸다** — ①은 전략 선택의 근거가 못 된다.

**② 범위를 넓히면(한 매장 전체) 7배 — 그리고 그 정체를 증명한다**

| | 계획 | min |
|---|---|---|
| A 원본 PK + 보조 인덱스 | Index lookup using k_store | **365 ms** |
| A′ 테넌트가 PK 선두 | Index lookup using PRIMARY | **51 ms** |
| A + 커버링 인덱스 `k_cover(ss_store_sk, ss_net_profit)` | Covering index lookup | **50 ms** |

PostgreSQL tpcds 판 ⑥은 이 차이를 **힙 페이지 분산**으로 쟀다(매장 7의 행이 18,752 페이지 중
16,404 페이지에 걸쳐 있었다, `ctid` 측정). **InnoDB 에는 힙이 없다 — 테이블이 곧 PK 트리다.**
그래서 같은 문제가 다른 모습으로 나온다: 보조 인덱스에서 찾은 행마다 **PK 로 클러스터드 인덱스를
되찾아가는 횟수**다. 읽는 행 수는 A 와 A′ 가 같으므로 행 수로는 안 보인다. 세 번째 줄이 증명이다 —
되찾기를 없애니 A 가 A′ 수준이 된다.

> 커버링은 **질문마다** 필요한 컬럼이 달라 인덱스가 늘어난다. A′ 는 질문이 무엇이든 테넌트 행이
> 이미 모여 있다. 그리고 `CLUSTER` 와 달리 그 상태가 **유지된다** — 엔진이 주는 것이다.

**③ 시끄러운 이웃 — 가설이 반증됐다. 이 절은 그 기록이다**

처음 쓴 예상: "②에서 이웃 조회가 A′ 에서 6배 싸니, 이웃이 적게 일하고 따라서 피해도 줄 것이다."

| 전략 | 이웃 1회 | 피해자 혼자 | 이웃 동시 | 지연 증가분 |
|---|---|---|---|---|
| A 원본 PK | 384 ms | 0.031 s | 0.041 s | **+0.0100 s** |
| A′ 테넌트가 PK 선두 | 60 ms | 0.048 s | 0.061 s | **+0.0130 s** |

**반대였다.** 이웃 1회 비용은 6배 넘게 줄었는데 피해자의 지연 증가분은 오히려 늘었다.
부하는 `쿼리 한 번의 비용 × 빈도`인데 앞엣것만 줄이고 뒤엣것을 놔두면 총량은 안 준다 —
여기서 이웃은 고정 횟수로 돌므로 **싸질수록 더 자주 때린다.** 엄밀히는 이 측정이 '같은 이웃'을
비교한 것이 아니다. 배치를 바꾸면 이웃이 하는 일의 성질 자체가 바뀌어 통제된 비교가 애초에 불가능하다.
(A′ 의 피해자 자신이 더 느린 것은 ①의 이유다. 분모가 다르니 비율이 아니라 증가분으로 읽는다.)

→ 남는 결론: **물리 배치는 '넓은 범위 한 방'을 싸게 만들지, 이웃 문제를 풀지 않는다.**
PostgreSQL tpcds 판 ⑥-2 의 "CPU 는 어떤 전략도 못 막는다"와 같은 자리이고, 여기서 한 걸음 더
나간다 — 싸게 만든 것이 오히려 **더 자주 오게** 만들 수도 있다.

**④ WHERE 누락 유출** — A·A′·B 전부 2,000,000행 유출(내 테넌트는 166,658행). 격리되는 것은
테넌트별 DB(C)와 뷰+권한뿐이고, 앱 계정이 원본 테이블을 직접 읽으면 `ERROR 1142`.
네 칸 모두 결론이 같다 — **파티션은 격리가 아니다.**

**⑤ 파티션 제약 — 같은 `ERROR 1503`, 다른 대가**

```
PARTITION BY LIST (ss_store_sk), PRIMARY KEY (ss_item_sk, ss_ticket_number)
→ ERROR 1503 (HY000): A PRIMARY KEY must include all columns in the table's partitioning function
```

tpch × MySQL 판과 같은 제약이지만 **대가가 다르다.** tpch 에서는 이 제약이 "테넌트를 PK 에
넣어라"를 강제했고 그 청구서가 테넌트 이동이었다(고객의 국가는 움직인다). tpcds 에서는 매장이
안 움직이므로 청구서가 없다 — 제약이 강제하는 선택이 마침 ②에서 이미 원하던 선택과 같다.
**제약이 손해가 아닌 드문 경우다.**

**⑥ 그 청구서가 정말 없는가 — 데이터로 확인**

```
매장수 12 / 팩트에_등장하는_매장 12 / SCD_이력컬럼 2
```

`SCD_이력컬럼 = 2` 는 `store` 에 `s_rec_start_date`·`s_rec_end_date` 가 있다는 뜻이고, 이 차원이
**SCD Type 2** 로 설계됐다는 표시다 — 매장 속성이 바뀌면 기존 행을 고치는 대신 새 행을 추가한다.
즉 이미 팔린 매출의 `ss_store_sk` 는 옮겨지지 않는다. **사실상 불변 축이다.**

→ 그래서 이 칸이 네 조합 중 **PK 선두 전략이 가장 잘 맞는 자리**다: 테넌트 키가 이미 팩트에 있고
(tpch 와 다름), PK 에 넣어도 청구서가 없고(tpch 와 다름), 넣으면 흩어짐이 구조적으로 사라진다
(PostgreSQL 과 다름). 같은 전략이 어느 칸에서는 최선이고 어느 칸에서는 손해라는 것 — 네 판을
다 돌린 이유가 그것이다.

### 네 칸을 같이 읽으면

먼저 **데이터 축**(PostgreSQL 두 판):

| | tpcds (팩트에 테넌트 키 있음) | tpch (2조인 떨어져 있음) |
|---|---|---|
| 시작점 | 바로 전략을 고르면 된다 | **비정규화를 먼저 지불**해야 선택지가 열린다 |
| ① 조회 | 전략 무관 2~3ms | N 만 2조인을 짊어진다 (99ms vs 24~62ms) |
| RLS | 바로 가능 | 키가 없으면 정책이 조인을 짊어진다 |
| 테넌트 이동 | 없는 축 (매장은 안 움직인다) | **N 이 압도** (0.16ms vs 1.1~1.8ms) |
| 파티션 | 격리가 아니다 | 격리가 아닌 데다 **행이 파티션을 넘는다** |

→ **"테넌트 키가 팩트 행에 있는가"가 먼저 답해야 할 질문이다.** 없으면 격리 전략을 고르는
문제가 아니라 비정규화를 할지 말지의 문제이고, 그 결정은 §T-9 의 계산(조회 이득 vs 전파 비용)
으로 돌아간다. ⑤가 보여주듯 전파 비용이 조회 이득을 넘어서는 워크로드도 있다.

그리고 **엔진 축**을 더하면 2×2 가 된다. 같은 전략에 칸마다 다른 값이 붙는다:

| | PostgreSQL | MySQL / InnoDB |
|---|---|---|
| **tpcds** (테넌트 키 있음) | 흩어짐이 진짜 문제. 처방은 `CLUSTER` — **일회성**, 다시 흐트러진다 | **PK 선두로 구조적 해결**(②, 7배). 매장은 안 움직여 **청구서가 없다** — 네 칸 중 최적 |
| **tpch** (2조인 떨어져 있음) | 비정규화가 격리의 **입장료**. 안 하면 정책이 조인을 짊어진다 | 비정규화만으로는 **더 느려진다**(①, N 이 A 를 이긴다). PK 를 어떻게 잡느냐가 전부 |

세 가지는 네 칸 전부에서 같았다. **파티션은 격리가 아니고**(④), 격리는 권한 경계에서만 나오며,
**시끄러운 이웃은 어떤 배치로도 안 풀린다**(③ / PG ⑥-2). 나머지는 전부 칸에 따라 값이 바뀐다 —
"테넌트 키가 팩트에 있는가"와 "PK 가 물리 배치인가", 이 두 질문이 먼저다.

> **자기 함정 셋** — 이 실습을 만들면서 세 번 틀린 결론을 적었다가 실행에서 뒤집혔다.
> (1) ⑥의 "순수 CPU 이웃" 이 int4 를 넘쳐(`i*i`) pgbench 가 조용히 죽었고, 이웃 없이 잰
> "감소 없음"을 결과로 적을 뻔했다 — 이웃 프로세스의 종료 코드를 검사하도록 고쳤다.
> (2) 정리 SQL 을 한 `-c` 에 몰아 보내 `DROP ROLE` 실패가 앞의 `DROP TABLE` 까지 롤백시켰고,
> 두 번째 실행이 첫 실행의 테이블을 그대로 썼다. ⑤가 "이미 있다"로 41ms 에 끝나며 드러났다.
> (3) B 의 이웃 효과를 "파티션 잠금 비용"으로 쓰려다 `-M prepared` 에서도 그대로여서 접었고,
> 대기 이벤트를 표본 추출해 `BgWorkerShutdown` 을 보고서야 병렬 워커라는 것을 알았다.


> 저장 매체가 SSD/NVMe로 바뀐 지금도 그대로 성립한다. 다만 수치 기준(0.5%/20% 전환점,
> random_page_cost)은 하드웨어에 따라 이동하므로 — 그 전환점을 **직접 측정하는 것**(T-2)이
> 이 랩의 존재 이유다.

## X-2 | 무정지 스키마 변경 — INT→BIGINT, 네이티브 COPY vs gh-ost

`ALTER TABLE ... ADD COLUMN`은 MySQL 8.0.12+에서 `ALGORITHM=INSTANT`라 메타데이터만
바꾸고 즉시 끝난다 — 온라인 DDL 도구가 필요 없다. 반면 **컬럼의 타입을 바꾸는 것
(INT→BIGINT)은 INSTANT도 INPLACE도 안 된다**. 이 환경에서 직접 확인했다:

```
$ ALTER TABLE osctest.orders MODIFY cust_id BIGINT NOT NULL, ALGORITHM=INPLACE;
ERROR 1846 (0A000): ALGORITHM=INPLACE is not supported... Try ALGORITHM=COPY.
```

PK가 INT로 만들어진 뒤 21억(2^31)에 다가가는 것이 실무에서 가장 흔히 "무정지 스키마
변경"이 필요해지는 이유이고, gh-ost·pt-online-schema-change가 존재하는 이유 그 자체다.
그래서 ①②에서 그 대비(INSTANT 대 COPY)를 먼저 찍고, ③④에서 COPY의 대가(쓰기 차단)와
gh-ost가 그걸 어떻게 피하는지(백필+binlog 적용+원자적 cutover, 그리고 replica lag
쓰로틀)를 잰다. 모든 측정 구간에 배경 쓰기 부하(4연결 랜덤 단건 UPDATE)를 걸고,
**TPS>0로 실제로 돌고 있는지 확인한 뒤에만** 쟀다 — 부하 없이 재면 "차단"도 "쓰로틀"도
잴 대상이 없어 숫자가 거짓말이 된다.

```bash
./scripts/mysql-osc/setup-topology.sh   # 1 primary + 2 replica(정상 1 / 지연 1), 1,000만 행
./scripts/mysql-osc/t-online-ddl.sh     # 전부
ONLY=3 ./scripts/mysql-osc/t-online-ddl.sh          # gh-ost 청크 스윕만
CHUNKS="100 1000 10000" ./scripts/mysql-osc/t-online-ddl.sh
```

### 실측 결과 (10,000,000행, MySQL 8.4.11, Docker 3컨테이너, 배경 쓰기 부하 2,300~3,700행/초 하에서)

(아래는 로더 재작성 + 버퍼풀/fsync 튜닝 + `profiled-run.sh` 오케스트레이터 레이스
수정을 전부 반영한 **최종** 수치다 — 초기 측정값은 로더가 UPDATE 한 건마다 새
연결을 만드는 구조적 버그가 있어 실제 하드웨어 성능을 전혀 반영하지 못했다. 그
경과는 아래 "환경을 만들며 겪은 함정" 참조.)

**① ADD COLUMN(INSTANT) — 도구가 필요 없다**

| | 소요 | 쓰기 로그 최대 공백 |
|---|---|---|
| `ADD COLUMN note VARCHAR(50), ALGORITHM=INSTANT` | 70ms | 2ms |

메타데이터만 바꾸므로 소요 시간과 최대 공백이 둘 다 배경 부하의 쓰기 간격 수준이다
— 사실상 무정지.

**② MODIFY INT→BIGINT, 네이티브 ALTER(COPY) — 쓰기가 멈추는 시간**

| | 소요 | 쓰기 로그 최대 공백 | 공백/전체 |
|---|---|---|---|
| `MODIFY cust_id BIGINT, ALGORITHM=COPY`(묵시) | 17.5초 | 15.2초 | **87%** |

COPY는 전체 ALTER 시간 중 거의 전부 쓰기를 막는다 — 1,000만 행 COPY 17.5초 동안
배경 쓰기가 15.2초(87%) 끊겼다.

**③ 같은 변경을 gh-ost로 — 청크 크기별 백필 처리량과 cutover 블로킹**

(아래는 동기식 로더(`_loader-body.sh`) + `FSYNC_MODE=fast` 로 재검증한 **최종**
수치다 — 이전 버전은 배치 숨김 버그가 있던 로더로 쟀던 6~12ms 라는 완전히
틀린 값이었다. 경위는 바로 아래 참조.)

| 청크 | 소요(초) | cutover 블록(ms) | 백필 행/초(추정) |
|---|---|---|---|
| 100 | 1,260.3 | 1,099 | 7,935 |
| 1,000 | 255.1 | 1,431 | 39,205 |
| 10,000 | 120.0 | 1,121 | 83,316 |

청크를 키우면 백필 처리량이 올라가고(100→10,000에서 **10.5배**) 전체 소요는 크게
줄어드는데(1,260.3초→120.0초), **cutover 블로킹은 청크 크기와 거의 무관하게
~1.1~1.4초로 고정**된다. 네이티브 COPY의 15.2초(87%) 블로킹보다는 여전히
훨씬 짧지만, 아래에서 보듯 이 ~1초는 처음 생각했던 "한 자릿수 ms"가 아니다.

> ⚠️ **이 표는 측정 방법의 숨김 버그를 고친 뒤 10,000,000행 실측으로 확정한
> 값이다 — 이전 버전(6~12ms)은 틀렸다.** `max_gap_ms()`(배경 로더의 쓰기
> 로그에서 최대 공백을 뽑는 함수)가 의존하던 로더 구조("생성기 \| psql/mysql
> \| while read")는 클라이언트가 입력을 처리 속도보다 빠르게 받으면 **아직
> 안 실행된 여러 statement 를 한 번에 서버로 보내고, 결과도 전부 끝난 뒤에야
> 한꺼번에 뱉는다**는 걸 놓쳤다 — 그 사이 실제로 1초 가까이 막혀 있어도
> 로그엔 거의 동시에 여러 줄이 찍혀서 공백이 사라졌다. 로컬 재현(2M행,
> `RENAME TABLE`로 gh-ost cutover를 흉내낸 것)으로 먼저 확인했고(구버전
> 로더 "최대 공백 0ms" vs 동기식 로더 114~217ms), 이번에 **실제
> 10,000,000행 도커 토폴로지에서 고친 로더로 재측정해 1,099~1,431ms** 로
> 확정했다 — 과거 6~12ms 대비 자릿수가 다른(약 100~200배) 값이다.
>
> **흥미로운 점**: 이번 측정은 `FSYNC_MODE=fast`(durable 커밋 fsync 꺼짐)
> 상태에서도 cutover 가 여전히 ~1.1~1.4초였다 — 즉 §9 전체를 괴롭혔던
> "커밋마다 fsync" 병목이 원인은 아니다. PostgreSQL X-3 에서 찾은
> "cutover ~1,032ms 의 원인이 autovacuum 의 자기취소 주기(`deadlock_timeout`
> 기본 1초)였다"는 발견과 자릿수가 묘하게 비슷하다 — MySQL 쪽에도 ~1초
> 주기로 자기 자신을 체크/양보하는 비슷한 메커니즘(예: `innodb_lock_wait_
> timeout` 류가 아니라 더 짧은 주기의 내부 체크)이 있는지는 아직 확인 못
> 했다. 이건 §X-2 의 다음 과제로 남겨 둔다 — 지금은 추측하지 않는다.
>
> PostgreSQL X-3 쪽에서도 같은 로더 버그로 "일반 `CREATE INDEX`가 거의 안
> 막는다"는 **완전히 틀린** 결과가 나온 적이 있다(§X-5 참조) — 고친 뒤엔
> 실제로 97% 가 막힌다는 정반대 결론이 나왔다.

**④ replica lag 쓰로틀 — 대조군(정상 replica) vs 처치군(지연 replica)**

| | `--throttle-control-replicas` | 소요 | 완료 | 실제 쓰로틀(`State: throttled`) |
|---|---|---|---|---|
| 대조군 | replica1(지연 없음) | 270.1초 | 예 | 10줄 |
| 처치군 | replica2(지연 75초, `SOURCE_DELAY`) | 450.1초(타임아웃) | 아니오 | 449줄 |

같은 변경, 같은 배경 부하(2,400~2,500 writes/s), 같은 `--max-lag-millis=500` —
다른 건 replica lag뿐이다. 대조군은 270초 만에 끝났고 쓰로틀은 10줄뿐이었다.
처치군은 450초 타임아웃까지 쓰로틀 상태가 449번 찍히며 전혀 진행하지 못했다
(`Copy: 2000/9724489` 에서 끝까지 멈춰 있었다). 대조군이 없었으면 "처치군이
그냥 느린 것"과 "쓰로틀이 실제로 작동한 것"을 구분할 수 없었다 — 이 대비가
그 구분이다.

> ⚠️ **이 결과는 `FSYNC_MODE=fast`(실험 전용, §9 "mysql-osc 후속2" 참조)로
> 재구축해야만 재현됐다.** 기본(durable) 설정으로는 대조군(replica1, 지연
> 없음)조차 배경 부하 2,400/s는커녕 **126 writes/s 만으로도** replica apply
> 가 못 따라잡고 계속 쓰로틀됐다 — `SHOW REPLICA STATUS` 로 직접 보니
> 4개 워커 스레드가 전부 `waiting for handler commit` 에 멈춰 있었다(실측,
> 사용자 환경). `sync_binlog=1`/`innodb_flush_log_at_trx_commit=1` 가 gh-ost
> 백필 처리량을 묶는다는 건 §9 "후속2"에서 이미 찾았는데, **같은 메커니즘이
> replica 쪽 트랜잭션 적용(commit)에도 그대로 걸려서, 상급 하드웨어(5950X/
> 32스레드)에서도 정상 replica 가 가벼운 쓰기 부하만으로 쓰로틀되는** 걸 이번에
> 추가로 확인했다 — gh-ost 백필 처리량 문제인 줄 알았던 게 사실 더 넓게
> "fsync-per-commit 설정이 쓰기 경로 전체(백필+복제 적용)를 묶는다"는 문제였다.
> `FSYNC_MODE=fast` 로 바꾸자 배경 부하가 126→2,431/s 로 뛰었고, gh-ost
> 상태도 `throttled`→`migrating` 으로 바뀌며 깨끗하게 재현됐다.

### 결론

- **컬럼 추가/삭제라면 도구가 필요 없다.** `ALGORITHM=INSTANT`가 메타데이터만 바꿔
  70ms에 끝난다. gh-ost/pt-osc는 "타입을 바꾸는" 변경(INT→BIGINT, 문자셋 변경 등
  INSTANT·INPLACE가 거부되는 경우)에만 쓸 이유가 생긴다.
- **COPY는 전체 시간의 대부분(87%)을 막는다.** 1,000만 행에서 17.5초 중 15.2초가
  쓰기 차단 구간이었다 — 트래픽이 있는 테이블에서 "그냥 ALTER 돌리면 되지 않나"가
  왜 안 되는지의 숫자 증거다.
- **gh-ost의 비용은 전체 시간이 아니라 cutover 순간(~1.1~1.4초)이다.**
  청크를 키워 전체 소요를 10.5배(1,260.3초→120.0초)까지 줄일 수 있지만, 쓰기가
  실제로 막히는 구간은 청크 크기와 무관하게 ~1.1~1.4초로 고정된다 — "전체가 더
  빠르다"와 "차단이 더 짧다"는 다른 축이다. (이 수치는 측정 버그를 고친 뒤
  재확정한 값이다 — 처음 쟀던 6~12ms는 틀렸었다, 위 ③ 참조.)
- **replica lag 쓰로틀은 대조군 없이는 검증할 수 없고, 대조군과 같이 재면 명확하다.**
  지연 복제본 하나만으로 "느려진다"는 말할 수 있어도 "쓰로틀 때문"이라고는 말할 수
  없다 — 정상 복제본 대조군(270.1초, 쓰로틀 10줄)과 처치군(450.1초 타임아웃, 쓰로틀
  449줄)의 대비가 그 증거다.

### 환경을 만들며 겪은 함정(측정 전 전제 검증)

- MySQL 8.4는 `mysql_native_password` 인증 플러그인을 기본 비활성화한다 —
  `mysql-native-password=ON`을 명시해야 gh-ost/복제 계정이 쓸 수 있다.
- gh-ost는 `--throttle-control-replicas`가 가리키는 replica에 **직접** 접속해
  자신의 체인지로그 테이블(`_orders_ghc`)을 읽는다 — 이건 복제로 전파되는 데이터가
  아니라 그 replica 자신의 로컬 계정 문제다. primary에만 `ghost` 유저를 만들고
  복제가 그 CREATE USER를 따라잡기를 기대하면(binlog position을 그 이후로 잡으면)
  영원히 생기지 않는다. 각 replica에 직접 만들어야 한다.
- `timeout`으로 강제 종료된 gh-ost는 unix 소켓을 못 지운다 — 다음 실행이 같은
  경로로 바인드하다 즉사한다("bind: address already in use"). 매 실행 전에 지운다.
- Docker 컨테이너를 `docker rm -f`(볼륨 옵션 없이)로 치우면 익명 볼륨(데이터
  디렉터리)이 고아로 남는다 — 반복 재구성하다 디스크를 다 먹어 컨테이너 기동
  자체가 실패했다(실측: 46개 볼륨, 29GB). `-v`로 같이 지워야 한다.
- `docker run -v 호스트경로:컨테이너경로`는 **호스트 경로가 아직 없으면
  디렉터리로 자동 생성**한다. `.cnf` 파일을 `cat >`으로 쓰기 전에 어떤 이유로든
  `docker run`이 먼저 돈 적이 있으면, 다음 실행의 `cat > "$SC/my-primary.cnf"`가
  "Is a directory"로 막힌다(실측 보고) — 그러면 `mysql-native-password=ON`
  같은 커스텀 설정이 컨테이너에 전혀 안 들어가서 몇 단계 뒤의 복제 배선이
  "Plugin 'mysql_native_password' is not loaded"로 실패한다. 증상은 둘이지만
  원인은 하나다 — `.cnf` 경로를 매번 쓰기 전에 `rm -rf`로 지운다.
- **배경 로더가 UPDATE 한 건마다 새 연결을 만드는 구조였다.** 5900X/128GB/NVMe
  같은 상급 하드웨어에서도 chunk=100 백필이 샌드박스보다 9배 느리게(약 2시간)
  나와서 처음엔 `innodb_buffer_pool_size=512M` 하드코딩을 의심했으나(이건
  `INNODB_BUFFER_POOL` 환경변수로 조절 가능하게 고쳐 뒀다), `monitor.sh`로 직접
  재보니 히트율 100%·버퍼풀 10%만 사용 — 버퍼풀은 범인이 아니었다. 진짜 원인은
  로더가 매 UPDATE마다 새 MySQL 연결을 열고 닫던 구조였다 — 연결당 1회만 열어
  재사용하도록 고치자 처리량이 수십 배 뛰었다(위 표의 최종 수치가 그 결과다).
  **"설정값을 의심하기 전에 직접 모니터링 도구로 실측하라"**는 이 프로젝트
  전체의 방법론이 가장 비싸게 검증된 사례다.
- `profiled-run.sh`(여러 청크를 이어 돌리는 오케스트레이터)가 "먼저 돈 걸
  기다린다"는 로직에서 **gh-ost 바이너리 프로세스**만 감시했는데, 청크 사이사이
  (원복 COPY + 배경 부하 재확인) 구간에는 gh-ost 가 떠 있지 않아 "끝났다"고
  오판하고 자기 몫을 먼저 시작해 두 실행이 충돌했다 — `pgrep -f
  '[t]-online-ddl.sh'`로 오케스트레이터 스크립트 자체의 생존을 보도록 고쳤다.

재현: `scripts/mysql-osc/`. 안전망(`_docker-trap.inc`/`_exp-trap.inc`)은 중단 시
Docker 리소스와 gh-ost 잔여물을 치운다(`_abort-trap.inc`와 같은 사상 — 에러 없이
남는 오염이 제일 나쁘다).

### ⚠️ 사고 기록 — "멈춘 컨테이너 재사용" 수정이 10M행 데이터를 지웠다

setup-topology.sh 가 "이미 떠 있다"를 `docker ps -a`(꺼져 있는 것도 포함)로만
판정해서, 실제로 멈춰 있으면 바로 쿼리하다 "container ... is not running"으로
막히는 버그를 고치면서(`docker start` 후 재사용) **새 사고를 만들었다**: 10M행
InnoDB 가 멈췄다 재기동할 때 복구(redo log replay)가 느릴 수 있는데,
`wait_container_ready()` 가 그 대기 안에 응답을 못 받으면 `exit 1` 로 빠졌고,
그 실패를 `on_abort` 트랩이 "중단된 새 실행"으로 오판해 **이미 있던 10M행
데이터를 통째로 지웠다**(`docker rm -fv`, 볼륨까지). "느린 성공"과 "진짜
중단"을 구분하지 못한 게 원인이다 — 실측(사용자 보고): 재사용하려던 컨테이너
3개가 그대로 삭제되고 10M행을 처음부터 다시 적재해야 했다.

고친 것: (1) 재사용 경로에서 wait 가 실패하면 **trap 을 먼저 끈 뒤** 안내만
하고 나간다(데이터를 지우지 않는다) — mysql-osc/pg-osc/mysql-index/pg-index
4개 스크립트 전부. (2) `wait_container_ready()` 의 재시도 횟수를 20~30초에서
4분으로 늘렸다 — 재기동 시나리오에서는 "ready for connections" 가 (첫
초기화와 달리) 한 번만 찍히는 경우가 있어, 그걸 두 번 기다리는 첫 번째
루프가 이미 시간을 다 쓰고 넘어오는 구조적 문제도 같이 발견했다.

**교훈**: 자동 정리(trap cleanup)는 "이번에 내가 만든 걸 치운다"는 전제로
짠 것인데, "재사용하려던 기존 자원"의 실패 경로에 그대로 재사용하면
의도와 다르게 파괴적으로 작동한다 — 실패 처리 코드를 추가할 때는 그
실패가 "새로 만든 것의 실패"인지 "이미 있던 것에 접근하려다 실패"인지를
구분해야 한다. 후자는 절대 지우면 안 된다.

## X-3 | 무정지 스키마 변경, PostgreSQL 쪽 — 네이티브 vs 수동 expand-contract

X-2가 MySQL/gh-ost였다면, 같은 질문을 PostgreSQL에 던지면 그림이 달라진다. 먼저
**ADD COLUMN ... DEFAULT**는 PostgreSQL 11부터 이미 카탈로그만 바꾸는 즉시 연산이다
(MySQL의 `ALGORITHM=INSTANT`보다 더 먼저 생겼다). 반면 타입을 바꾸는
**ALTER COLUMN TYPE**이 테이블 재작성을 강제하면 `ACCESS EXCLUSIVE` 락이 걸리는데,
이건 MySQL의 COPY(쓰기만 막음)보다 더 나쁘다 — **읽기까지** 막는다. 그리고
PostgreSQL에는 **gh-ost에 대응하는 패키지 도구가 없다**. 그래서 실무(GitLab,
Shopify가 공개적으로 쓰는 패턴)에서 쓰는 방법은 수동 **expand-contract**:
섀도 컬럼 + `BEFORE INSERT OR UPDATE` 트리거로 이중 쓰기 + 배치 `UPDATE` 백필 +
원자적 `RENAME COLUMN` cutover. 이걸 손으로 짜서 X-2와 같은 틀(①②③④)로 재봤다.

```bash
./scripts/pg-osc/setup-topology.sh      # 1 primary + 2 replica(정상 1 / 지연 1), 지정 행수
./scripts/pg-osc/t-pg-ddl.sh            # 전부
ONLY=12 ./scripts/pg-osc/t-pg-ddl.sh    # ①②(INSTANT 대비, COPY형 타입변경)만
ONLY=3 ./scripts/pg-osc/t-pg-ddl.sh     # 수동 expand-contract 배치 스윕만
ONLY=4 ./scripts/pg-osc/t-pg-ddl.sh     # replica lag 쓰로틀 대조군/처치군만
```

### 실측 결과

**① ADD COLUMN DEFAULT — 도구가 필요 없다 (10,000,000행, 실제 하드웨어 측정)**

| | 소요 | 쓰기 로그 최대 공백 |
|---|---|---|
| `ADD COLUMN note VARCHAR(50) DEFAULT 'x'` | 35ms | 6ms |

PostgreSQL도 MySQL과 똑같이 카탈로그만 바꾸는 즉시 연산이다 — 행수와 무관하게
사실상 무정지(200,000행 샌드박스 측정에서도 87ms/6ms로 같은 자릿수였다).

**② ALTER COLUMN TYPE INT→BIGINT, 네이티브(재작성) — 쓰기만이 아니라 읽기도 막힌다
(10,000,000행, 실제 하드웨어 측정)**

| | 소요 | 쓰기 로그 최대 공백/전체 |
|---|---|---|
| `ALTER COLUMN cust_id TYPE BIGINT`(재작성) | 7.8초 | 7.6초(**98%**) |

MySQL의 COPY(1,000만행에서 17.5초/87%, X-2 참조)와 같은 자릿수의 결론이다 —
전체 재작성 시간 중 거의 전부가 차단 구간이다. 다만 PostgreSQL의 이 락은
`ACCESS EXCLUSIVE`라 MySQL의 COPY보다 성격이 더 나쁘다는 점은 여전하다 —
COPY는 읽기를 허용하지만 이건 읽기도 막는다.

**③ 수동 expand-contract — 배치 크기별 백필 처리량과 cutover 블로킹
(10,000,000행, 실제 하드웨어 측정)**

| 배치 | 소요(초) | cutover(ms) 연결 매번 새로 | cutover(ms) 연결 재사용 | 백필 행/초(추정) |
|---|---|---|---|---|
| 1,000 | 409.6→430.2 | 44 | **29** | 23,245 |
| 10,000 | 91.9→103.8 | 87 | **18** | 96,320 |

백필 처리량은 gh-ost(청크=10,000에서 83,316행/초, X-2 참조)와 비슷한 수준이다 —
PostgreSQL의 배치 UPDATE 자체 처리량은 뒤지지 않는다. cutover(`RENAME COLUMN`)
블로킹도 연결 재사용 수정(아래 참조) 뒤 18~29ms로 떨어졌다 — gh-ost의 cutover를
같은 로더 버그를 고친 뒤 재확정한 값(~1.1~1.4초, X-2 참조)과 비교하면
PostgreSQL의 수동 expand-contract 쪽이 오히려 **수십 배 더 짧다**(단, 두
cutover 메커니즘[`RENAME COLUMN` vs `RENAME TABLE`]과 엔진이 다르므로 직접
우열을 매기기보다는 "둘 다 전체 백필 시간이 아니라 짧은 원자적 전환 순간의
비용"이라는 공통점에 초점을 둬야 한다).

이 숫자 뒤에 중요한 반전이 있다. **처음 측정에서는 배치 크기와 무관하게
cutover가 항상 ~1,034ms로 고정돼 있었다** — gh-ost보다 100배 가까이 길었다.
원인을 찾는 과정에서 `lock_timeout`+재시도(gh-ost 전략을 그대로 이식)를
시도했으나 **29배 악화**(29,236ms)됐고, "배경 부하 연결 수" 가설도 LOADERS
1→4 테스트로 기각됐다. `pg_locks`/`pg_stat_activity`를 cutover 순간 직접
샘플링해서 찾은 진짜 원인은 **autovacuum**이었다 — 대량 백필이 쌓은 dead
tuple을 autovacuum이 `VACUUM ANALYZE`로 치우던 도중이었고, cutover의
`ACCESS EXCLUSIVE` 요청이 autovacuum이 쥔 `ShareUpdateExclusiveLock` 뒤에서
기다리고 있었다. PostgreSQL의 autovacuum은 자신이 다른 백엔드를 막고 있음을
감지하면 스스로 물러나는 로직이 있는데 그 체크 주기가 `deadlock_timeout`
(기본 정확히 1초)에 묶여 있어서, 매번 "1초 조금 넘는" 값에 수렴했던 것이다.
백필 동안 `autovacuum_enabled=false`로 꺼 두고 cutover 뒤 수동
`VACUUM ANALYZE`로 정리하자 위 표의 44~87ms로 떨어졌다(각각 23.5배/11.9배
개선). **대량 백필 뒤 바로 cutover할 계획이면 백필 동안 해당 테이블의
autovacuum을 꺼 두는 게 거의 필수**라는 게 이 실험 전체에서 가장 값진 결론
이다 — MySQL/gh-ost 쪽에는 이런 변수 자체가 없다(InnoDB는 MVCC 가비지 수거
방식이 다르다).

**④ replica lag 쓰로틀 — 대조군(정상 replica1) vs 처치군(지연 replica2)
(10,000,000행, 실제 하드웨어 측정, autovacuum 수정 반영 후)**

| | throttle-check 대상 | 소요 | 완료 | 실제 쓰로틀 발생 |
|---|---|---|---|---|
| 대조군 | replica1(지연 없음) | 169.8초 | 예 | 0줄 |
| 처치군 | replica2(지연 ~12분, `recovery_min_apply_delay`) | 450초(타임아웃) | 아니오 | 416줄 |

재현성도 확인했다 — 같은 조건으로 한 번 더 돌려도(대조군 168.5초/완료/0줄,
처치군 449.8초 타임아웃/미완료/832줄) 같은 대비가 그대로 나왔다. 쓰로틀
발생 줄 수 자체는 run마다 다를 수 있다(폴링 주기·타임아웃 끝자락의 타이밍에
좌우된다) — 중요한 건 "대조군 완료/쓰로틀 0" vs "처치군 미완료/쓰로틀 발생"
이라는 **대비의 방향**이 항상 같다는 것이다.

같은 변경, 같은 배경 부하, 같은 `max-lag=500ms` — 다른 건 쓰로틀이 지켜보는
replica의 지연 여부뿐이다. MySQL쪽 gh-ost(X-2 ④)와 패턴은 똑같지만, gh-ost는
`--throttle-control-replicas`/`--max-lag-millis`를 **내장 기능**으로 준다.
PostgreSQL에는 그런 게 없어서 `pg_stat_replication.replay_lag`를 직접 폴링하는
로직을 전부 손으로 짰다 — 그리고 그 손으로 짠 로직이 대조군/처치군 대비에서
정확히 설계한 대로 동작했다.

### 결론

- **컬럼 추가라면 MySQL과 마찬가지로 도구가 필요 없다.** PostgreSQL 11+는
  `ADD COLUMN ... DEFAULT`가 이미 카탈로그 전용 즉시 연산이다.
- **타입 변경(재작성)은 MySQL의 COPY보다 더 나쁘다** — 쓰기만이 아니라
  읽기까지 막는 `ACCESS EXCLUSIVE` 락이다.
- **PostgreSQL에는 gh-ost 대응 도구가 없다** — expand-contract(섀도 컬럼 +
  트리거 이중쓰기 + 배치 백필 + RENAME cutover)를 직접 구현해야 한다. 백필
  처리량과 cutover 블로킹 둘 다 gh-ost와 비슷하거나 더 나은 수준까지 낼 수
  있지만, 그건 "그냥 돌리면" 나오는 숫자가 아니다.
- **대량 백필 뒤의 cutover는 autovacuum을 반드시 고려해야 한다.** 꺼 두지
  않으면 `deadlock_timeout`(기본 1초) 근처까지 cutover가 블로킹된다 — 이건
  gh-ost를 쓰는 MySQL 환경에는 없는, PostgreSQL 고유의 함정이다.
- **replica lag 쓰로틀도 대조군 없이는 검증할 수 없다**(X-2와 동일한 교훈).
  PostgreSQL에서는 그 쓰로틀 자체를 직접 만들어야 한다는 점이 X-2와 다른 점이다.

### 환경을 만들며 겪은 함정(측정 전 전제 검증)

- `POSTGRES_HOST_AUTH_METHOD=trust`는 `host all all all trust`만 추가한다 —
  **`replication`은 별도 pg_hba.conf 항목**이라 "all"에 안 걸린다. 그래서
  `pg_basebackup`이 "no pg_hba.conf entry for replication connection"으로
  실패했다 — `host replication all all trust`를 따로 추가해야 한다.
- `pg_reload_conf()`를 아직 존재하지 않는 앱 DB(`pgosctest`)로 연결해서
  호출하면 연결 자체가 실패하고 그 에러가 조용히 버려져서 "reload가 아무
  효과도 없다"는 증상만 남는다 — `postgres` DB로 연결해 호출해야 한다.
- `psql -q`(quiet)는 "UPDATE 1" 같은 명령 태그 출력까지 지운다(MySQL
  `--batch`와 달리) — 배경 로더의 "완료 감지"가 이 출력을 그렙하는 설계라면
  `-q`를 빼야 한다.
- `recovery_min_apply_delay`가 MySQL `SOURCE_DELAY`에 정확히 대응하는
  replica 인위 지연 설정이다(PG12+, `pg_basebackup -R`이 쓰는
  `postgresql.auto.conf`에 추가).
- gh-ost의 cutover 전략(짧은 `lock_timeout` + 재시도)을 그대로 PostgreSQL에
  이식하면 **29배 악화**된다 — PostgreSQL의 락 대기열은 FIFO라, 짧게 실패하는
  시도마다 새로 도착하는 쓰기들이 그 뒤에 줄을 서서 누적 차단 시간이 오히려
  늘어난다. 두 메커니즘을 같은 전략으로 다루면 안 된다는 실측 증거다.

재현: `scripts/pg-osc/`.

### cutover 44~87ms가 gh-ost의 6~11ms보다 높은 잔차의 원인 — 락 대기가 아니라 "매번 새 연결"

도커가 없는 환경에서 로컬 PostgreSQL 16(2,000,000행)으로 재현해 분리 진단했다.
핵심 테스트: 배경 로더 4개를 계속 돌린 상태에서, **한 연결(psql 프로세스 하나) 안에서**
`BEGIN; LOCK TABLE orders IN ACCESS EXCLUSIVE MODE; ROLLBACK;` 을 5번 반복했다 —
연결을 새로 맺지 않고 락 대기만 쟀다:

```
Time: 0.843 ms / 0.612 ms / 0.798 ms / 0.808 ms / 0.929 ms
```

**배경 쓰기 부하가 있어도 ACCESS EXCLUSIVE 락 대기 자체는 1ms 미만이다.** 반면
`cutover_rename()`이 쓰는 방식(매 호출마다 새 `psql` 프로세스로 TCP 연결을
새로 맺고 그 안에서 BEGIN/RENAME/RENAME/COMMIT 실행)을 그대로 재현하면, 부하가
전혀 없어도 매번 **28~45ms**가 나왔다(부하를 4개로 올려도 비슷한 범위) — 그리고
순수 연결 비용만 잰 `SELECT 1;`(새 프로세스 매번) 도 똑같이 **29~42ms**였다.
즉 DDL 자체의 작업량(카탈로그 갱신+WAL)은 1ms도 안 되고, **관측된 cutover
시간의 거의 전부가 "매번 새 연결을 맺는 비용"**이었다.

이게 gh-ost와의 근본적인 차이다 — gh-ost는 백필 내내 **이미 열어 둔 MySQL
연결 하나를 cutover까지 그대로 들고 있다가** 그 연결 위에서 `RENAME TABLE`을
실행한다. 반면 이 랩의 `cutover_rename()`은 매 호출이 `psql`을 새로 띄워
TCP+비밀번호 인증을 처음부터 다시 한다. 실제 10M행 측정(44~87ms)이 이
2M행 로컬 재현(28~45ms)보다 조금 더 높은 건 도커 포트 포워딩 경유(브리지
네트워크 왕복)와 반복측정 없는 1회 샘플링의 잡음으로 설명되는 수준이다 —
자릿수 자체는 "연결 비용"으로 이미 다 설명된다.

**정리**: PostgreSQL의 수동 expand-contract cutover가 느려 보였던 건
PostgreSQL의 DDL이나 락 메커니즘이 무거워서가 아니다 — **이미 열려 있는
연결 위에서 실행하면 1ms 미만까지 떨어진다.** 이 랩이 매 호출마다 `psql`
프로세스를 새로 띄우는 단순한 구조를 쓴 탓이고, 실무에서 백필 스크립트가
cutover까지 같은 커넥션을 쥐고 있게 짜면 이 잔차는 사라진다. (이 진단은
gh-ost와의 비교가 아니라 **같은 연결 안에서 직접 잰 락 대기 시간**[0.6~0.9ms]
으로 독립적으로 확인한 것이다 — 아래에서 보듯 gh-ost와의 비교 자체는
나중에 다른 버그 때문에 틀린 것으로 드러났다.)

**실제로 고쳐서 확인했다**: `cutover_rename()` 옆에 연결 재사용 버전
(`cutover_rename_reuse()`)을 추가했다 — gh-ost처럼 백필이 끝나는 시점에
`psql`을 bash `coproc`로 미리 띄워 연결을 확정해 두고(연결 수립 자체가
측정 구간에 안 섞이도록 "ready" 핑으로 확인한 뒤에야 타이머를 시작한다),
그 위에서 `BEGIN; RENAME; RENAME; COMMIT;`을 실행한다(③ 섹션에 적용).
도커 미사용 로컬 PostgreSQL 16(2,000,000행, 배경 쓰기 4연결)으로 20회
반복 재서 확인: **19/20회가 4~9ms**로 떨어졌다(1회 447ms 이상치는 반복적인
ADD/DROP COLUMN이 시스템 카탈로그에 쌓은 부수 효과로 보이고, fd 누수는
없었다). 가설이 아니라 고쳐서 쟀을 때도 같은 결론이 나왔다 — "연결 비용"이
전부였다.

**실제 10,000,000행 도커 토폴로지에서도 확인됐다**(위 ③ 표): 배치=1,000
cutover 44ms→**29ms**, 배치=10,000 cutover 87ms→**18ms**. 로컬 재현(4~9ms)
보다는 여전히 조금 높지만(도커 포트 포워딩 왕복 + 10M행 규모의 카탈로그/
WAL 비용 차이로 설명 가능한 수준), "연결 비용이 잔차의 주범이었다"는
진단이 작은 샌드박스뿐 아니라 실제 운영 규모에서도 그대로 확인된 것이다.

> ⚠️ **정정(§X-5 준비 중 발견)**: 이 절 전체에서 "gh-ost의 cutover는
> 6~11ms"라고 비교 기준으로 삼았던 그 수치 자체가, mysql-osc 의 배경 로더가
> 가진 배치 숨김 버그 때문에 **완전히 틀린 값**이었다(X-2 참조) — 로더를
> 고쳐 10,000,000행에서 재확정한 gh-ost의 실제 cutover는 **~1.1~1.4초**다.
> 위에서 "PostgreSQL 연결 재사용 cutover(18~29ms)가 gh-ost와 같은 자릿수로
> 좁혀졌다"고 썼던 결론은 틀렸다 — 실제로는 PostgreSQL 쪽이 gh-ost보다
> 수십 배 더 짧다. 다만 **"연결 비용이 잔차의 원인이었다"는 진단 자체는
> gh-ost와의 비교와 무관하게, 같은 연결 안에서 직접 잰 락 대기 시간
> (0.6~0.9ms)으로 독립적으로 확인된 것이라 여전히 유효하다** — 틀렸던 건
> "무엇과 비교했는가"였지, "원인이 무엇인가"가 아니었다.

## X-4 | 책 밖의 주제 — verify-lab(면접 명제 51건 실행 검증)과 Kafka/Grafana 이식

`ruke79/problem-solving`(브랜치 `claude/gradle-8-14-migration-g00czw`)의 verify-core /
verify-labs 에서 다섯 분류(spring 7 · jpa 7 · concurrency 5 · jvm 7 · db 25, 총 51케이스)를
이 저장소로 이식했다. 케이스 1개 = 면접 질문 1개 = **"그 답변의 명제를 실행으로 재현할 수
있는가"**를 코드로 묻는 것이다. 모듈은 `:verify-core`(원본 프레임워크 그대로) /
`:verify-lab`(51케이스 + JDBC 결과 sink).

```bash
./gradlew :verify-lab:test     # 51케이스 실행, verify_result 테이블에 run_id 단위로 적재
```

**이 환경 실측**: PostgreSQL 16.13(프라이머리+스트리밍 레플리카)에서 **51건 전부
CONFIRMED**(REFUTED/INCONCLUSIVE/ERROR 0). 처음엔 DB-10(CDC)이 `wal_level=replica`
라 판정 불가였는데, `wal_level=logical`로 올려 CONFIRMED로 바꿨다 — 다만 logical은
UPDATE 당 WAL 을 약 80바이트 늘리므로(§T-8 쓰기 비용이 그만큼 달라진다) 이 랩의
측정 기준은 `replica`로 유지하고 DB-10 검증 때만 일시적으로 올린다. DB-24(복제 지연)도
`recovery_min_apply_delay=2s`로 관측 창을 인위적으로 열어야 CONFIRMED가 됐다 — 같은
호스트라 복제가 수 ms 안에 따라잡으면 "쓰기 직후 옛 값이 보인다"는 창 자체가 안 열린다.

**Spring Boot 4.2 이행 후 (Hibernate 7.4.15, 2026-12-03)**: JDK 21 과 JDK 25 에서 각각 **51건 전부
CONFIRMED**. 다만 그 사이에 **JPA-06 이 한 번 REFUTED 가 됐다.** 원래 명제는 "컬렉션 fetch join +
페이징은 SQL 에 limit 이 붙지 않고 전건을 읽어 메모리에서 자른다(HHH90003004, OOM 위험)" — Boot 3.3
(Hibernate 6) 에서는 맞았다. Hibernate 7.4 가 만든 SQL 은 이랬다:

```sql
select a1_0.id, b1_0.author_id, b1_0.id, b1_0.title, a1_0.name
from (select distinct a1_0.id, a1_0.name from author a1_0
      offset ? rows fetch first ? rows only) a1_0(id, name)
left join book b1_0 on a1_0.id = b1_0.author_id
```

루트 엔티티만 서브쿼리에서 잘라 DB 가 페이징하고, 컬렉션은 바깥 조인으로 온전히 채운다(작가 2명,
각 4권 — 잘리지 않음). `distinct` 를 빼도 같은 모양이다. 면접 답으로서 정확한 것은 "메모리에서
자른다"가 아니라 **"버전에 따라 다르다 — 6 까지는 메모리, 7 부터는 서브쿼리"** 이므로, 명제를 그렇게
고치고 실행 중인 Hibernate 메이저 버전으로 기대값을 고르게 했다. 버전과 무관하게 이식성 있는 답은
여전히 `@BatchSize`(JPA-05)다. 라이브러리를 올리면 **이미 검증한 명제도 다시 깨질 수 있다** — 이
랩을 버전 이행 때마다 다시 돌리는 이유다.

**verify-lab-kafka**: MSA 명제를 실물 브로커로 검증하는 8번째 모듈. Docker 데몬이 없어
Kafka 3.9.1 tarball의 KRaft 단일 노드를 자바 프로세스로 직접 띄웠다(`scripts/verify/
kafka-local.sh`). **7케이스 전부 CONFIRMED**(파티션 순서/컨슈머 랙/DLQ/Exactly-Once/
리밸런스/핫 파티션/스키마 호환성). 분류별 총 소요시간은 kafka 48.1초(케이스당 6.9초) vs
spring 86ms(12ms)로 **500배 이상** 차이 난다 — 실물 브로커로 검증한다는 것의 대가다.

**Grafana**: `verify_result` 테이블을 `docker/verify/compose.yaml`(PG+Grafana, 프로비저닝
자동)로 시각화했다. 패널은 전체 요약/케이스 상세/Kafka 3섹션 17개 + 분류 필터. 모든 패널
SQL을 DB에 직접 돌려 검증했고, Docker 데몬 없는 환경에서도 `mirror.gcr.io` 경유로 이미지를
받아 데몬 없이 rootfs 를 펴 실행, 렌더링 스크린샷까지 확인했다(`docs/img/
grafana-verification-lab.png`).

재현: `scripts/verify/`, `docker/verify/`. 이 주제는 2003년 튜닝 책과 직접 관련은 없지만,
"명제를 말로만 두지 않고 실행으로 검증한다"는 이 문서 전체의 방법론을 면접 지식 전반으로
넓힌 사례라서 PART 3에 같이 둔다.

## X-5 | 무정지 스키마 변경, 세 번째 축 — 온라인 인덱스 생성

X-2/X-3 은 "컬럼 타입을 바꾸는" 변경만 다뤘다. 실무에서 똑같이 흔한 두 번째
축은 **인덱스 추가**다. 두 엔진의 답이 갈린다:

- **MySQL(InnoDB, 5.6+)**: `ALGORITHM=INPLACE, LOCK=NONE` 이 인덱스 생성을
  **기본으로 온라인화**한다 — gh-ost 가 필요한 경우(컬럼 타입 변경처럼
  INSTANT/INPLACE 가 거부되는 변경)와 달리, 인덱스는 보통 네이티브 `ALTER`
  하나로 충분하다.
- **PostgreSQL**: 일반 `CREATE INDEX`는 `SHARE` 락으로 **쓰기를 전부 막는다**
  (읽기는 된다 — MySQL 의 옛 `ALGORITHM=COPY`보다는 낫지만 그래도 차단이다).
  무중단으로 하려면 `CREATE INDEX CONCURRENTLY`를 **명시적으로** 써야 한다
  (기본값이 아니다) — 그리고 이 옵션엔 공짜가 없다: 2-pass 라 전체 소요는
  더 길고, 빌드 중 죽으면 **INVALID 인덱스**가 남는 함정이 있다.

```bash
./scripts/mysql-index/setup.sh         # MySQL, 단일 컨테이너, 1,000만 행
./scripts/mysql-index/t-online-index.sh
./scripts/pg-index/setup.sh            # PostgreSQL, 단일 컨테이너, 1,000만 행
./scripts/pg-index/t-pg-index.sh
```

### ⚠️ 이 실험을 준비하며 발견한, 프로젝트 전체에 영향을 주는 버그

처음 PostgreSQL ①(일반 `CREATE INDEX`)의 블로킹을 쟀을 때 **2~115ms**(거의
안 막힘)로 나왔다 — 이상했다. `pg_locks` 를 직접 찍어보니 그 순간 UPDATE 들이
실제로는 `granted=f`(대기 중)로 수백 ms씩 막혀 있었다. 원인: X-2/X-3 이 써 온
배경 로더 구조("생성기 \| psql/mysql \| while read")는 **클라이언트가 입력을
처리 속도보다 빠르게 받으면, 아직 안 실행된 여러 statement 를 한 번에 서버로
보내고 결과도 전부 끝난 뒤에야 한꺼번에 뱉는다**는 걸 놓쳤다 — 그 사이 실제로
수백 ms 가 막혀 있어도 로그엔 거의 동시에 여러 줄이 찍혀서 공백이 사라진다.

고쳐서(매 statement 마다 결과를 실제로 읽어 확인한 뒤에야 다음 걸 보내는
coproc 기반 동기식 로더) 다시 쟀더니 **완전히 반대 결론**이 나왔다 —
일반 `CREATE INDEX`는 실제로 거의 전체 시간(97%)을 막는다. 이 버그는 X-2 의
gh-ost cutover 수치(6~12ms)에도 그대로 노출돼 있었다 — 고친 로더로
10,000,000행에서 재검증한 결과 실제로는 **~1.1~1.4초**(자릿수가 100~200배
다름)였다(X-2 참조, 재검증 완료). `scripts/mysql-osc/_loader-body.sh`,
`scripts/pg-osc/_loader-body.sh`, 그리고 이 X-5 의 두 `_loader-body.sh` 전부
이 수정이 반영된 버전이다 — **앞으로 이 종류의 배경 부하 로더를 새로 만들
때는 반드시 이 동기식 패턴을 쓴다.**

### 실측 결과 (로컬 소규모 재현, 512행 — 구조 검증용, 10,000,000행 실측은 아직 전)

**MySQL**

| | 소요 | 쓰기 로그 최대 공백 | 공백/전체 |
|---|---|---|---|
| `ADD INDEX ... ALGORITHM=INPLACE, LOCK=NONE` | 51ms | 8ms | 16% |
| `ADD INDEX ... ALGORITHM=COPY`(강제) | 64ms | 45ms | 70% |

**PostgreSQL**

| | 소요 | 쓰기 로그 최대 공백 | 공백/전체 |
|---|---|---|---|
| `CREATE INDEX`(일반) | 69ms | 6ms | 9% |
| `CREATE INDEX CONCURRENTLY` | 75ms | 10ms | 13% |

512행 규모라 COPY/일반 CREATE INDEX 의 블로킹 비율이 작게 나왔다(테이블
자체가 너무 작아 전체 재작성도 순식간이다) — 같은 틀로 10,000,000행에서
돌리면 X-2 의 MODIFY COPY(87%), X-3 의 ALTER TYPE(98%)과 비슷한 자릿수가
나올 것으로 예상한다(아직 실측 전). ③(INVALID 인덱스 데모)은 이 작은
규모에서는 빌드가 강제종료보다 먼저 끝나 버려 재현이 안 됐다 — 10,000,000행
규모에서 돌려야 빌드 도중에 제대로 끊을 수 있다.

### 다음 단계(미완료)

실제 도커 토폴로지에서 10,000,000행 규모로 ①②(MySQL), ①②③(PostgreSQL)을
전부 재측정해야 이 섹션이 X-2/X-3 급의 신뢰도를 갖는다. 명령어는 위 "사용법"
그대로다.

재현: `scripts/mysql-index/`, `scripts/pg-index/`.

## X-6 | 가상 스레드 pinning — JDK 21 vs JDK 25, JDBC 경로에서

설계·도구·전체 결과·판정은 [vthread-pinning-design.md](vthread-pinning-design.md), 원본 CSV 는
[results/x6-vthread/](results/x6-vthread/). 같은 jar(`--release 21`)를 JDK 만 바꿔 396칸을 쟀다
(캐리어 4, 풀 50, `pg_sleep` 10 ms → S = 10.21 ms, 30 초 × 3회, 반복 간 편차 대부분 ±0.2%).

| 가상 스레드, tasks=256 | JDK 21 | JDK 25 |
|---|---|---|
| 락 없음 | 4,887 ops/s | 4,881 |
| `synchronized` 안에서 커넥션 + 쿼리 | **392** (4 / S), **252개 작업이 30초간 한 번도 실행 안 됨** | 4,884 |
| 같은 것을 `ReentrantLock` 으로 | 4,889 | 4,881 |
| `synchronized` 안에서 **커넥션 대기만** | **0 — 교착** | 4,883 |
| 락 없음 + **pgjdbc 42.5.6** | **390**, 기아 252 | 4,885 |

- JDK 21 의 `synchronized` pin 은 처리량을 캐리어 수로 묶는 데 그치지 않고 **4개 작업만 돌리고 나머지를
  굶긴다.** 끝난 작업만 세는 p99 는 10.3 ms 로 멀쩡해 보인다 — 기아 작업 수를 따로 세지 않았으면 놓쳤다.
- `synchronized` 안에서 커넥션을 기다리면 **작업 수 > 풀 크기일 때 처리량이 정확히 0** 이 된다: 대기자 4개가
  캐리어 4개를 pin 하고, 커넥션을 쥔 쪽은 DB 응답이 와도 다시 마운트될 캐리어가 없어 반납하지 못한다
  (JFR: `ConcurrentBag.borrow` 에서 24건 × 평균 4.2 초, DB active 0).
- 앱 코드가 깨끗해도 **드라이버가 오래되면(pgjdbc 42.5.6) 똑같이 막힌다.** JDK 25 에서는 모든 경우 pinned 0.
- 사전 판정 기준 6개 중 H1·H2·H4·H5 CONFIRMED, H6 미측정, **H3 은 기준을 잘못 세웠다**("JDK 25 타임아웃 0"
  이 풀 대기 타임아웃을 고려하지 않음 — 현상 자체는 예측보다 강하게 확인). 기준 결함을 그대로 기록한다.
- JDK 와 무관하게 가상 스레드는 DB 처리량을 늘리지 않는다(상한 = 풀 / S). tasks=1024 에서 처리량은 플랫폼
  스레드와 같고, 대기가 **커넥션 풀로 옮겨 가** p99 3.6 초·타임아웃 5,857건(플랫폼: 959 ms·355건) —
  M-4 의 "풀을 키우면 더 오래 기다리게 한다"의 클라이언트 쪽 판본이다.
