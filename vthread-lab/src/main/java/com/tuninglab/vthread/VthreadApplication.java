package com.tuninglab.vthread;

import com.tuninglab.common.Args;
import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import org.HdrHistogram.Histogram;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.CommandLineRunner;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.jdbc.autoconfigure.DataSourceAutoConfiguration;
import org.springframework.core.env.Environment;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * X-6 仮想スレッド pinning 実験 — セル 1つを実行し、結果 1行を CSV に追記する。
 * 設計: docs/vthread-pinning-design.md
 *
 * <pre>
 *   run --threads=virtual|platform --mode=none|sync-io|lock-io|sync-acquire --tasks=64
 *       [--seconds=30] [--warmup=10] [--sleep-ms=10] [--pool=50] [--conn-timeout-ms=5000]
 *       [--platform-pool=200] [--jfr=false] [--rep=1] [--run-id=...] [--out=build/vthread/results.csv]
 * </pre>
 *
 * キャリア数は JVM オプション -Djdk.virtualThreadScheduler.parallelism=4 で固定する (スクリプトが渡す)。
 */
@SpringBootApplication(exclude = DataSourceAutoConfiguration.class)
public class VthreadApplication implements CommandLineRunner {

    private static final Logger log = LoggerFactory.getLogger(VthreadApplication.class);

    private static final List<String> COLUMNS = List.of(
            "run_id", "rep", "started_at", "jdk", "pgjdbc", "threads", "mode", "tasks", "carriers",
            "pool", "sleep_ms", "seconds", "ops", "ops_per_s", "p50_ms", "p95_ms", "p99_ms", "max_ms",
            "timeouts", "other_errors", "starved_tasks", "max_awaiting", "max_db_active", "jfr", "pinned_events",
            "pinned_avg_ms", "pinned_top");

    private final Environment env;

    public VthreadApplication(Environment env) {
        this.env = env;
    }

    public static void main(String[] args) {
        System.exit(SpringApplication.exit(SpringApplication.run(VthreadApplication.class, args)));
    }

