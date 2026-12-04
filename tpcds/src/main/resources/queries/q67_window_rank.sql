-- TPC-DS Q67 系(簡略化): ウィンドウ関数 rank()
-- チューニングポイント: 集計 + ウィンドウ関数のソートコスト、work_mem/sort_buffer の影響
select *
from (
    select
        i_category,
        i_brand,
        d_year,
        d_moy,
        sum(ss_sales_price) sumsales,
        rank() over (partition by i_category
                     order by sum(ss_sales_price) desc) rk
    from store_sales, date_dim, item
    where ss_sold_date_sk = d_date_sk
      and ss_item_sk = i_item_sk
      and d_year = 2001
    group by i_category, i_brand, d_year, d_moy
) ranked
where rk <= 10
order by i_category, rk
