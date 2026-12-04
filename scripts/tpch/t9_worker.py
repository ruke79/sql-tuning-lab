#!/usr/bin/env python3
"""§T-9 伝播ワーカー — ポーリング方式と LISTEN/NOTIFY 方式を同じコードで比較するためのクライアント。

なぜ Python か:
  plpgsql では通知を待てない。pg_sleep() は NOTIFY で起きないため、
  「通知が来るまでブロック」をサーバー内で表現する方法がない。そこでワーカーをクライアントに
  出しつつ、**両方式がまったく同じコード・同じ denorm_drain() を使うように**した。
  両者をそれぞれ plpgsql/Python で書くと、起こし方ではなく言語と往復コストを比較することになる。

依存関係: psycopg2  (pip install psycopg2-binary)

5つの起こし方
  poll     : キューが空なら固定間隔で眠ってから再確認する
  notify   : 通知が来るまでブロックする (即時起動)
  debounce : 通知が来ても**すぐには処理せず**、固定ウィンドウ(window)の間さらに溜めてから処理する
             → 書き込みが頻繁なとき、notify がトランザクションごとに起きてビジーポーリングに退化するのを防ぐ。
               代償はウィンドウ長分の遅延で、**閑散時は溜めるものがなく純損**である。
  adaptive : 固定ウィンドウの代わりに **drain 間の最小間隔**を保証する。待つ時間をその都度
             計算する — 直前の drain から既にそれだけ経っていれば 0 だけ待つ。
             · 閑散: 通知がまれで間隔が既に開いている → 待ち 0 → notify と同じ遅延
             · 繁忙: 連続して起きるので間隔が効く → 自動的に溜まって大きなバッチになる
             つまり1つの設定で両方の区間をまかなうのが目的である。設定値の意味は
             「毎秒の drain を最大 1000/M 回に制限する」である。
             **弱点**: 時間しか見ないので、キューに仕事が溜まっていても間隔を待つ — ペーシングがそのまま遅延になる。
  qdepth   : adaptive に**キュー深さ**のシグナルを加える。drain が残りの深さも一緒に返すので
             (追加の往復なし) それを見て判断する。
             · 残り深さ >= 閾値 → 待つ理由がない。既に溜まっているので**即座に**次のバッチ
             · 残り深さ <  閾値 → adaptive と同様に最小間隔を守る
             時間ベースのペーシングが「仕事が溜まっているのに待つ」ケースをなくすのが目的である。

使い方:
  ./t9_worker.py --mode poll     --sleep-ms 20        --batch 2000 --secs 30 --stats /tmp/w.txt
  ./t9_worker.py --mode notify                        --batch 2000 --secs 30 --stats /tmp/w.txt
  ./t9_worker.py --mode debounce --debounce-ms 20     --batch 2000 --secs 30 --stats /tmp/w.txt
  ./t9_worker.py --mode adaptive --min-interval-ms 20 --batch 2000 --secs 30 --stats /tmp/w.txt
  ./t9_worker.py --mode qdepth   --min-interval-ms 20 --depth-threshold 500 --batch 2000 --secs 30

--stats ファイルには「処理バッチ数 空ポーリング数 処理項目数」を1行で残す。
空ポーリング数 = キューが空なのに起きて無駄足を踏んだ回数 = 起こし方が浪費する往復。
"""
import argparse, select, signal, time, sys

try:
    import psycopg2, psycopg2.extensions
except ImportError:
    sys.stderr.write("psycopg2 が必要です: pip install psycopg2-binary\n")
    sys.exit(2)

ap = argparse.ArgumentParser()
ap.add_argument('--mode', choices=['poll', 'notify', 'debounce', 'adaptive', 'qdepth'], default='poll')
ap.add_argument('--sleep-ms', type=float, default=20.0)
ap.add_argument('--debounce-ms', type=float, default=20.0)
ap.add_argument('--min-interval-ms', type=float, default=20.0)
ap.add_argument('--depth-threshold', type=int, default=500)
ap.add_argument('--batch', type=int, default=2000)
ap.add_argument('--secs', type=float, default=30.0)
ap.add_argument('--host', default='localhost')
ap.add_argument('--port', default='5432')
ap.add_argument('--stats', default='')
a = ap.parse_args()

