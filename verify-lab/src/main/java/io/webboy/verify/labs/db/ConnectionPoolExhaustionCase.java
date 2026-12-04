package io.webboy.verify.labs.db;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.sql.Connection;
import java.sql.SQLException;
import java.sql.SQLTransientConnectionException;
import java.util.ArrayList;
import java.util.List;

@Component
public class ConnectionPoolExhaustionCase extends VerificationCase {

    private static final int POOL_SIZE = 2;
    private static final long CONNECTION_TIMEOUT_MILLIS = 500L;

    private final String jdbcUrl;
    private final String username;
    private final String password;

    public ConnectionPoolExhaustionCase(
            @Value("${spring.datasource.url}") String jdbcUrl,
            @Value("${spring.datasource.username:sa}") String username,
            @Value("${spring.datasource.password:}") String password) {
        this.jdbcUrl = jdbcUrl;
        this.username = username;
        this.password = password;
    }

    @Override
    public String id() {
        return "DB-02";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "コネクションプールが枯渇すると、アプリケーションはどう動作しますか?";
    }

    @Override
    public String claim() {
        return "待機して connectionTimeout を過ぎると SQLTransientConnectionException で失敗する — 無限待機ではない";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        HikariConfig config = new HikariConfig();
        config.setJdbcUrl(jdbcUrl);
        config.setUsername(username);
        config.setPassword(password);
        config.setMaximumPoolSize(POOL_SIZE);
        config.setConnectionTimeout(CONNECTION_TIMEOUT_MILLIS);
        config.setPoolName("exhaustion-demo");
        config.setInitializationFailTimeout(-1);

        List<Connection> held = new ArrayList<>();
        try (HikariDataSource pool = new HikariDataSource(config)) {
            for (int i = 0; i < POOL_SIZE; i++) {
                held.add(pool.getConnection());
            }

            long began = System.nanoTime();
            String outcome;
            String exceptionType = "-";
            try (Connection extra = pool.getConnection()) {
                outcome = "取得成功 (想定外) " + extra.isValid(1);
            } catch (SQLTransientConnectionException e) {
                outcome = "SQLTransientConnectionException";
                exceptionType = e.getClass().getName();
            } catch (SQLException e) {
                outcome = "SQLException";
                exceptionType = e.getClass().getName();
            }
            long waitedMillis = (System.nanoTime() - began) / 1_000_000L;

            held.get(0).close();
            boolean recovered;
            try (Connection afterRelease = pool.getConnection()) {
                recovered = afterRelease.isValid(1);
            }

            evidence.fact("プールの最大サイズ", POOL_SIZE);
            evidence.fact("connectionTimeout(ms)", CONNECTION_TIMEOUT_MILLIS);
            evidence.fact("超過リクエストの結果", outcome);
            evidence.fact("例外の型", exceptionType);
            evidence.fact("実際の待ち時間(ms)", waitedMillis);
            evidence.fact("コネクション返却後の再取得", recovered);

            evidence.expectEquals("プールが枯渇するとタイムアウト例外で失敗する",
                    "SQLTransientConnectionException", outcome);
            evidence.expect("connectionTimeout 付近で失敗する (無限待機ではない)",
                    waitedMillis >= CONNECTION_TIMEOUT_MILLIS - 100 && waitedMillis < CONNECTION_TIMEOUT_MILLIS + 2_000);
            evidence.expect("コネクションを返却すればすぐ回復する", recovered);

            evidence.note("プール枯渇の実際の原因の大半は「プールが小さいから」ではなく「コネクションを長く握っているから」だ — "
                    + "OSIV、トランザクション内の外部 API 呼び出し、REQUIRES_NEW のネストが代表例である。");
            evidence.note("監視指標: hikaricp_connections_pending, hikaricp_connections_acquire_seconds (Micrometer).");
            evidence.note("コネクションタイムアウトはスレッドプール枯渇に波及し、最終的に全体障害になる — バルクヘッドで隔離すべき理由である。");
        } finally {
            for (Connection connection : held) {
                try {
                    connection.close();
                } catch (SQLException ignored) {
                    // クリーンアップ段階
                }
            }
        }
    }
}
