# scripts/pg-osc/t-pg-ddl.sh 専用 — 実験中断時に**コンテナはそのまま残し**、
# その実行が残したものだけを片付ける。
#
# _docker-trap.inc とは役割が違う。あちらはトポロジー(コンテナ 3 個)自体を片付ける
# 用途で、こちらは「トポロジーは起動したまま繰り返し実行する」実験スクリプト用である。
# 毎回コンテナを落として上げると 10M 行の再ロードにまた時間を使う — そうはしない。
#
# 中断時に残るもの:
#   - 背景負荷ループ(バックグラウンドの bash プロセス) — 殺さないと次の実行と競合しながら
#     書き続ける。次の測定が「背景負荷が 2 倍」であることに誰も気づかない。
#   - 手動 expand-contract が残したシャドーカラム(cust_id_new)と同期トリガー —
#     消さないと次の実行が「カラムが既にある」と止まるか、トリガーが生き残って
#     cust_id を変える測定(②)にこっそり干渉する。

LAB_DONE=0
EXP_PIDS=""

exp_kill_bg() {
  [ -z "$EXP_PIDS" ] && return 0
  # start_load() はローダーごとに setsid で別プロセスグループを作る(§9 の
  # MySQL 版と同じ設計、同じ理由) — `kill -- -$pid` でそのグループ全体(生成器+
  # psql+リーダー)を殺す。
  for pid in $EXP_PIDS; do kill -- "-$pid" 2>/dev/null; done
  wait $EXP_PIDS 2>/dev/null
  EXP_PIDS=""
}

exp_cleanup() {
  exp_kill_bg
  PSQL_P -c "DROP TRIGGER IF EXISTS cust_id_sync ON orders;" >/dev/null 2>&1
  PSQL_P -c "DROP FUNCTION IF EXISTS cust_id_sync_fn();" >/dev/null 2>&1
  PSQL_P -c "ALTER TABLE orders DROP COLUMN IF EXISTS cust_id_new, DROP COLUMN IF EXISTS cust_id_old;" >/dev/null 2>&1
}

ON_ABORT_RUNNING=0
on_abort() {
  [ "${LAB_DONE:-0}" = "1" ] && return 0
  [ "${ON_ABORT_RUNNING:-0}" = "1" ] && return 0
  ON_ABORT_RUNNING=1
  echo
  echo "  [中断] 背景負荷を止め、シャドーカラム/トリガーの残骸を片付ける。"
  echo "         (コンテナはそのまま残す — 消すなら ./teardown.sh)"
  exp_cleanup
  left=$(PSQL_P -c "SELECT count(*) FROM information_schema.columns WHERE table_name='orders' AND column_name IN ('cust_id_new','cust_id_old');" 2>/dev/null)
  echo "         残っているシャドーカラム: ${left:-?}   (0 であるべき)"
}

trap on_abort EXIT INT TERM
