# scripts/mysql-osc/t-online-ddl.sh 専用 — 実験中断時に**コンテナはそのまま残し**、
# その実行が残したものだけを片付ける。
#
# _docker-trap.inc とは役割が違う。あちらはトポロジー(コンテナ 3 個)自体を片付ける
# 用途で、こちらは「トポロジーは起動したまま繰り返し実行する」実験スクリプト用である。
# 毎回コンテナを落として上げると 10M 行の再ロードにまた時間を使う — そうはしない。
#
# 中断時に残るもの:
#   - 背景負荷/プローブのループ(バックグラウンドの bash プロセス) — 殺さないと次の実行と
#     競合しながら書き続ける。次の測定が「背景負荷が 2 倍」であることに誰も気づかない。
#   - gh-ost のゴースト/旧テーブル(_orders_gho, _orders_ghc, _orders_del) — 消さないと
#     次の gh-ost 実行が「テーブルが既にある」と止まるか、さらに悪いことに**エラーなしに**
#     古いゴーストテーブルを再利用する。
#   - /tmp/gh-ost.throttle — 残っていると次の実行が**永遠にスロットルされたまま**止まる
#     (このファイルの存在自体がスロットルのシグナルなので、中断してもエラーにならない)。

LAB_DONE=0
EXP_PIDS=""
GHOST_PID=""

exp_kill_bg() {
  [ -z "$EXP_PIDS" ] && return 0
  # start_load() は今ではローダーごとに setsid で別プロセスグループを作る —
  # `kill -- -$pid` でそのグループ全体(生成器+mysql+リーダー)を殺す。負の PID
  # 構文なので、通常の PID にそのまま kill してよいものと混ぜて使ってはいけない。
  for pid in $EXP_PIDS; do kill -- "-$pid" 2>/dev/null; done
  wait $EXP_PIDS 2>/dev/null
  EXP_PIDS=""
}

exp_cleanup() {
  exp_kill_bg
  # ⚠️ gh-ost はバックグラウンドで起動して進捗を中継している(ghost_run)。Ctrl-C を
  # 押すと gh-ost も同じプロセスグループなので SIGINT を直接受け、**自分自身で**
  # ゴースト/チェンジログテーブルを整理しながら終了しようとする。ここですぐ DROP を先に
  # 打つとその自己整理と競合し、gh-ost が "Table ... doesn't exist" を繰り返し
  # 出しながら汚く死ぬ(実測: Ctrl-C 直後に `_orders_ghc` を巡って競合し、
  # 同じエラーが 5 行連続で出た)。gh-ost が**自分で終える時間を先に**与える。
  if [ -n "$GHOST_PID" ] && kill -0 "$GHOST_PID" 2>/dev/null; then
    for i in $(seq 1 10); do
      kill -0 "$GHOST_PID" 2>/dev/null || break
      sleep 1
    done
    kill -0 "$GHOST_PID" 2>/dev/null && kill -9 "$GHOST_PID" 2>/dev/null
  fi
  P "DROP TABLE IF EXISTS osctest._orders_gho, osctest._orders_ghc, osctest._orders_del;" >/dev/null 2>&1
  rm -f /tmp/gh-ost.*.sock /tmp/gh-ost.throttle 2>/dev/null
}

ON_ABORT_RUNNING=0
on_abort() {
  [ "${LAB_DONE:-0}" = "1" ] && return 0
  # 再入防止 — シグナルが重なって入っても(例: 過去の kill 0 バグのようなもの) on_abort
  # が自分自身を再び呼ぶ連鎖を防ぐ。
  [ "${ON_ABORT_RUNNING:-0}" = "1" ] && return 0
  ON_ABORT_RUNNING=1
  echo
  echo "  [中断] 背景負荷/プローブを止め、gh-ost の残骸テーブル・スロットルファイルを片付ける。"
  echo "         (コンテナはそのまま残す — 消すなら ./teardown.sh)"
  exp_cleanup
  left=$(P "SELECT count(*) FROM information_schema.tables WHERE table_schema='osctest' AND table_name LIKE '\\_orders\\_%'" 2>/dev/null | tail -1)
  echo "         残っているゴースト/旧テーブル: ${left:-?}   (0 であるべき)"
}

trap on_abort EXIT INT TERM
