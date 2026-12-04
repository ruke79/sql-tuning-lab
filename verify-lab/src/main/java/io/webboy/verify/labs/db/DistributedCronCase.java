package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import javax.sql.DataSource;
import java.sql.Connection;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Q148 — ノード 3 台が同時刻に目覚める分散 Cron。
 *
 * <p>ロックがなければ 3 回実行される。ロックがあれば 1 回だけ実行される。しかし<b>ロックを取ったノードが
 * 死ぬと</b>、TTL が切れるまで誰も実行できないか、TTL 切れの後に遅れて目覚めたノードと重なりうる —
 * だからジョブ自体の冪等性が最後の保険だ。
 */
@Component
public class DistributedCronCase extends VerificationCase {

    private static final int NODES = 3;

    private final DataSource dataSource;
    private final JdbcTemplate jdbc;

    public DistributedCronCase(DataSource dataSource, JdbcTemplate jdbc) {
        this.dataSource = dataSource;
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-23";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "複数ノードに同じバッチがデプロイされているとき、重複実行をどう防ぎますか?";
    }

    @Override
    public String claim() {
        return "ノードごとに Cron を設定すると同時刻に全部実行される。アトミックにロックを先取りすれば 1 つだけ実行されるが、ロックを取ったノードが死ぬと TTL 切れまで誰も実行できないので、実行履歴の監視とジョブの冪等性が併せて必要だ";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        int withoutLock = fireAll(false);
        int withLock = fireAll(true);
        String afterCrash = crashScenario();

        evidence.fact("ノード数", NODES);
        evidence.fact("[ロックなし] 実際の実行回数", withoutLock);
        evidence.fact("[ロックあり] 実際の実行回数", withLock);
        evidence.fact("[ロック保持ノードが死んだ場合] 次のノードが実行できるか", afterCrash);

        evidence.expectEquals("ロックがなければノード数だけ重複実行される", NODES, withoutLock);
        evidence.expectEquals("ロックを先取りすればちょうど 1 ノードだけが実行する", 1, withLock);
        evidence.expectEquals("ロックを取ったノードが死ぬと、TTL が切れるまで誰も実行できない",
                "TTL 切れ前: 実行不可 / 切れた後: 実行可能", afterCrash);

        jdbc.execute("DROP TABLE IF EXISTS cron_lock");
        jdbc.execute("DROP TABLE IF EXISTS cron_runs");

        evidence.note("Redis SETNX でも DB のユニーク制約でも原理は同じだ — 「アトミックに先取りし、取れなければ何もしない」。取得後に挿入(check-then-act)は、DB-12 で見たように並行時に漏れる。");
        evidence.note("TTL はジョブの想定実行時間より少し長めに取る。短すぎると実行中のジョブのロックが外れて 2 台目のノードが割り込み(そのとき必要なのが DB-16 のフェンシングトークン)、長すぎると死んだときの空白が長くなる。");
        evidence.note("ロックだけでは「実行されたか」を保証できない。最後の正常完了時刻を別に記録し、「想定周期を過ぎたのに完了記録がない」をアラートで捉えて初めて、静かな未実行に気づける。");
        evidence.note("Kubernetes CronJob も完全な排他実行は保証しない(Pod の起動が重なりうる)。だからジョブ自体を冪等にすることが最後の保険だ。");
    }

    /** ノード N 台が同時に目覚める。 */
    private int fireAll(boolean useLock) throws Exception {
        jdbc.execute("DROP TABLE IF EXISTS cron_lock");
        jdbc.execute("DROP TABLE IF EXISTS cron_runs");
        jdbc.execute("CREATE TABLE cron_lock (job text PRIMARY KEY, locked_by text, expires_at timestamptz)");
        jdbc.execute("CREATE TABLE cron_runs (id serial PRIMARY KEY, node text, ran_at timestamptz DEFAULT now())");

        AtomicInteger executed = new AtomicInteger();
        ExecutorService executor = Executors.newFixedThreadPool(NODES);
        CountDownLatch start = new CountDownLatch(1);
        CountDownLatch done = new CountDownLatch(NODES);
        try {
            for (int i = 0; i < NODES; i++) {
                String node = "node-" + i;
                executor.submit(() -> {
                    try (Connection connection = dataSource.getConnection()) {
                        start.await();
                        if (!useLock || acquire(connection, node, 30)) {
                            try (var ps = connection.prepareStatement("INSERT INTO cron_runs (node) VALUES (?)")) {
                                ps.setString(1, node);
                                ps.executeUpdate();
                            }
                            executed.incrementAndGet();
                        }
                    } catch (Exception ignored) {
                        // ロック取得の失敗は正常な流れだ
                    } finally {
                        done.countDown();
                    }
                });
            }
            start.countDown();
            done.await(20, TimeUnit.SECONDS);
        } finally {
            executor.shutdownNow();
        }
        return executed.get();
    }

    /** ロックを取ったノードが死んだ後、TTL 切れの前後で次のノードが実行できるか。 */
    private String crashScenario() throws Exception {
        jdbc.execute("DROP TABLE IF EXISTS cron_lock");
        jdbc.execute("CREATE TABLE cron_lock (job text PRIMARY KEY, locked_by text, expires_at timestamptz)");

        try (Connection connection = dataSource.getConnection()) {
            acquire(connection, "node-crashed", 2);       // 2 秒 TTL で取り、そのまま死んだと仮定
            boolean beforeExpiry = acquire(connection, "node-next", 30);
            Thread.sleep(2_500);
            boolean afterExpiry = acquire(connection, "node-next", 30);
            return "TTL 切れ前: " + (beforeExpiry ? "実行可能" : "実行不可")
                    + " / 切れた後: " + (afterExpiry ? "実行可能" : "実行不可");
        }
    }

    /** アトミックな先取り — なければ INSERT、あれば期限切れの場合にだけ奪う。 */
    private boolean acquire(Connection connection, String node, int ttlSeconds) throws Exception {
        try (var ps = connection.prepareStatement(
                "INSERT INTO cron_lock (job, locked_by, expires_at) VALUES ('nightly', ?, now() + make_interval(secs => ?)) "
                        + "ON CONFLICT (job) DO UPDATE SET locked_by = EXCLUDED.locked_by, expires_at = EXCLUDED.expires_at "
                        + "WHERE cron_lock.expires_at < now()")) {
            ps.setString(1, node);
            ps.setInt(2, ttlSeconds);
            return ps.executeUpdate() == 1;
        }
    }
}
