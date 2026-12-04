package com.tuninglab.vthread;

import org.HdrHistogram.Histogram;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.SQLTransientConnectionException;
import java.util.concurrent.locks.ReentrantLock;

/**
 * 作業 1つ = コネクション取得 → SELECT pg_sleep(s) → 返却 を止めるまで繰り返す。
 *
 * <p>遅延は<b>ワーカー専用の Histogram</b> に記録する(ロックなし、単一書き込み者)。当初は共有の
 * HdrHistogram {@code Recorder} を使っていたが、その内部の ReentrantLock を待ってアンマウントされたワーカーが
 * pin されたキャリアのせいで再マウントできず、<b>測定ツールが実験対象の飢餓に巻き込まれた</b>
 * (JDK 21 · sync-io · 256 tasks で測定が永遠に終わらない)。測定経路にはいかなるブロッキングも置かない。
 * 合算はワーカーが全部終わった後(awaitTermination 以降 = happens-before)にメインスレッドが行う。
 */
final class Worker implements Runnable {

    private final DataSource ds;
    private final Mode mode;
    private final double sleepSeconds;
    private final RunControl ctl;
    private final Histogram histogram = new Histogram(3);
    /** 測定ウィンドウの間に終えた作業数 — 0 ならこのワーカーは一度もキャリアを得られなかった(飢餓)。 */
    private long measuredOps;

    // 作業ごとに別々 — 競合なし (Mode のコメント参照)
    private final Object monitor = new Object();
    private final ReentrantLock lock = new ReentrantLock();

    Worker(DataSource ds, Mode mode, double sleepSeconds, RunControl ctl) {
        this.ds = ds;
        this.mode = mode;
        this.sleepSeconds = sleepSeconds;
        this.ctl = ctl;
    }

    @Override
    public void run() {
        while (!ctl.stopped()) {
            long t0 = System.nanoTime();
            try {
                once();
                if (ctl.measuring()) {
                    histogram.recordValue(System.nanoTime() - t0);
                    measuredOps++;
                }
            } catch (SQLTransientConnectionException e) {
                // Hikari connectionTimeout — H3 の正体がここで現れる
                if (ctl.measuring()) ctl.timeouts.increment();
            } catch (SQLException | RuntimeException e) {
                if (ctl.measuring()) ctl.otherErrors.increment();
                ctl.lastError = e.toString();
            }
        }
    }

    Histogram histogram() {
        return histogram;
    }

    long measuredOps() {
        return measuredOps;
    }

    private void once() throws SQLException {
        switch (mode) {
            case NONE -> acquireAndQuery();
            case SYNC_IO -> {
                synchronized (monitor) {
                    acquireAndQuery();
                }
            }
            case LOCK_IO -> {
                lock.lock();
                try {
                    acquireAndQuery();
                } finally {
                    lock.unlock();
                }
            }
            case SYNC_ACQUIRE -> {
                Connection c;
                synchronized (monitor) {
                    c = ds.getConnection();
                }
                try (c) {
                    query(c);
                }
            }
        }
    }

    private void acquireAndQuery() throws SQLException {
        try (Connection c = ds.getConnection()) {
            query(c);
        }
    }

    private void query(Connection c) throws SQLException {
        try (PreparedStatement ps = c.prepareStatement("SELECT pg_sleep(?)")) {
            ps.setDouble(1, sleepSeconds);
            ps.execute();
        }
    }
}
