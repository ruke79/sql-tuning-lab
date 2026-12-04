package com.tuninglab.tpcds;

import com.tuninglab.common.Args;
import com.tuninglab.common.DataFiles;
import com.tuninglab.common.DataSources;
import com.tuninglab.common.DelimitedFileLoader;
import com.tuninglab.common.Dialect;
import com.tuninglab.common.QueryResourceRunner;
import com.tuninglab.common.SchemaCheck;
import com.tuninglab.common.SqlScriptRunner;
import com.tuninglab.common.Statistics;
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

import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * TPC-DS (OLAP / DW) チューニング演習 CLI.
 *
 * 使用例)
 *   ./gradlew :tpcds:bootRun --args="schema   --db=postgres"
 *   ./gradlew :tpcds:bootRun --args="generate --sales=1000000 --dir=./data/tpcds"
 *   ./gradlew :tpcds:bootRun --args="load     --db=postgres --dir=./data/tpcds"
 *   ./gradlew :tpcds:bootRun --args="index    --db=postgres"
 *   ./gradlew :tpcds:bootRun --args="run      --db=postgres --explain=true"
 */
@SpringBootApplication(exclude = DataSourceAutoConfiguration.class)
public class TpcdsApplication implements CommandLineRunner {

    private static final Logger log = LoggerFactory.getLogger(TpcdsApplication.class);

    // ロード順(ディメンション → ファクト) : table -> column count
    private static final Map<String, Integer> TABLES = new LinkedHashMap<>();
    static {
        TABLES.put("date_dim", 28);
        TABLES.put("item", 22);
        TABLES.put("store", 29);
        TABLES.put("customer_address", 13);
        TABLES.put("customer_demographics", 9);
        TABLES.put("household_demographics", 5);
        TABLES.put("customer", 18);
        TABLES.put("promotion", 19);
        TABLES.put("store_sales", 23);
    }

    private final Environment env;

    public TpcdsApplication(Environment env) {
        this.env = env;
    }

    public static void main(String[] args) {
        System.exit(SpringApplication.exit(SpringApplication.run(TpcdsApplication.class, args)));
    }

    @Override
    public void run(String... rawArgs) throws Exception {
        Args args = new Args(rawArgs);
        String db = args.get("db", "postgres");

        switch (args.command()) {
            case "generate" -> {
                long sales = (long) args.getDouble("sales", 1_000_000);
                Path dir = Path.of(args.get("dir", "./data/tpcds"));
                new TpcdsDataGenerator(sales, dir).generateAll();
            }
            case "schema" -> withJdbc(db, jdbc ->
                    new SqlScriptRunner(jdbc).run(new ClassPathResource("sql/schema-" + db + ".sql")));
            case "index" -> withJdbc(db, jdbc -> {
                if (!SchemaCheck.ready(jdbc, dialect(db), TABLES.keySet(), "tpcds", db, "store_sales")) {
                    return;
                }
                log.warn("注意: このコマンドは「インデックス作成」と「統計更新(ANALYZE)」を同時に行う。");
                log.warn("      2つの効果を分離するには、analyze コマンドで統計だけを先に更新して測定すること。");
                new SqlScriptRunner(jdbc).run(new ClassPathResource("sql/indexes-" + db + ".sql"));
            });
            case "analyze" -> withJdbc(db, jdbc ->
                    Statistics.analyze(jdbc, dialect(db), TABLES.keySet()));
            case "vacuum" -> withJdbc(db, jdbc ->
                    Statistics.vacuumAnalyze(jdbc, dialect(db), TABLES.keySet()));
            case "load" -> {
                Path dir = Path.of(args.get("dir", "./data/tpcds"));
                int batch = args.getInt("batch", 5000);
                withJdbc(db, jdbc -> {
                    DelimitedFileLoader loader = new DelimitedFileLoader(jdbc, dialect(db), '|', batch);
                    TABLES.forEach((table, cols) -> {
                        // dsdgen -parallel で分割された store_sales_1_4.dat のようなファイルもすべてロード
                        List<Path> files = DataFiles.findDat(dir, table);
                        if (files.isEmpty()) {
                            log.warn("Skip {} (no {}*.dat in {})", table, table, dir);
                            return;
                        }
                        long rows = 0;
                        for (Path file : files) {
                            rows += loader.load(file, table, cols);
                        }
                        if (files.size() > 1) {
                            log.info("{} <- {} rows total from {} files", table, rows, files.size());
                        }
                    });
                });
            }
            case "run" -> {
                String query = args.get("query", null);
                int warmup = args.getInt("warmup", 1);
                int iterations = args.getInt("iterations", 3);
                boolean explain = args.getBool("explain", false);
                withJdbc(db, jdbc -> {
                    if (!SchemaCheck.ready(jdbc, dialect(db), TABLES.keySet(),
                            "tpcds", db, "store_sales")) {
                        return;
                    }
                    new QueryResourceRunner(jdbc, dialect(db), "classpath:queries/*.sql")
                            .runAll(query, warmup, iterations, explain);
                });
            }
            default -> log.info("""

                    Commands:
                      generate --sales=1000000 --dir=./data/tpcds   サンプルデータ(.dat)生成
                      schema   --db=postgres|mysql                  スキーマ作成(DROP 後に再作成)
                      load     --db=postgres|mysql --dir=...        データロード (dsdgen .dat にも対応)
                      analyze  --db=postgres|mysql                  統計のみ更新 (インデックス効果と分離して測定する用)
                      vacuum   --db=postgres|mysql                  VACUUM ANALYZE (統計 + visibility map)
                      index    --db=postgres|mysql                  インデックス作成 + 統計更新
                      run      --db=... [--query=q03_brand_by_year] [--warmup=1] [--iterations=3] [--explain=true]
                    """);
        }
    }

    private Dialect dialect(String db) {
        return "mysql".equals(db) ? Dialect.MYSQL : Dialect.POSTGRES;
    }

    private void withJdbc(String db, java.util.function.Consumer<JdbcTemplate> work) {
        String prefix = "tpcds.datasource." + db + ".";
        try (HikariDataSource ds = DataSources.create(
                env.getRequiredProperty(prefix + "url"),
                env.getRequiredProperty(prefix + "username"),
                env.getRequiredProperty(prefix + "password"), 4)) {
            work.accept(new JdbcTemplate(ds));
        }
    }
}
