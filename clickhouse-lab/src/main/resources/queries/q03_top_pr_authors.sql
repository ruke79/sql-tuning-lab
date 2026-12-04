-- PR を最も多く作成したユーザー Top 20
-- チューニングポイント: event_type フィルタ + actor_login 集計 (非ソートカラムの集計コスト)
select actor_login, count() as prs
from gharchive.github_events
where event_type = 'PullRequestEvent' and action = 'opened'
group by actor_login
order by prs desc
limit 20
