-- ベンチマークごとにデータベースを分ける
CREATE DATABASE IF NOT EXISTS tpch CHARACTER SET utf8mb4;
CREATE DATABASE IF NOT EXISTS tpcds CHARACTER SET utf8mb4;
CREATE DATABASE IF NOT EXISTS sysbench_lab CHARACTER SET utf8mb4;

GRANT ALL PRIVILEGES ON tpch.* TO 'tuner'@'%';
GRANT ALL PRIVILEGES ON tpcds.* TO 'tuner'@'%';
GRANT ALL PRIVILEGES ON sysbench_lab.* TO 'tuner'@'%';
-- performance_schema の参照権限 (ロック監視用)
GRANT SELECT, PROCESS ON *.* TO 'tuner'@'%';

-- 上の DB 限定権限では足りない。scripts/tpch|tpcds/mt-tenant-isolation-mysql.sh は
-- mt_n0..24 / mt_s1..12 という**新しいデータベース**とアカウント mt_app を作っては消す —
-- その権限が無いと準備段階で落ちる(実際にそれで詰まった)。実習用のローカルコンテナである。
GRANT ALL PRIVILEGES ON *.* TO 'tuner'@'%' WITH GRANT OPTION;
-- SET GLOBAL(§M-7 の redo・耐久性の調整)は動的権限なので ALL PRIVILEGES に含まれない。
GRANT SYSTEM_VARIABLES_ADMIN ON *.* TO 'tuner'@'%';

-- 注意: このファイルは**ボリュームが空の初回起動時にだけ**実行される。既に作られた mysqldata ボリュームには
-- 遡って適用されない — その場合は ./scripts/restore-lab.sh --mysql が同じことをする。
FLUSH PRIVILEGES;
