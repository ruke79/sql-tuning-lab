#!/usr/bin/env bash
# scripts/mysql-osc 専用 — primary を数秒ごとに測ってリアルタイムに出す。
#
# なぜ必要か。gh-ost の進捗ログ(Copy/Applied/ETA)は**バックフィルがどこまで進んだか**は
# 見せるが**なぜ遅いか**は見せない。バッファプールが足りないのか(ヒット率が低い)、
# fsync がボトルネックなのか(毎秒の fsync 数が高い)、単に並行数が多いのか(Threads_running)
# は SHOW GLOBAL STATUS を区間ごとに測らないと見えない。このスクリプトはその区間値を出す。
#
# 使い方 — t-online-ddl.sh とは**別ターミナル**で:
#   ./scripts/mysql-osc/monitor.sh            # 2 秒間隔
#   INTERVAL=5 ./scripts/mysql-osc/monitor.sh # 5 秒間隔
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

INTERVAL="${INTERVAL:-2}"

# SHOW GLOBAL STATUS を一度にまとめて受け取り、必要なキーだけ抜き出す — クエリの往復を減らす。
snap() {
  P "SHOW GLOBAL STATUS WHERE Variable_name IN (
    'Innodb_buffer_pool_read_requests','Innodb_buffer_pool_reads',
    'Innodb_buffer_pool_pages_total','Innodb_buffer_pool_pages_free',
    'Innodb_buffer_pool_pages_dirty','Innodb_os_log_fsyncs',
    'Innodb_data_fsyncs','Threads_running','Com_commit','Innodb_rows_updated'
  );" 2>/dev/null
}

get() { echo "$1" | awk -v k="$2" '$1==k{print $2}'; }

printf "%-8s %7s %7s %8s %10s %8s %8s %6s %8s\n" \
  "時刻" "ヒット%" "バッファプール%" "dirty%" "fsync/s" "ログfsync/s" "commit/s" "活動" "UPDATE/s"
printf "%s\n" "--------------------------------------------------------------------------"

prev="$(snap)"
prev_t=$(date +%s%N)
while true; do
  sleep "$INTERVAL"
  cur="$(snap)"
  cur_t=$(date +%s%N)
  dt=$(awk -v a="$prev_t" -v b="$cur_t" 'BEGIN{print (b-a)/1000000000}')

  rr_p=$(get "$prev" Innodb_buffer_pool_read_requests); rr_c=$(get "$cur" Innodb_buffer_pool_read_requests)
  pr_p=$(get "$prev" Innodb_buffer_pool_reads);          pr_c=$(get "$cur" Innodb_buffer_pool_reads)
  fs_p=$(get "$prev" Innodb_data_fsyncs);                fs_c=$(get "$cur" Innodb_data_fsyncs)
  lfs_p=$(get "$prev" Innodb_os_log_fsyncs);             lfs_c=$(get "$cur" Innodb_os_log_fsyncs)
  cm_p=$(get "$prev" Com_commit);                        cm_c=$(get "$cur" Com_commit)
  upd_p=$(get "$prev" Innodb_rows_updated);              upd_c=$(get "$cur" Innodb_rows_updated)
  total=$(get "$cur" Innodb_buffer_pool_pages_total)
  free=$(get "$cur" Innodb_buffer_pool_pages_free)
  dirty=$(get "$cur" Innodb_buffer_pool_pages_dirty)
  running=$(get "$cur" Threads_running)

  # ヒット率 = 1 - (今区間の物理読み取り増分 / 今区間の論理読み取り増分)
  hit=$(awk -v rrp="$rr_p" -v rrc="$rr_c" -v prp="$pr_p" -v prc="$pr_c" \
    'BEGIN{ d=rrc-rrp; p=prc-prp; if(d>0) printf "%.1f", (1-p/d)*100; else print "?" }')
  bp_used=$(awk -v t="$total" -v f="$free" 'BEGIN{ if(t>0) printf "%.1f", (t-f)*100/t; else print "?" }')
  dirty_pct=$(awk -v t="$total" -v d="$dirty" 'BEGIN{ if(t>0) printf "%.1f", d*100/t; else print "?" }')
  fsync_s=$(awk -v a="$fs_p" -v b="$fs_c" -v dt="$dt" 'BEGIN{ if(dt>0) printf "%.0f", (b-a)/dt; else print "?" }')
  lfsync_s=$(awk -v a="$lfs_p" -v b="$lfs_c" -v dt="$dt" 'BEGIN{ if(dt>0) printf "%.0f", (b-a)/dt; else print "?" }')
  commit_s=$(awk -v a="$cm_p" -v b="$cm_c" -v dt="$dt" 'BEGIN{ if(dt>0) printf "%.0f", (b-a)/dt; else print "?" }')
  upd_s=$(awk -v a="$upd_p" -v b="$upd_c" -v dt="$dt" 'BEGIN{ if(dt>0) printf "%.0f", (b-a)/dt; else print "?" }')

  printf "%-8s %6s%% %6s%% %7s%% %10s %8s %8s %6s %8s\n" \
    "$(date +%H:%M:%S)" "$hit" "$bp_used" "$dirty_pct" "$fsync_s" "$lfsync_s" "$commit_s" "${running:-?}" "$upd_s"

  prev="$cur"; prev_t="$cur_t"
done
