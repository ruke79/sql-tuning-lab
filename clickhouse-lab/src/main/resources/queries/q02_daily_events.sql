-- 日別のイベント種別分布 (MV の元クエリ - mv_daily_repo_stats と時間を比較)
select toDate(created_at) as day, event_type, count() as cnt
from gharchive.github_events
group by day, event_type
order by day, cnt desc
