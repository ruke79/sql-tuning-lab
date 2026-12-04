-- 特定リポジトリの時間帯別アクティビティ (repo_name フィルタ: ORDER BY の 2番目のカラム)
-- チューニングポイント: github_events と github_events_by_time の各テーブルで実行して比較
select toStartOfHour(created_at) as hour, event_type, count() as cnt
from gharchive.github_events
where repo_name in (
    select repo_name from gharchive.github_events
    where event_type = 'WatchEvent'
    group by repo_name order by count() desc limit 1
)
group by hour, event_type
order by hour
