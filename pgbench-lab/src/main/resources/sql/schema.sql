-- pgbench (TPC-B 系) 銀行取引スキーマ - 公式 pgbench -i と同じ構造
-- fillfactor で HOT(Heap Only Tuple) 更新の余地を確保するところまで同じく再現

DROP TABLE IF EXISTS pgbench_history;
DROP TABLE IF EXISTS pgbench_accounts;
DROP TABLE IF EXISTS pgbench_tellers;
DROP TABLE IF EXISTS pgbench_branches;

CREATE TABLE pgbench_branches (
    bid      INTEGER NOT NULL PRIMARY KEY,
    bbalance INTEGER,
    filler   CHAR(88)
) WITH (fillfactor = 100);

CREATE TABLE pgbench_tellers (
    tid      INTEGER NOT NULL PRIMARY KEY,
    bid      INTEGER,
    tbalance INTEGER,
    filler   CHAR(84)
) WITH (fillfactor = 100);

CREATE TABLE pgbench_accounts (
    aid      BIGINT NOT NULL PRIMARY KEY,
    bid      INTEGER,
    abalance INTEGER,
    filler   CHAR(84)
) WITH (fillfactor = 100);

CREATE TABLE pgbench_history (
    tid    INTEGER,
    bid    INTEGER,
    aid    BIGINT,
    delta  INTEGER,
    mtime  TIMESTAMP,
    filler CHAR(22)
);