conn = psycopg2.connect(host=a.host, port=a.port, user='tuner', password='tuner', dbname='tpch')
# autocommit: バッチ1つがそのままトランザクション1つ (plpgsql ワーカーの COMMIT と同じ単位)。
conn.set_isolation_level(psycopg2.extensions.ISOLATION_LEVEL_AUTOCOMMIT)
cur = conn.cursor()
if a.mode in ('notify', 'debounce', 'adaptive', 'qdepth'):
    cur.execute("LISTEN denorm_q")

deadline = time.monotonic() + a.secs
batches = empty = applied = 0

def write_stats():
    if a.stats:
        with open(a.stats, 'w') as f:
            f.write("%d %d %d\n" % (batches, empty, applied))

# 呼び出し側は負荷が終わるとワーカーを kill する。そのときも統計を残さなければならない —
# さもないと「空ポーリング数」が常に 0 に見える(実際にそうなって気づいた)。
def on_term(_sig, _frm):
    write_stats()
    sys.exit(0)
signal.signal(signal.SIGTERM, on_term)
signal.signal(signal.SIGINT, on_term)

last_drain = 0.0    # 最後の drain 時刻 (adaptive/qdepth のペーシング基準)
depth = 0           # 直前の drain が知らせた残りキュー深さ (qdepth のシグナル)

while time.monotonic() < deadline:
    # adaptive: drain の間に最小間隔を置く。**待つ時間を計算する** —
    # 直前の drain から既に間隔分経っていれば一切待たない。
    # そのため閑散時は固定ウィンドウと違って遅延が付かず、繁忙時だけ溜める効果が出る。
    # qdepth: 既に溜まっていればペーシングを飛ばす。待ってさらに溜める理由がないからである。
    if a.mode in ('adaptive', 'qdepth') and last_drain \
       and not (a.mode == 'qdepth' and depth >= a.depth_threshold):
        wait = a.min_interval_ms / 1000.0 - (time.monotonic() - last_drain)
        remaining = deadline - time.monotonic()
        if wait > 0 and remaining > 0:
            time.sleep(min(wait, remaining))
            conn.poll()
            del conn.notifies[:]

    cur.execute("SELECT applied, depth FROM denorm_drain(%s)", (a.batch,))
    last_drain = time.monotonic()
    n, depth = cur.fetchone()
    if n:
        batches += 1
        applied += n
        continue
    depth = 0

    empty += 1
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        break

    if a.mode == 'poll':
        time.sleep(min(a.sleep_ms / 1000.0, remaining))
        continue

    # ── notify / debounce / adaptive: 通知を待つ ──
    # 通知を取りこぼさないよう順序が重要である。
    #   1) 既に到着してバッファにある通知を先に確認する。
    #   2) なければソケットで待つ。drain と select の間に到着した通知は
    #      ソケットバッファに残り、select がすぐ readable と報告するので失われない。
    # タイムアウトは起こす手段ではなく安全装置にすぎない — 通知は保存されないため
    # (ワーカーが死んでいる間に発行された通知は消える) 定期的にキューを直接確認する必要がある。
    conn.poll()
    got = bool(conn.notifies)
    if got:
        del conn.notifies[:]
    else:
        if select.select([conn], [], [], min(0.5, remaining))[0]:
            conn.poll()
            got = bool(conn.notifies)
            del conn.notifies[:]

    # debounce: 最初の通知を受けてもすぐには処理せず、ウィンドウの間さらに溜める。
    # notify はトランザクションごとに起きるため、書き込みが頻繁だと1件ずつ処理して往復だけが増える。
    # ウィンドウを置くと、その間にコミットされた変更が1バッチにまとまる。代償はウィンドウ長分の遅延。
    if a.mode == 'debounce' and got:
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(a.debounce_ms / 1000.0, remaining))
            conn.poll()
            del conn.notifies[:]

write_stats()
