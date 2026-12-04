package io.webboy.verify.labs.db;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.sql.Connection;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Q18 · Q44 · Q68 (3回繰り返し出題された質問) — プール枯渇の3つの原因をメトリクスの形で機械的に見分ける。
 *
 * <ul>
 *   <li>リーク: 負荷が終わっても active が下がらず、usage(貸出~返却)のサンプル自体が残らない</li>
 *   <li>スロークエリ: active は正常に戻るが usage が長い</li>
 *   <li>容量不足: usage は短いのに pending(待機スレッド)が積み上がりタイムアウトが起きる</li>
 * </ul>
 */
@Component
public class PoolDiagnosisCase extends VerificationCase {

    private static final int POOL_SIZE = 4;
    private static final long CONNECTION_TIMEOUT_MILLIS = 300L;
    private static final long SLOW_QUERY_MILLIS = 700L;

    private final String jdbcUrl;
    private final String username;
    private final String password;

    public PoolDiagnosisCase(
            @Value("${spring.datasource.url}") String jdbcUrl,
            @Value("${spring.datasource.username:sa}") String username,
            @Value("${spring.datasource.password:}") String password) {
        this.jdbcUrl = jdbcUrl;
        this.username = username;
        this.password = password;
    }

    @Override
    public String id() {
        return "DB-06";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "コネクションプールが枯渇しました。リークなのか、長時間占有なのか、単なる容量不足なのか、どう見分けますか？";
    }

    @Override
    public String claim() {
        return "active が負荷後も下がらなければリーク、usage(貸出~返却時間)が長ければスロークエリ、usage は短いのに pending が積み上がれば容量不足である";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        Result leak = runScenario("leak", POOL_SIZE, 0L, true);
        Result slow = runScenario("slow-query", POOL_SIZE, SLOW_QUERY_MILLIS, false);
        Result undersized = runScenario("undersized", POOL_SIZE * 4, 5L, false);

        evidence.fact("プールサイズ / connectionTimeout(ms)", POOL_SIZE + " / " + CONNECTION_TIMEOUT_MILLIS);
        evidence.fact("[リーク] 負荷終了後の active", leak.activeAfterLoad);
        evidence.fact("[リーク] 完了した usage サンプル数", leak.usageSamples);
        evidence.fact("[リーク] 平均 usage(ms)", leak.averageUsageMillis);
        evidence.fact("[スロー] 負荷終了後の active", slow.activeAfterLoad);
        evidence.fact("[スロー] 完了した usage サンプル数", slow.usageSamples);
        evidence.fact("[スロー] 平均 usage(ms) / 平均 acquire(ms) / 最大 acquire(ms)",
                slow.averageUsageMillis + " / " + slow.averageAcquireMillis + " / " + slow.maxAcquireMillis);
        evidence.fact("[容量不足] 負荷終了後の active", undersized.activeAfterLoad);
        evidence.fact("[容量不足] 平均 usage(ms) / 平均 acquire(ms) / 最大 acquire(ms)",
                undersized.averageUsageMillis + " / " + undersized.averageAcquireMillis
                        + " / " + undersized.maxAcquireMillis);
        evidence.fact("[容量不足] 観測された最大 pending", undersized.maxPending);
        evidence.fact("[容量不足] 取得タイムアウト回数", undersized.timeouts);

        evidence.expect("リーク: 負荷が終わっても active がプールサイズのまま残る", leak.activeAfterLoad >= POOL_SIZE);
        evidence.expectEquals("リーク: 返却がないので usage サンプルが0である", 0, leak.usageSamples);

        evidence.expect("スロークエリ: active は0に戻る", slow.activeAfterLoad == 0);
        evidence.expect("スロークエリ: usage が長い", slow.averageUsageMillis >= SLOW_QUERY_MILLIS / 2);
        evidence.expect("スロークエリ: ワーカーがプールサイズ以下なので待機(acquire)はほぼない",
                slow.maxAcquireMillis < slow.averageUsageMillis);

        evidence.expect("容量不足: active は0に戻る", undersized.activeAfterLoad == 0);
        evidence.expect("容量不足: usage は短い — クエリが遅いのではない", undersized.averageUsageMillis < 200);
        evidence.expect("容量不足: 代わりに待機(acquire)が usage より長い — これが2つの原因を分けるポイントだ",
                undersized.maxAcquireMillis > undersized.averageUsageMillis);
        evidence.expect("容量不足の待機はスロークエリのシナリオよりはっきり長い",
                undersized.maxAcquireMillis > slow.maxAcquireMillis);
        evidence.expectFlaky("容量不足: プールのメトリクスにも pending かタイムアウトとして現れる",
                undersized.maxPending > 0 || undersized.timeouts > 0);

        evidence.note("Micrometer のメトリクス名: hikaricp.connections.active / .pending / .usage / .acquire。**usage と acquire を混同しないことがこの診断のすべてだ** — usage は「借りてから返却まで」、acquire は「借りるために待った時間」である。遅いクエリは usage を、容量不足は acquire を押し上げる。");
        evidence.note("これはこのラボが実際に犯したミスでもある。最初は `getConnection()` の**前で**時計を開始し、待機と使用を合算したものを 'usage' と呼んでいた。すると容量不足シナリオで待機が usage として計上され、「容量不足は usage が短い」が負荷次第で崩れる — 全件実行で実際にそう揺れた。まずメトリクス名が指す区間を正確に測ることが先だ。");
        evidence.note("リークが確定したら leakDetectionThreshold を有効にすると「借りた時点のスタックトレース」が警告ログに出て、犯人のメソッドを直接特定できる。");
        evidence.note("実務で最も多い原因3種: try-with-resources の書き漏れ、@Transactional 内での外部 API 呼び出し、OSIV によるビューレンダリングまでのセッション保持。");
        evidence.note("2つの原因が重なる場合があるので、active/pending の推移と usage のヒストグラムを常に併せて見る。");
    }

