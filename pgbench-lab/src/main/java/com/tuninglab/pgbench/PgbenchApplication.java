package com.tuninglab.pgbench;

import com.tuninglab.common.Args;
import com.tuninglab.common.DataSources;
import com.tuninglab.common.SqlScriptRunner;
import com.zaxxer.hikari.HikariDataSource;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.CommandLineRunner;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.jdbc.autoconfigure.DataSourceAutoConfiguration;
import org.springframework.core.env.Environment;
import org.springframework.core.io.ClassPathResource;
import org.springframework.jdbc.core.JdbcTemplate;

import java.sql.PreparedStatement;

/**
 * pgbench (OLTP / TPC-B 系) チューニング演習 CLI.
 *
 * 使用例)
 *   ./gradlew :pgbench-lab:bootRun --args="init    --scale=10"       # accounts 100万件
 *   ./gradlew :pgbench-lab:bootRun --args="run     --clients=8 --seconds=30 --scale=10"
 *   ./gradlew :pgbench-lab:bootRun --args="monitor"
 *   ./gradlew :pgbench-lab:bootRun --args="reset-stats"
 *
 * 1億件構成: --scale=1000 (accounts 1億件、RAW 約 15GB) — 公式 pgbench -i -s 1000 推奨
 */
@SpringBootApplication(exclude = DataSourceAutoConfiguration.class)
public class PgbenchApplication implements CommandLineRunner {

    private static final Logger log = LoggerFactory.getLogger(PgbenchApplication.class);

    private final Environment env;

    public PgbenchApplication(Environment env) {
        this.env = env;
    }

    public static void main(String[] args) {
        System.exit(SpringApplication.exit(SpringApplication.run(PgbenchApplication.class, args)));
    }

    @Override
    public void run(String... rawArgs) throws Exception {
        Args args = new Args(rawArgs);
        int scale = args.getInt("scale", 10);

        try (HikariDataSource ds = DataSources.create(
                env.getRequiredProperty("pgbench.datasource.url"),
                env.getRequiredProperty("pgbench.datasource.username"),
                env.getRequiredProperty("pgbench.datasource.password"),
                Math.max(4, args.getInt("clients", 8) + 2))) {

            JdbcTemplate jdbc = new JdbcTemplate(ds);

            switch (args.command()) {
                case "init" -> {
                    new SqlScriptRunner(jdbc).run(new ClassPathResource("sql/schema.sql"));
                    fill(jdbc, scale);
                }
                case "run" -> {
                    // --scale は **ロード規模ではなくキーを引く範囲** である。ロード済みの規模と異なると
                    // エラーなしに別のものを測ることになるため、異なればここで止めて意図を確認する。
                    if (checkScale(jdbc, scale, args.getInt("force", 0) == 1)
                            && checkConnections(jdbc, args.getInt("clients", 8),
                                                args.getInt("force", 0) == 1)) {
                        // --sync-commit=on|off を指定するとその値をセッションに設定する(未指定ならサーバのデフォルト値)。
                        // サーバ設定には触れないので、再起動も原状復帰も不要。
                        String sc = args.get("sync-commit", null);
                        Boolean syncCommit = (sc == null) ? null : sc.equalsIgnoreCase("on");
                        new TpcbWorkload(ds, scale, syncCommit)
                                .run(args.getInt("clients", 8), args.getInt("seconds", 30));
                    }
                }
                case "monitor" -> new PgMonitor(jdbc).report();
                case "reset-stats" -> {
                    jdbc.execute("SELECT pg_stat_reset()");
                    try {
                        jdbc.execute("SELECT pg_stat_statements_reset()");
                    } catch (Exception e) {
                        log.warn("pg_stat_statements_reset failed: {}", e.getMessage());
                    }
                    log.info("statistics reset");
                }
                default -> log.info("""

                        Commands:
                          init        --scale=10                pgbench スキーマ作成 + データロード (scale x 10万 accounts)
                          run         --clients=8 --seconds=30 --scale=10   TPC-B トランザクション負荷実行
                                      --sync-commit=on|off   セッション単位の synchronous_commit (WAL flush 実験)
                                      --force=1              --scale がロード規模と異なっても強行
                          monitor                               buffer hit/HOT/checkpoint/ロック待ち指標を出力
                          reset-stats                           統計初期化 (実験前の実行を推奨)
                        """);
            }
        }
    }