    @Override
    public void run(String... rawArgs) throws Exception {
        Args args = new Args(rawArgs);
        if (!"run".equals(args.command())) {
            log.info("使用法: run --threads=virtual|platform --mode=none|sync-io|lock-io|sync-acquire --tasks=N ...");
            return;
        }

        String threads = args.get("threads", "virtual");
        if (!threads.equals("virtual") && !threads.equals("platform")) {
            throw new IllegalArgumentException("--threads は virtual | platform: " + threads);
        }
        Mode mode = Mode.of(args.get("mode", "none"));
        int tasks = args.getInt("tasks", 64);
        int seconds = args.getInt("seconds", 30);
        int warmup = args.getInt("warmup", 10);
        int sleepMs = args.getInt("sleep-ms", 10);
        int pool = args.getInt("pool", 50);
        int connTimeoutMs = args.getInt("conn-timeout-ms", 5_000);
        int platformPool = args.getInt("platform-pool", 200);
        boolean jfr = args.getBool("jfr", false);
        int rep = args.getInt("rep", 1);
        String runId = args.get("run-id", LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss")));
        Path out = Path.of(args.get("out", "build/vthread/results.csv"));

        String url = env.getRequiredProperty("vthread.datasource.url");
        String user = env.getRequiredProperty("vthread.datasource.username");
        String password = env.getRequiredProperty("vthread.datasource.password");
        String appName = "vthread-lab-" + ProcessHandle.current().pid();

        String jdk = Runtime.version().toString();
        int carriers = Integer.getInteger("jdk.virtualThreadScheduler.parallelism",
                Runtime.getRuntime().availableProcessors());

        HikariConfig cfg = new HikariConfig();
        cfg.setJdbcUrl(url);
        cfg.setUsername(user);
        cfg.setPassword(password);
        cfg.setMaximumPoolSize(pool);
        cfg.setMinimumIdle(pool);
        cfg.setConnectionTimeout(connTimeoutMs);
        cfg.setPoolName("vthread-pool");
        cfg.addDataSourceProperty("ApplicationName", appName);

        try (HikariDataSource ds = new HikariDataSource(cfg);
             Connection probe = DriverManager.getConnection(url, user, password);
             PinnedEvents pinned = jfr ? new PinnedEvents(jfrFile(out, runId, probe.getMetaData().getDriverVersion(),
                     threads, mode, tasks, rep)) : null) {

            String pgjdbc = probe.getMetaData().getDriverVersion();
            log.info("JDK {} · pgjdbc {} · {} × {} · tasks={} · carriers={} · pool={} · sleep={}ms · jfr={}",
                    jdk, pgjdbc, threads, mode.label(), tasks, carriers, pool, sleepMs, jfr);

            RunControl ctl = new RunControl();
            List<Worker> workers = new ArrayList<>(tasks);
            ExecutorService exec = threads.equals("virtual")
                    ? Executors.newVirtualThreadPerTaskExecutor()
                    : Executors.newFixedThreadPool(platformPool);
            for (int i = 0; i < tasks; i++) {
                Worker w = new Worker(ds, mode, sleepMs / 1000.0, ctl);
                workers.add(w);
                exec.submit(w);
            }

            // ウォームアップ — この区間の記録は捨てる
            Thread.sleep(warmup * 1000L);
            // JFR は測定ウィンドウより先に開始し、後で止める(ウィンドウを包む)。ops を数える区間とスループットの分母(t0 ~ t1)は
            // startMeasuring ~ stopMeasuring で正確に一致させる — JFR start/stop・ダンプの時間が混ざらないように。
            if (pinned != null) pinned.start();
            Instant from = Instant.now();
            ctl.startMeasuring();
            long t0 = System.nanoTime();

            // 測定中のサンプリング: プール待ち数、DB が実際に見た active セッション数。
            // サンプラーはプラットフォームスレッドなので、キャリアが全部 pin されても飢えない。
            long elapsedNanos;
            AtomicInteger maxAwaiting = new AtomicInteger();
            AtomicInteger maxDbActive = new AtomicInteger();
            var sampler = Executors.newSingleThreadScheduledExecutor(r -> {
                Thread t = new Thread(r, "sampler");
                t.setDaemon(true);
                return t;
            });
            try (PreparedStatement ps = probe.prepareStatement(
                    "SELECT count(*) FROM pg_stat_activity WHERE application_name = ? AND state = 'active'")) {
                ps.setString(1, appName);
                ps.setQueryTimeout(2); // サンプル 1つが測定終了を引き止めないように
                sampler.scheduleAtFixedRate(() -> {
                    maxAwaiting.accumulateAndGet(ds.getHikariPoolMXBean().getThreadsAwaitingConnection(), Math::max);
                    try (ResultSet rs = ps.executeQuery()) {
                        rs.next();
                        maxDbActive.accumulateAndGet(rs.getInt(1), Math::max);
                    } catch (SQLException e) {
                        log.warn("pg_stat_activity サンプル失敗: {}", e.toString());
                    }
                }, 0, 100, TimeUnit.MILLISECONDS);

                Thread.sleep(seconds * 1000L);
                ctl.stopMeasuring();
                elapsedNanos = System.nanoTime() - t0;
                if (pinned != null) pinned.stopAndCount();
                sampler.shutdown();
                if (!sampler.awaitTermination(5, TimeUnit.SECONDS)) {
                    // ps を閉じる前にサンプラーが確実に手を離すようにする
                    sampler.shutdownNow();
                    sampler.awaitTermination(5, TimeUnit.SECONDS);
                }
            }

            ctl.stop();
            exec.shutdown();
            boolean terminated = exec.awaitTermination(connTimeoutMs + 30_000L, TimeUnit.MILLISECONDS);
            if (!terminated) {
                log.warn("ワーカーが時間内に終わらないため interrupt する");
                exec.shutdownNow();
                terminated = exec.awaitTermination(10, TimeUnit.SECONDS);
            }

            // ワーカーが全部終わった後でのみ合算する(awaitTermination 成功 = happens-before)。まだ動いているワーカーの
            // Histogram を読むと値が壊れたり例外が出たりする → その場合は遅延・スループットのセルを -1 にして明示する。
            Histogram h = new Histogram(3);
            int starved = 0;
            if (terminated) {
                for (Worker w : workers) {
                    h.add(w.histogram());
                    if (w.measuredOps() == 0) starved++;
                }
            } else {
                starved = -1;
                ctl.lastError = "INCOMPLETE: ワーカーが終了しないため遅延・スループットを集計しない";
                log.error("ワーカーが最後まで終了しなかった — この行の ops/遅延/飢餓は -1 (未集計)");
            }

            long pinnedCount = -1;
            double pinnedAvg = -1;
            String pinnedTop = "";
            if (pinned != null) {
                pinnedCount = pinned.count();
                pinnedAvg = pinned.avgMillis();
                pinnedTop = pinned.topSites();
            }

            long ops = terminated ? h.getTotalCount() : -1;
            double opsPerSec = terminated ? ops / (elapsedNanos / 1e9) : -1;
            List<Object> row = List.of(
                    runId, rep, from, jdk, pgjdbc, threads, mode.label(), tasks, carriers,
                    pool, sleepMs, seconds, ops, fmt(opsPerSec),
                    ms(h.getValueAtPercentile(50)), ms(h.getValueAtPercentile(95)),
                    ms(h.getValueAtPercentile(99)), ms(h.getMaxValue()),
                    ctl.timeouts.sum(), ctl.otherErrors.sum(), starved, maxAwaiting.get(), maxDbActive.get(),
                    jfr, pinnedCount, fmt(pinnedAvg), pinnedTop);
            append(out, row);

            log.info("ops/s={} p50={} p99={} max={} ms · timeouts={} errors={} · 飢餓タスク={}/{} · プール待ち最大={} · DB active 最大={}{}",
                    fmt(opsPerSec), ms(h.getValueAtPercentile(50)), ms(h.getValueAtPercentile(99)),
                    ms(h.getMaxValue()), ctl.timeouts.sum(), ctl.otherErrors.sum(), starved, tasks,
                    maxAwaiting.get(), maxDbActive.get(),
                    jfr ? " · pinned=" + pinnedCount + " (" + pinnedTop + ")" : "");
            if (pinned != null) log.info("JFR → {}", pinned.file().toAbsolutePath());
            if (ctl.lastError != null) log.info("最終エラー: {}", ctl.lastError);
            log.info("→ {}", out.toAbsolutePath());
        }
    }

    /** ドライバのバージョンまで入れる — H4 は同じ設定でドライバだけ替えて回すので、抜けるとファイルが互いに上書きされる。 */
    private static Path jfrFile(Path out, String runId, String pgjdbc, String threads, Mode mode, int tasks, int rep) {
        Path dir = out.toAbsolutePath().getParent().resolve("jfr");
        return dir.resolve(String.format("%s-jdk%d-pgjdbc%s-%s-%s-%d-r%d.jfr",
                runId, Runtime.version().feature(), pgjdbc, threads, mode.label(), tasks, rep));
    }

    private static String ms(long nanos) {
        return fmt(nanos / 1e6);
    }

    private static String fmt(double v) {
        return String.format(Locale.ROOT, "%.2f", v);
    }

    private static void append(Path out, List<Object> row) throws IOException {
        if (out.getParent() != null) Files.createDirectories(out.getParent());
        StringBuilder sb = new StringBuilder();
        if (!Files.exists(out)) sb.append(String.join(",", COLUMNS)).append('\n');
        for (int i = 0; i < row.size(); i++) {
            if (i > 0) sb.append(',');
            String v = String.valueOf(row.get(i));
            sb.append(v.contains(",") ? '"' + v.replace("\"", "\"\"") + '"' : v);
        }
        sb.append('\n');
        Files.writeString(out, sb, StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.APPEND);
    }
}
