-- TPC-DS インデックスセット - PostgreSQL
-- Star Join チューニングの核心: ファクトテーブル(store_sales)の各ディメンション FK インデックス

-- 再実行しても大丈夫にする — PostgreSQL には ADD PRIMARY KEY IF NOT EXISTS がない。
-- (tpch 版と同じ理由である。restore-lab.sh が「インデックスが足りない」状態を直すために呼ぶが、
--  一部だけある状態で最初の文が死ぬと復旧がまるごと失敗する。)
DO $$ DECLARE t text; c text;
BEGIN
  FOR t, c IN VALUES
      ('date_dim','d_date_sk'), ('item','i_item_sk'), ('store','s_store_sk'),
      ('customer_address','ca_address_sk'), ('customer_demographics','cd_demo_sk'),
      ('household_demographics','hd_demo_sk'), ('customer','c_customer_sk'),
      ('promotion','p_promo_sk'), ('store_sales','ss_item_sk, ss_ticket_number')
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conrelid = t::regclass AND contype = 'p') THEN
      EXECUTE format('ALTER TABLE %I ADD PRIMARY KEY (%s)', t, c);
    END IF;
  END LOOP;
END $$;

-- ファクトテーブルの FK インデックス
CREATE INDEX IF NOT EXISTS idx_ss_sold_date ON store_sales (ss_sold_date_sk);
CREATE INDEX IF NOT EXISTS idx_ss_customer  ON store_sales (ss_customer_sk);
CREATE INDEX IF NOT EXISTS idx_ss_cdemo     ON store_sales (ss_cdemo_sk);
CREATE INDEX IF NOT EXISTS idx_ss_store     ON store_sales (ss_store_sk);
CREATE INDEX IF NOT EXISTS idx_ss_promo     ON store_sales (ss_promo_sk);

-- ディメンションフィルタ用インデックス
CREATE INDEX IF NOT EXISTS idx_dd_year_moy  ON date_dim (d_year, d_moy);
CREATE INDEX IF NOT EXISTS idx_item_manufact ON item (i_manufact_id);
CREATE INDEX IF NOT EXISTS idx_item_manager  ON item (i_manager_id);
CREATE INDEX IF NOT EXISTS idx_cust_addr     ON customer (c_current_addr_sk);

ANALYZE;