    /**
     * run の --scale が実際のロード規模と一致するか確認する。一致すれば true。
     *
     * <p>--scale はロード量ではなく<b>キーを引く範囲</b>である:
     * {@code aid = 1 + rnd(scale*100000)}, {@code tid = 1 + rnd(scale*10)}, {@code bid = 1 + rnd(scale)}.
     * そのためロード済みの規模と異なると<b>エラーひとつ出ずに別のものを測ることになる</b> — どちらの方向でも悪い:
     *
     * <ul>
     *   <li>指定値の方が大きい → 大半の UPDATE が 0行にヒットする。0行 UPDATE はエラーではないため
     *       {@code errors=0} で TPS もまともに出るが、実質的に何もしていない。</li>
     *   <li>指定値の方が小さい → ワークロードが先頭の一部に集中する。全部キャッシュに載って速くなり、
     *       branches の行が少なくなって<b>行ロック競合</b>が生じる。有効な実験だが<b>別の実験</b>であり、
     *       規模を合わせた実行と並べて比較してはならない。</li>
     * </ul>
     *
     * <p>ロード規模は pgbench_branches の行数と同じ(fill が scale 個を入れる)。
     */
    /**
     * **実行前に接続できるか確認する。** clients を増やすとプールも一緒に大きくなるが(clients+2)、
     * サーバの max_connections を超えると Hikari がコネクションを満たせず、残りのワーカーが
     * connectionTimeout(10秒) 後に死ぬ。しかも **その死は errors に計上されない** —
     * 実測(32コア、clients=256、max_connections=200): ワーカー 56個が死んだのに errors=0、
     * TPS=12,820 が出て、表では「256 で折れた」ように見えた。20秒を使い切ってから
     * ようやく分かることなので、先に測って先に伝える。
     *
     * max_connections は PostgreSQL では **再起動が必要な** 設定なので、ここで上げることはできない。
     * そのため上げる代わりに止まり、何をすべきかを伝える。
     */
    private boolean checkConnections(JdbcTemplate jdbc, int clients, boolean force) {
        Integer max, used;
        try {
            max = jdbc.queryForObject("SELECT setting::int FROM pg_settings WHERE name='max_connections'",
                    Integer.class);
            used = jdbc.queryForObject("SELECT count(*)::int FROM pg_stat_activity", Integer.class);
        } catch (Exception e) {
            log.warn("max_connections を読めなかった — コネクションの事前チェックをスキップする ({})", e.getMessage());
            return true;
        }
        if (max == null) return true;
        int need = clients + 2;
        // superuser_reserved_connections の分は一般ユーザーが使えない。
        Integer reserved = null;
        try {
            reserved = jdbc.queryForObject(
                    "SELECT setting::int FROM pg_settings WHERE name='superuser_reserved_connections'",
                    Integer.class);
        } catch (Exception ignore) { /* なければ 0 とみなす */ }
        int usable = max - (reserved == null ? 0 : reserved) - (used == null ? 0 : used);
        if (need <= usable) return true;

        log.error("clients={} だとコネクションが {}個必要だが、現在使えるのは約 {}個です。",
                clients, need, Math.max(0, usable));
        log.error("  max_connections={} / 使用中 {} / superuser 予約 {}",
                max, used, reserved == null ? 0 : reserved);
        log.error("  このまま実行すると、余ったワーカーがコネクションを得られず 10秒後に死にます。");
        log.error("  **しかも死んだワーカーは errors に計上されません** — errors=0 で TPS がまともに出て、");
        log.error("  表では「この地点で折れた」ように見えます。測定ではなく、プールが詰まっただけです。");
        // この値は **今回の 1マス** にしか合わない。スイープを回す人は次のマスでまた詰まって
        // 再起動を 2回することになる — そうならないよう、リストの最大値で設定するよう伝える。
        // (PostgreSQL の max_connections は再起動が必要なので、一度で済ませるべきである。)
        log.error("  増やすには (再起動が必要): ALTER SYSTEM SET max_connections = {}; の後にサーバ再起動",
                need + (reserved == null ? 0 : reserved) + 20);
        log.error("  **スイープを回すなら、リスト中で最大の clients を基準に一度で設定してください** —");
        log.error("  この値は clients={} の 1マスにしか合いません。再起動が必要な設定なので 2回やることになります。",
                clients);
        log.error("  とりあえず実行するなら: --force=1  (結果は測定値として使わないでください)");
        return force;
    }

