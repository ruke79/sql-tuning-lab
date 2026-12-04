-- MV 事前集計の照会 (materialized-view.sql 適用後に使用可能)
-- q02_daily_events の元クエリと実行時間を比較する
select day, event_type, sum(cnt) as cnt
from gharchive.daily_repo_stats
group by day, event_type
order by day, cnt desc
