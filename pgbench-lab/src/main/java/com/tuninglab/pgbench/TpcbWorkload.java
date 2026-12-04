package com.tuninglab.pgbench;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * pgbench の標準スクリプト(TPC-B 系)と同じトランザクションをマルチスレッドで実行する。
 *
 *   BEGIN;
 *   UPDATE pgbench_accounts SET abalance = abalance + :delta WHERE aid = :aid;
 *   SELECT abalance FROM pgbench_accounts WHERE aid = :aid;
 *   UPDATE pgbench_tellers  SET tbalance = tbalance + :delta WHERE tid = :tid;
 *   UPDATE pgbench_branches SET bbalance = bbalance + :delta WHERE bid = :bid;
 *   INSERT INTO pgbench_history (tid, bid, aid, delta, mtime) VALUES (...);
 *   COMMIT;
 *
 * チューニングの観察ポイント:
 *  - clients を増やすと branches(スケールあたり 1行) の UPDATE で row lock 競合が発生
 *  - synchronous_commit off/on による TPS の差 (WAL flush)
 *  - fillfactor と n_tup_hot_upd (HOT 更新の比率)
 */
public class TpcbWorkload {

    private static final Logger log = LoggerFactory.getLogger(TpcbWorkload.class);

    private final DataSource dataSource;
    private final int scale;
    /** null ならサーバのデフォルト値をそのまま使う。実験時だけセッションに設定する。 */
    private final Boolean syncCommit;

    public TpcbWorkload(DataSource dataSource, int scale) {
        this(dataSource, scale, null);
    }

    public TpcbWorkload(DataSource dataSource, int scale, Boolean syncCommit) {
        this.dataSource = dataSource;
        this.scale = scale;
        this.syncCommit = syncCommit;
    }

    public void run(int clients, int seconds) throws InterruptedException {
        AtomicBoolean stop = new AtomicBoolean(false);
        AtomicLong committed = new AtomicLong();
        AtomicLong errors = new AtomicLong();
        // **死んだワーカーを数える。** 以前は catch でログを出すだけだったので、ワーカーが半分死んでも
        // errors=0 で TPS がまともに出ていた。実測(32コア、clients=256): 56個が
        // "Connection is not available" で死んだのに errors=0、TPS=12,820 だった。
        AtomicLong died = new AtomicLong();
        List<Long> latenciesMicro = java.util.Collections.synchronizedList(new ArrayList<>());

        ExecutorService pool = Executors.newFixedThreadPool(clients);
        for (int c = 0; c < clients; c++) {
            pool.submit(() -> {
                try (Connection conn = dataSource.getConnection()) {
                    // セッション単位でのみ設定する — サーバ設定を変えないので再起動も原状復帰もない。
                    // (shared_buffers と違い、synchronous_commit はセッションで変えられる。)
                    if (syncCommit != null) {
                        try (var st = conn.createStatement()) {
                            st.execute("SET synchronous_commit = " + (syncCommit ? "on" : "off"));
                        }
                    }
                    conn.setAutoCommit(false);
                    while (!stop.get()) {
                        long start = System.nanoTime();
                        try {
                            transaction(conn);
                            conn.commit();
                            committed.incrementAndGet();
                            latenciesMicro.add((System.nanoTime() - start) / 1000);
                        } catch (SQLException e) {
                            conn.rollback();
                            errors.incrementAndGet();
                        }
                    }
                } catch (SQLException e) {
                    died.incrementAndGet();
                    // ワーカーごとに 1行ずつ出すと数百行が溢れて結果が埋もれる。最初の 1行だけ残す。
                    if (died.get() == 1) log.error("worker died: {}", e.getMessage());
                }
                return null;
            });
        }

        long t0 = System.currentTimeMillis();
        Thread.sleep(seconds * 1000L);
        stop.set(true);
        pool.shutdown();
        pool.awaitTermination(30, TimeUnit.SECONDS);
        double elapsed = (System.currentTimeMillis() - t0) / 1000.0;

        List<Long> lat = new ArrayList<>(latenciesMicro);
        lat.sort(Long::compareTo);
        log.info("========== TPC-B RESULT ==========");
        log.info("clients={}, duration={}s, scale={}, synchronous_commit={}", clients, seconds, scale,
                syncCommit == null ? "(サーバのデフォルト値)" : (syncCommit ? "on" : "off"));
        log.info("committed={}, errors={}, TPS={}", committed.get(), errors.get(),
                String.format("%.1f", committed.get() / elapsed));
        // 死んだワーカーがいれば **この行は測定ではない。** 生きていたワーカー数が途中で減ったので
        // 「clients=N のスループット」とは呼べず、そのまま表に入れると膝のように見える。
        if (died.get() > 0) {
            log.error("[無効] ワーカー {}/{} が途中で死んだ — 上の TPS は clients={} の測定ではない。",
                    died.get(), clients, clients);
            log.error("       死んだワーカーは errors に計上されない(コネクションを得られずトランザクションを開始すらできなかった)。");
            log.error("       原因はたいていコネクションプール/サーバの上限である: SHOW max_connections;");
        }
        if (!lat.isEmpty()) {
            log.info("latency avg={}ms p50={}ms p95={}ms p99={}ms max={}ms",
                    ms(lat.stream().mapToLong(Long::longValue).sum() / lat.size()),
                    ms(lat.get(lat.size() / 2)),
                    ms(lat.get((int) (lat.size() * 0.95))),
                    ms(lat.get((int) (lat.size() * 0.99))),
                    ms(lat.get(lat.size() - 1)));
        }
    }

    private void transaction(Connection conn) throws SQLException {
        ThreadLocalRandom rnd = ThreadLocalRandom.current();
        long aid = 1 + rnd.nextLong(scale * 100_000L);
        int tid = 1 + rnd.nextInt(scale * 10);
        int bid = 1 + rnd.nextInt(scale);
        int delta = rnd.nextInt(-5000, 5001);

        try (PreparedStatement ps = conn.prepareStatement(
                "UPDATE pgbench_accounts SET abalance = abalance + ? WHERE aid = ?")) {
            ps.setInt(1, delta);
            ps.setLong(2, aid);
            ps.executeUpdate();
        }
        try (PreparedStatement ps = conn.prepareStatement(
                "SELECT abalance FROM pgbench_accounts WHERE aid = ?")) {
            ps.setLong(1, aid);
            try (ResultSet rs = ps.executeQuery()) {
                rs.next();
            }
        }
        try (PreparedStatement ps = conn.prepareStatement(
                "UPDATE pgbench_tellers SET tbalance = tbalance + ? WHERE tid = ?")) {
            ps.setInt(1, delta);
            ps.setInt(2, tid);
            ps.executeUpdate();
        }
        try (PreparedStatement ps = conn.prepareStatement(
                "UPDATE pgbench_branches SET bbalance = bbalance + ? WHERE bid = ?")) {
            ps.setInt(1, delta);
            ps.setInt(2, bid);
            ps.executeUpdate();
        }
        try (PreparedStatement ps = conn.prepareStatement(
                "INSERT INTO pgbench_history (tid, bid, aid, delta, mtime) VALUES (?, ?, ?, ?, now())")) {
            ps.setInt(1, tid);
            ps.setInt(2, bid);
            ps.setLong(3, aid);
            ps.setInt(4, delta);
            ps.executeUpdate();
        }
    }

    private String ms(long micros) {
        return String.format("%.2f", micros / 1000.0);
    }
}