    private boolean checkScale(JdbcTemplate jdbc, int scale, boolean force) {
        Integer loaded;
        try {
            loaded = jdbc.queryForObject("SELECT count(*) FROM pgbench_branches", Integer.class);
        } catch (Exception e) {
            log.error("pgbench_branches を読めませんでした — 先にロードしてください: init --scale=N ({})", e.getMessage());
            return false;
        }
        if (loaded == null || loaded == 0) {
            log.error("pgbench_branches が空です — 先にロードしてください: init --scale=N");
            return false;
        }
        if (loaded == scale) return true;

        log.error("--scale={} ですが、ロード済みの規模は {} です。--scale はロード量ではなくキー範囲です。",
                scale, loaded);
        if (scale > loaded) {
            log.error("  指定値の方が大きい → UPDATE の約 {}% が 0行にヒットします。",
                    String.format("%.1f", 100.0 * (scale - loaded) / scale));
            log.error("  0行 UPDATE はエラーではないので errors=0 で TPS も出ますが、実質的に何もしていません。");
        } else {
            log.error("  指定値の方が小さい → ワークロードが先頭の 1/{} に集中します。", loaded / scale);
            log.error("  全部キャッシュに載って速くなり、branches の行が {}個しかないので行ロック競合が生じます。", scale);
            log.error("  有効な実験ですが **別の実験** です — 規模を合わせた実行と並べて比較しないでください。");
        }
        log.error("  合わせるには: run --scale={}", loaded);
        log.error("  あえてずらして実行するには: run --scale={} --force=1", scale);
        return force;
    }

    /** pgbench -i と同じ比率でデータをロード: branches=scale, tellers=scale*10, accounts=scale*100000 */
    private void fill(JdbcTemplate jdbc, int scale) {
        log.info("Filling scale={} (accounts {} rows)...", scale, scale * 100_000L);
        long start = System.currentTimeMillis();

        for (int b = 1; b <= scale; b++) {
            jdbc.update("INSERT INTO pgbench_branches (bid, bbalance) VALUES (?, 0)", b);
        }
        for (int t = 1; t <= scale * 10; t++) {
            jdbc.update("INSERT INTO pgbench_tellers (tid, bid, tbalance) VALUES (?, ?, 0)",
                    t, (t - 1) / 10 + 1);
        }

        long total = scale * 100_000L;
        int batchSize = 10_000;
        for (long offset = 0; offset < total; offset += batchSize) {
            long from = offset + 1;
            long to = Math.min(offset + batchSize, total);
            java.util.List<Long> ids = java.util.stream.LongStream.rangeClosed(from, to)
                    .boxed().toList();
            jdbc.batchUpdate("INSERT INTO pgbench_accounts (aid, bid, abalance, filler) VALUES (?, ?, 0, '')",
                    ids, batchSize, (PreparedStatement ps, Long aid) -> {
                        ps.setLong(1, aid);
                        ps.setInt(2, (int) ((aid - 1) / 100_000) + 1);
                    });
            if (to % 1_000_000 == 0) {
                log.info("accounts: {}/{}", to, total);
            }
        }
        jdbc.execute("VACUUM ANALYZE");
        log.info("init done in {} s", (System.currentTimeMillis() - start) / 1000);
    }
}
