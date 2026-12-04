-- TPC-H インデックスセット - PostgreSQL
-- 演習手順の提案:
--   1) インデックスなしで run --explain により Seq Scan / Hash Join の計画を確認
--   2) 本スクリプト適用後に同じクエリを再実行 → Index Scan / Merge Join への変化を観察
--   3) 個別のインデックスを DROP しながら、どのクエリが影響を受けるか確認

-- **再実行しても大丈夫にする。** PostgreSQL には ADD PRIMARY KEY IF NOT EXISTS がないため、
-- 以前はすでにインデックスがある DB に index を実行すると最初の文ですぐ死んでいた:
--   ERROR: multiple primary keys for table "region" are not allowed
-- ところが restore-lab.sh は「行はあるがインデックスが足りない」状態を直すためにまさにこのコマンドを
-- 呼ぶ — 一部だけある状態では復旧がまるごと失敗していた。そのため、あればスキップする。
DO $$ DECLARE t text; c text;
BEGIN
  FOR t, c IN VALUES
      ('region','r_regionkey'), ('nation','n_nationkey'), ('supplier','s_suppkey'),
      ('customer','c_custkey'), ('part','p_partkey'), ('partsupp','ps_partkey, ps_suppkey'),
      ('orders','o_orderkey'), ('lineitem','l_orderkey, l_linenumber')
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conrelid = t::regclass AND contype = 'p') THEN
      EXECUTE format('ALTER TABLE %I ADD PRIMARY KEY (%s)', t, c);
    END IF;
  END LOOP;
END $$;

-- 結合キーの補助インデックス
CREATE INDEX IF NOT EXISTS idx_nation_regionkey    ON nation (n_regionkey);
CREATE INDEX IF NOT EXISTS idx_supplier_nationkey  ON supplier (s_nationkey);
CREATE INDEX IF NOT EXISTS idx_customer_nationkey  ON customer (c_nationkey);
CREATE INDEX IF NOT EXISTS idx_partsupp_suppkey    ON partsupp (ps_suppkey);
CREATE INDEX IF NOT EXISTS idx_orders_custkey      ON orders (o_custkey);
CREATE INDEX IF NOT EXISTS idx_lineitem_partkey    ON lineitem (l_partkey, l_suppkey);
CREATE INDEX IF NOT EXISTS idx_lineitem_suppkey    ON lineitem (l_suppkey);

-- 範囲検索インデックス (Q1, Q3, Q5, Q6 の日付フィルタ)
CREATE INDEX IF NOT EXISTS idx_orders_orderdate    ON orders (o_orderdate);
CREATE INDEX IF NOT EXISTS idx_lineitem_shipdate   ON lineitem (l_shipdate);

-- 統計更新
ANALYZE;
