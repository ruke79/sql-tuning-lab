# scripts/pg-index 共通 — 実験中断時にローダー/インデックスの残骸を片付ける安全網。
EXP_PIDS=""
exp_kill_bg() {
  [ -z "${EXP_PIDS:-}" ] && return 0
  for pid in $EXP_PIDS; do kill -- "-$pid" 2>/dev/null; done
  wait $EXP_PIDS 2>/dev/null
  EXP_PIDS=""
}

exp_cleanup() {
  exp_kill_bg
  # ③ で CONCURRENTLY ビルドを途中で殺すと INVALID インデックスが残る — それは
  # 必ず DROP INDEX CONCURRENTLY でしか消せない(普通の DROP INDEX でも
  # 消せるが、その場合また ACCESS EXCLUSIVE を取る。ここではそれに構わず
  # そのまま消す — 実験間の後片付けに過ぎない)。
  P "DROP INDEX IF EXISTS idx_amount;" >/dev/null 2>&1
}

ON_ABORT_RUNNING=0
on_abort() {
  [ "$ON_ABORT_RUNNING" = "1" ] && return 0
  ON_ABORT_RUNNING=1
  exp_cleanup
}
trap on_abort EXIT INT TERM
