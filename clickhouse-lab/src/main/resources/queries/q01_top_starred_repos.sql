-- スター(WatchEvent)を多く獲得したリポジトリ Top 20
-- チューニングポイント: ORDER BY 先頭カラム(event_type)のフィルタ → granule pruning を観察
select repo_name, count() as stars
from gharchive.github_events
where event_type = 'WatchEvent'
group by repo_name
order by stars desc
limit 20