    private Result runScenario(String name, int workers, long holdMillis, boolean leakConnections) throws Exception {
        HikariConfig config = new HikariConfig();
        config.setJdbcUrl(jdbcUrl);
        config.setUsername(username);
        config.setPassword(password);
        config.setMaximumPoolSize(POOL_SIZE);
        config.setConnectionTimeout(CONNECTION_TIMEOUT_MILLIS);
        config.setPoolName("diagnosis-" + name);
        config.setInitializationFailTimeout(-1);

        List<Connection> leaked = Collections.synchronizedList(new ArrayList<>());
        List<Long> usage = Collections.synchronizedList(new ArrayList<>());
        List<Long> acquire = Collections.synchronizedList(new ArrayList<>());
        AtomicInteger timeouts = new AtomicInteger();
        AtomicInteger maxPending = new AtomicInteger();

        try (HikariDataSource pool = new HikariDataSource(config)) {
            // 物理コネクションを先に開いておく。そうしないと最初のワーカーの acquire に「接続生成時間」が
            // 混ざり、「プールが空で待った時間」と区別できない。
            primePool(pool);

            ExecutorService executor = Executors.newFixedThreadPool(workers);
            CountDownLatch start = new CountDownLatch(1);
            CountDownLatch done = new CountDownLatch(workers);

            for (int i = 0; i < workers; i++) {
                executor.submit(() -> {
                    try {
                        start.await();
                        // acquire(待機)と usage(貸出~返却)を別々に測る。以前は getConnection() の前で
                        // 時計を開始して両者を合算したものを 'usage' と呼んでいたが、そうすると容量不足シナリオで
                        // 待機時間が usage として計上され、"usage は短い" が負荷次第で崩れた。
                        // Hikari のメトリクスでも acquire と usage は別物だ。
                        long requested = System.nanoTime();
                        Connection connection = pool.getConnection();
                        long acquiredAt = System.nanoTime();
                        acquire.add((acquiredAt - requested) / 1_000_000L);
                        if (leakConnections) {
                            leaked.add(connection);      // わざと返却しない
                        } else {
                            try (Connection held = connection) {
                                held.createStatement().execute("SELECT 1");
                                sleep(holdMillis);
                            }
                            usage.add((System.nanoTime() - acquiredAt) / 1_000_000L);
                        }
                    } catch (SQLException e) {
                        timeouts.incrementAndGet();
                    } catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                    } finally {
                        done.countDown();
                    }
                });
            }

            Thread sampler = new Thread(() -> {
                while (done.getCount() > 0) {
                    maxPending.accumulateAndGet(pool.getHikariPoolMXBean().getThreadsAwaitingConnection(), Math::max);
                    sleep(10);
                }
            }, "pool-sampler");
            sampler.setDaemon(true);
            sampler.start();

            start.countDown();
            done.await(60, TimeUnit.SECONDS);
            executor.shutdownNow();
            sampler.join(2_000);

            sleep(100);   // 返却が反映されるまでの時間
            int activeAfterLoad = pool.getHikariPoolMXBean().getActiveConnections();

            for (Connection connection : leaked) {
                try {
                    connection.close();
                } catch (SQLException ignored) {
                    // 後始末
                }
            }

            return new Result(activeAfterLoad, usage.size(), average(usage),
                    average(acquire), max(acquire), maxPending.get(), timeouts.get());
        }
    }

    /** プールに物理コネクションを先に開かせる — 失敗しても検証を妨げない(その場合は以前のように生成時間が混ざるだけだ)。 */
    private void primePool(HikariDataSource pool) {
        List<Connection> primed = new ArrayList<>();
        try {
            for (int i = 0; i < POOL_SIZE; i++) {
                primed.add(pool.getConnection());
            }
        } catch (SQLException ignored) {
            // 準備の失敗は判定に影響しない
        } finally {
            for (Connection connection : primed) {
                try {
                    connection.close();
                } catch (SQLException ignored) {
                    // 後始末
                }
            }
        }
    }

    private long average(List<Long> samples) {
        return samples.isEmpty() ? 0
                : Math.round(samples.stream().mapToLong(Long::longValue).average().orElse(0));
    }

    private long max(List<Long> samples) {
        return samples.stream().mapToLong(Long::longValue).max().orElse(0);
    }

    private void sleep(long millis) {
        if (millis <= 0) {
            return;
        }
        try {
            Thread.sleep(millis);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private static final class Result {
        final int activeAfterLoad;
        final int usageSamples;
        final long averageUsageMillis;
        final long averageAcquireMillis;
        final long maxAcquireMillis;
        final int maxPending;
        final int timeouts;

        Result(int activeAfterLoad, int usageSamples, long averageUsageMillis,
               long averageAcquireMillis, long maxAcquireMillis, int maxPending, int timeouts) {
            this.activeAfterLoad = activeAfterLoad;
            this.usageSamples = usageSamples;
            this.averageUsageMillis = averageUsageMillis;
            this.averageAcquireMillis = averageAcquireMillis;
            this.maxAcquireMillis = maxAcquireMillis;
            this.maxPending = maxPending;
            this.timeouts = timeouts;
        }
    }
}
