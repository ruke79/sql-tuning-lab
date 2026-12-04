package com.tuninglab.sysbench;

import com.tuninglab.common.Args;
import com.tuninglab.common.DataSources;
import com.zaxxer.hikari.HikariDataSource;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.CommandLineRunner;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.jdbc.autoconfigure.DataSourceAutoConfiguration;
import org.springframework.core.env.Environment;
import org.springframework.jdbc.core.JdbcTemplate;

/**
 * sysbench (MySQL OLTP) チューニング演習 CLI.
 *
 * 使用例)
 *   ./gradlew :sysbench-lab:bootRun --args="prepare --tables=4 --table-size=100000"
 *   ./gradlew :sysbench-lab:bootRun --args="run     --threads=8 --seconds=30 --tables=4 --table-size=100000"
 *   ./gradlew :sysbench-lab:bootRun --args="run     --threads=16 --hot=true ..."   # ホットロウのロック競合
 *   ./gradlew :sysbench-lab:bootRun --args="monitor"
 *
 * 1億件構成: --tables=10 --table-size=10000000 (RAW 約 24GB) — 公式 sysbench prepare 推奨
 */
@SpringBootApplication(exclude = DataSourceAutoConfiguration.class)
public class SysbenchApplication implements CommandLineRunner {

    private static final Logger log = LoggerFactory.getLogger(SysbenchApplication.class);

    private final Environment env;

    public SysbenchApplication(Environment env) {
        this.env = env;
    }

    public static void main(String[] args) {
        System.exit(SpringApplication.exit(SpringApplication.run(SysbenchApplication.class, args)));
    }

    @Override
    public void run(String... rawArgs) throws Exception {
        Args args = new Args(rawArgs);
        int tables = args.getInt("tables", 4);
        long tableSize = (long) args.getDouble("table-size", 100_000);

        String url = env.getRequiredProperty("sysbench.datasource.url");
        String user = env.getRequiredProperty("sysbench.datasource.username");
        String pass = env.getRequiredProperty("sysbench.datasource.password");
        // **DB がないと Hikari はスタックトレースだけ残して死ぬ。**
        //   PoolInitializationException: Failed to initialize pool: Unknown database 'sysbench_lab'
        // 何をすべきかが書かれていないので詰まる。しかも sysbench バイナリも DB を作ってくれない
        // ため(実測: error 1049)、「prepare を回せ」という案内が行き止まりになる。
        // なければここで作る — 作る権限がなければ何をすべきかを伝えて止まる。
        if (!ensureDatabase(url, user, pass)) return;

        try (HikariDataSource ds = DataSources.create(url, user, pass,
                Math.max(4, args.getInt("threads", 8) + 2))) {

            JdbcTemplate jdbc = new JdbcTemplate(ds);

            switch (args.command()) {
                case "prepare" -> new SysbenchTables(jdbc).prepare(tables, tableSize);
                case "run" -> new OltpWorkload(ds, tables, tableSize, args.getBool("hot", false))
                        .run(args.getInt("threads", 8), args.getInt("seconds", 30));
                case "monitor" -> new InnodbMonitor(jdbc).report();
                default -> log.info("""

                        Commands:
                          prepare --tables=4 --table-size=100000       sbtest1..N テーブル作成 + ロード
                          run     --threads=8 --seconds=30 [--hot=true]  oltp_read_write 負荷実行
                          monitor                                      buffer pool/ロック/redo 指標を出力
                        """);
            }
        }
    }

    /**
     * JDBC URL が指すデータベースがなければ作る。使えれば true。
     *
     * <p>URL から DB 名を外してサーバにだけ接続し、{@code CREATE DATABASE IF NOT EXISTS} を実行する。
     * MySQL は<b>権限のない DB に対しても {@code Unknown database} を返す</b>(存在を隠す) —
     * そのため「ない」と「見えない」が同じエラーに見えるので、どちらもここで拾って伝える。
     */
    private boolean ensureDatabase(String url, String user, String pass) {
        java.util.regex.Matcher m =
                java.util.regex.Pattern.compile("^(jdbc:mysql://[^/]+)/([^?]+)(\\?.*)?$").matcher(url);
        if (!m.matches()) {
            log.warn("JDBC URL から DB 名を読めませんでした — そのまま接続を試みます: {}", url);
            return true;
        }
        String serverUrl = m.group(1) + "/" + (m.group(3) == null ? "" : m.group(3));
        String db = m.group(2);
        try (java.sql.Connection c = java.sql.DriverManager.getConnection(serverUrl, user, pass);
             java.sql.Statement st = c.createStatement()) {
            try (java.sql.ResultSet rs = st.executeQuery(
                    "SELECT count(*) FROM information_schema.schemata WHERE schema_name = '" + db + "'")) {
                if (rs.next() && rs.getInt(1) == 1) return true;
            }
            log.info("データベース {} がありません — 作成します。", db);
            st.executeUpdate("CREATE DATABASE `" + db + "` CHARACTER SET utf8mb4");
            log.info("作成しました。データは sysbench バイナリが投入します:");
            log.info("  sysbench oltp_read_write --mysql-user={} --mysql-password=*** --mysql-db={} \\", user, db);
            log.info("    --tables=4 --table-size=1000000 prepare");
            return true;
        } catch (Exception e) {
            log.error("データベース {} を準備できませんでした: {}", db, e.getMessage());
            log.error("  MySQL が起動しているか、アカウント {} に CREATE 権限があるか確認してください。", user);
            log.error("  一度に揃えるには: ./scripts/restore-lab.sh --mysql");
            return false;
        }
    }
}
