# §T-9 共通 — 中断(Ctrl-C)時に実習トリガーを片付けるセーフティネット。
#
# なぜ必要か。
#   §T-9 のスクリプトは本体の最後で自らトリガーを片付ける。ところがこれらのスクリプトは
#   SF=10 で数十分かかり、そのため**実際に途中で取り消される**。取り消すと本体
#   最後の後始末コードまで到達しないので、t_enq_* / t_sync_* トリガーが lineitem に残る。
#   残ったトリガーはエラーを出さない。ただ以後のすべての書き込みに黙って付いて、次の
#   実習の測定値を変える。次の人は自分が別のものを測っていることに気づかない。
#   エラーにならない汚染が一番たちが悪い。
#
# このファイルの使い方(この順序を守ること)。
#   1. sql() 定義の**後に** source する。トラップは sql() を使う。
#   2. 本体の後始末コードが終わる位置で LAB_DONE=1 を置く。
#      そうすれば正常終了時にトラップが同じ処理を二度しない。

LAB_DONE=0

# 両系統とも消す — どのスクリプトを中断したにせよ残りうるもの全部。
# lineitem 側はスクリプトごとに名前が t_sync_li / t_sync_line に分かれているので両方対象にする。
drop_lab_triggers() {
  sql "DROP TRIGGER IF EXISTS t_enq_cust  ON customer;
       DROP TRIGGER IF EXISTS t_enq_ord   ON orders;
       DROP TRIGGER IF EXISTS t_enq_line  ON lineitem;
       DROP TRIGGER IF EXISTS t_sync_cust ON customer;
       DROP TRIGGER IF EXISTS t_sync_ord  ON orders;
       DROP TRIGGER IF EXISTS t_sync_li   ON lineitem;
       DROP TRIGGER IF EXISTS t_sync_line ON lineitem;" >/dev/null 2>&1
}

lab_trigger_count() {
  # LIKE の _ は一文字のワイルドカード。名前をそのまま一致させるにはエスケープが要る。
  sql "SELECT count(*) FROM pg_trigger
        WHERE tgname LIKE 't\_enq\_%' OR tgname LIKE 't\_sync\_%'" 2>/dev/null
}

on_abort() {
  [ "${LAB_DONE:-0}" = "1" ] && return 0      # 正常終了 — 本体がすでに片付けた
  # トリガーを付ける**前に**終わった場合(前提条件を満たさない等)は何も言わない。
  # ここで "[中断] まずトリガーを片付ける" を出すと本当の中断理由を隠す —
  # 原因をぼかすメッセージこそ、この実習で繰り返された失敗だった。
  local n; n=$(lab_trigger_count)
  [ "${n:-0}" = "0" ] && return 0
  echo
  if [ "${KEEP:-0}" = "1" ]; then
    echo "  [中断] KEEP=1 なのでトリガーを残す。次の実習の前に自分で消すこと。"
    return 0
  fi
  echo "  [中断] まずトリガーを片付ける — 残すと lineitem のすべての書き込みに付いて次の実習を黙って汚染する。"
  drop_lab_triggers
  echo "         残った実習トリガー $(lab_trigger_count)   (0 であるべき)"
  echo "  ※ 派生テーブルと実験で入れた行はそのまま残る。元に戻すまでするなら"
  echo "     ./scripts/restore-lab.sh --check で残留物を確認すること。"
}

trap on_abort EXIT
