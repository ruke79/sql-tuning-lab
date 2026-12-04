-- Q6: Forecasting Revenue Change (単一テーブルの範囲スキャン)
-- チューニングポイント: l_shipdate インデックス vs Seq Scan の損益分岐、BRIN インデックス実験に適する
select
    sum(l_extendedprice * l_discount) as revenue
from lineitem
where l_shipdate >= date '1994-01-01'
  and l_shipdate < date '1994-01-01' + interval '1' year
  and l_discount between 0.05 and 0.07
  and l_quantity < 24
