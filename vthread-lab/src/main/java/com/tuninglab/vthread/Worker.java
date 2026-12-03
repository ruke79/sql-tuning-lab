package com.tuninglab.vthread;

import org.HdrHistogram.Histogram;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.SQLTransientConnectionException;
import java.util.concurrent.locks.ReentrantLock;

/**
 * 작업 1개 = 커넥션 획득 → SELECT pg_sleep(s) → 반납 을 멈출 때까지 반복.
 *
 * <p>지연은 <b>워커 전용 Histogram</b> 에 기록한다(락 없음, 단일 작성자). 처음에는 공유
 * HdrHistogram {@code Recorder} 를 썼는데, 그 내부 ReentrantLock 을 기다리며 언마운트된 워커가
 * pin 된 캐리어 때문에 다시 마운트되지 못해 <b>측정 도구가 실험 대상의 기아에 말려들었다</b>
 * (JDK 21 · sync-io · 256 tasks 에서 측정 종료가 영원히 안 됨). 측정 경로에는 어떤 블로킹도 두지 않는다.
 * 합산은 워커가 모두 끝난 뒤(awaitTermination 이후 = happens-before) 메인 스레드가 한다.
 */
final class Worker implements Runnable {

    private final DataSource ds;
    private final Mode mode;
    private final double sleepSeconds;
    private final RunControl ctl;
    private final Histogram histogram = new Histogram(3);
    /** 측정 창 동안 끝낸 작업 수 — 0 이면 이 워커는 캐리어를 한 번도 못 받은 것(기아). */
    private long measuredOps;

    // 작업마다 따로 — 경합 없음 (Mode 주석 참고)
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
                // Hikari connectionTimeout — H3 의 정체가 여기로 드러난다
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
