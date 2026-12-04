package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

/** Q48 — 更新順序が食い違うと DB レベルのデッドロックが起き、順序を統一すると消える。 */
@Component
public class DeadlockOrderingCase extends VerificationCase {

    /** 統一された順序では前のトランザクションがコミットするまで待てばよいので、余裕をもって設定する。 */
    private static final int LOCK_TIMEOUT_MS = 5_000;

    private final DataSource dataSource;
    private final JdbcTemplate jdbc;

    public DeadlockOrderingCase(DataSource dataSource, JdbcTemplate jdbc) {
        this.dataSource = dataSource;
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-07";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "デッドロックはなぜ発生し、どう回避しますか?0 にできますか?";
    }

    @Override
    public String claim() {
        return "ロック取得順序が食い違うとデッドロックが起きる。更新順序を統一すれば構造的に消えるが、0 にはできないのでリトライも併せて必要だ";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        jdbc.execute("DROP TABLE IF EXISTS deadlock_demo");
        jdbc.execute("CREATE TABLE deadlock_demo (id INT PRIMARY KEY, val INT)");
        jdbc.update("INSERT INTO deadlock_demo VALUES (1, 0), (2, 0)");

        // 食い違う順序: 互いに別の行を先に取るので「両方が最初のロックを保持」状態を作れる → デッドロック成立
        AtomicInteger crossFailures = new AtomicInteger();
        AtomicReference<String> crossError = new AtomicReference<>("-");
        runPair(new int[]{1, 2}, new int[]{2, 1}, true, crossFailures, crossError);

        // 統一された順序: 最初の行が同じなので、後のスレッドはそもそも最初のロックを取れない。
        // ここでランデブーバリアをかけると永遠に出会えず「ロックタイムアウト」になるが、
        // それはデッドロックではなくバリアのせいだ。だからこちらはバリアなしで同時にスタートさせる。
        AtomicInteger orderedFailures = new AtomicInteger();
        AtomicReference<String> orderedError = new AtomicReference<>("-");
        runPair(new int[]{1, 2}, new int[]{1, 2}, false, orderedFailures, orderedError);

        evidence.fact("食い違う順序(1→2 / 2→1)の失敗トランザクション数", crossFailures.get());
        evidence.fact("食い違う順序で発生したエラー", crossError.get());
        evidence.fact("統一された順序(1→2 / 1→2)の失敗トランザクション数", orderedFailures.get());
        evidence.fact("統一された順序で発生したエラー", orderedError.get());

        evidence.expectFlaky("食い違うロック順序では片方が失敗する", crossFailures.get() >= 1);
        // 失敗の「種類」まで見る。ロックタイムアウト(55P03)での失敗はデッドロックの再現ではない。
        evidence.expectFlaky("食い違う順序での失敗はロックタイムアウトではなくデッドロック(40P01)である",
                crossError.get().contains("40P01"));
        evidence.expectEquals("順序を統一すれば誰も失敗しない", 0, orderedFailures.get());

        jdbc.execute("DROP TABLE IF EXISTS deadlock_demo");

        evidence.note("DB はデッドロックを検出して片方をロールバックする — アプリケーションはそのエラーを捕まえて一定回数リトライする必要がある(設計で頻度を下げ、実装で耐える 2 段構成)。");
        evidence.note("意外な原因がインデックス不足だ。適切なインデックスがないと条件に合わない行までロックがかかり(InnoDB ではギャップロックの範囲が拡大)、本来衝突しないはずのトランザクションがぶつかる。");
        evidence.note("調査手段: MySQL は SHOW ENGINE INNODB STATUS、PostgreSQL はログの deadlock detected 項目。");
    }

    private void runPair(int[] firstOrder, int[] secondOrder, boolean rendezvousAfterFirstLock,
                         AtomicInteger failures, AtomicReference<String> error) throws Exception {
        CountDownLatch startGate = new CountDownLatch(1);
        CountDownLatch bothHoldFirstLock = new CountDownLatch(2);
        CountDownLatch done = new CountDownLatch(2);

        Thread a = worker("dl-a", firstOrder, rendezvousAfterFirstLock, startGate, bothHoldFirstLock, done, failures, error);
        Thread b = worker("dl-b", secondOrder, rendezvousAfterFirstLock, startGate, bothHoldFirstLock, done, failures, error);
        a.start();
        b.start();
        startGate.countDown();      // 2 つのスレッドを同時にスタートさせる
        done.await(20, TimeUnit.SECONDS);
        a.join(2_000);
        b.join(2_000);
    }

    private Thread worker(String name, int[] order, boolean rendezvousAfterFirstLock,
                          CountDownLatch startGate, CountDownLatch bothHoldFirstLock, CountDownLatch done,
                          AtomicInteger failures, AtomicReference<String> error) {
        Thread thread = new Thread(() -> {
            try (Connection connection = dataSource.getConnection()) {
                connection.setAutoCommit(false);
                connection.createStatement().execute("SET lock_timeout = " + LOCK_TIMEOUT_MS);
                startGate.await(5, TimeUnit.SECONDS);
                update(connection, order[0]);
                if (rendezvousAfterFirstLock) {
                    bothHoldFirstLock.countDown();
                    bothHoldFirstLock.await(5, TimeUnit.SECONDS);
                }
                update(connection, order[1]);
                connection.commit();
            } catch (SQLException e) {
                failures.incrementAndGet();
                // PostgreSQL はベンダーの errorCode を使わない(常に 0)。区別は SQLState で行う —
                // 40P01 = deadlock detected, 55P03 = lock_not_available(lock_timeout 超過)。
                error.set(e.getClass().getSimpleName() + " (SQLState=" + e.getSQLState() + ")");
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            } finally {
                done.countDown();
            }
        }, name);
        thread.setDaemon(true);
        return thread;
    }

    private void update(Connection connection, int id) throws SQLException {
        try (var statement = connection.prepareStatement("UPDATE deadlock_demo SET val = val + 1 WHERE id = ?")) {
            statement.setInt(1, id);
            statement.executeUpdate();
        }
    }
}
