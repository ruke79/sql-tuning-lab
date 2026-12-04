package io.webboy.verify.labs.db;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.sql.Connection;
import java.util.ArrayList;
import java.util.List;

/**
 * Q122 (Q13・Q18 の延長) — サーバーレスでコネクションが爆発する理由。
 *
 * <p>Lambda のような短命な実行環境が並列に立ち上がると、インスタンス数だけコネクションが同時に開く。
 * アプリケーション側のプールサイズとは関係なく<b>サーバー側の上限</b>が先にかかり、PostgreSQL は
 * コネクションがプロセスなのでこの上限が実在する。ロール単位の上限でその瞬間を再現する。
 */
@Component
public class ServerConnectionLimitCase extends VerificationCase {

    private static final String LIMITED_ROLE = "verify_limited_app";
    private static final int ROLE_LIMIT = 3;
    private static final int CONCURRENT_LAMBDAS = 6;

    private final JdbcTemplate jdbc;
    private final String jdbcUrl;

    public ServerConnectionLimitCase(JdbcTemplate jdbc,
                                     @Value("${spring.datasource.url}") String jdbcUrl) {
        this.jdbc = jdbc;
        this.jdbcUrl = jdbcUrl;
    }

    @Override
    public String id() {
        return "DB-25";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "サーバーレス(Lambda)を導入するときの落とし穴は何ですか?";
    }

    @Override
    public String claim() {
        return "一般のアプリケーションサーバーはコネクションプールで接続を再利用するが、サーバーレスはインスタンスごとに新しく接続するので、同時実行数だけコネクションが開き DB の最大接続数を先に使い切る。このとき失敗はアプリケーションではなくサーバーが拒否する形で現れ、解決はプールサイズの調整ではなく RDS Proxy のような仲介層だ";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) {
        if (!prepareRole(evidence)) {
            return;
        }

        List<Connection> opened = new ArrayList<>();
        try {
            String serverLimit = jdbc.queryForObject("SHOW max_connections", String.class);
            String rejection = "(拒否なし)";
            int succeeded = 0;

            for (int lambda = 0; lambda < CONCURRENT_LAMBDAS; lambda++) {
                try {
                    // サーバーレスインスタンス 1 つ = プール 1 つ = コネクション 1 本
                    HikariConfig config = new HikariConfig();
                    config.setJdbcUrl(jdbcUrl);
                    config.setUsername(LIMITED_ROLE);
                    config.setPassword("verifylab");
                    config.setMaximumPoolSize(1);
                    config.setConnectionTimeout(2_000);
                    config.setPoolName("lambda-" + lambda);
                    config.setInitializationFailTimeout(-1);

                    HikariDataSource pool = new HikariDataSource(config);
                    Connection connection = pool.getConnection();
                    connection.createStatement().execute("SELECT 1");
                    opened.add(connection);
                    succeeded++;
                } catch (Exception e) {
                    Throwable root = e;
                    while (root.getCause() != null) {
                        root = root.getCause();
                    }
                    rejection = root.getClass().getSimpleName() + ": "
                            + String.valueOf(root.getMessage()).replaceAll("\\s+", " ").trim();
                }
            }

            evidence.fact("サーバーの max_connections", serverLimit);
            evidence.fact("ロール単位の上限(CONNECTION LIMIT)", ROLE_LIMIT);
            evidence.fact("同時に立ち上がったサーバーレスインスタンス数", CONCURRENT_LAMBDAS);
            evidence.fact("接続に成功したインスタンス数", succeeded);
            evidence.fact("拒否メッセージ", rejection);

            evidence.expectEquals("上限の数だけ接続に成功する", ROLE_LIMIT, succeeded);
            evidence.expect("残りはアプリケーションではなくサーバーが拒否する",
                    rejection.contains("too many connections"));
        } finally {
            opened.forEach(connection -> {
                try {
                    connection.close();
                } catch (Exception ignored) {
                    // 後片付けの失敗は判定に影響しない
                }
            });
            cleanUp();
        }

        evidence.note("PostgreSQL はコネクション 1 本がプロセス 1 つなのでメモリコストが大きい。MySQL はスレッドなので比較的軽いが、どちらでも「アプリのプールサイズ × インスタンス数」がサーバーの上限を超えれば同じ結果になる。");
        evidence.note("解決はアプリケーション側のプールを減らすことではなく、仲介層(RDS Proxy・PgBouncer)を置いてコネクションを多重化することだ。サーバーレスでは、そもそも接続という概念のないストア(DynamoDB)を使う設計変更も選択肢だ。");
        evidence.note("この失敗は DB-02 のプール枯渇と症状が似て見えるが、原因が違う。DB-02 は「アプリのプールが空になった」で、これは「サーバーがもう受け付けない」だ — 前者はプールサイズを増やせば緩和されるが、後者は増やすほど悪化する。");
        evidence.note("Micrometer でアプリ側のメトリクスだけを見ていると、この状況は見えない。DB 側の pg_stat_activity のコネクション数も一緒に監視する必要がある。");
    }

    private boolean prepareRole(Evidence evidence) {
        try {
            dropRole();
            jdbc.execute("CREATE ROLE " + LIMITED_ROLE + " LOGIN PASSWORD 'verifylab' CONNECTION LIMIT " + ROLE_LIMIT);
            jdbc.execute("GRANT CONNECT ON DATABASE verifylab TO " + LIMITED_ROLE);
            return true;
        } catch (Exception e) {
            evidence.fact("準備の失敗", e.getClass().getSimpleName() + ": " + String.valueOf(e.getMessage()).replaceAll("\\s+", " "));
            evidence.expectFlaky("ロール作成権限が必要だ — このアカウントにはない", false);
            return false;
        }
    }

    private void cleanUp() {
        dropRole();
    }

    /** 付与した権限を先に取り消さないとロールは消せない — GRANT が残っていると DROP ROLE が拒否される。 */
    private void dropRole() {
        try {
            jdbc.execute("REVOKE ALL ON DATABASE verifylab FROM " + LIMITED_ROLE);
        } catch (Exception ignored) {
            // ロールがなければ取り消すものもない
        }
        try {
            jdbc.execute("DROP ROLE IF EXISTS " + LIMITED_ROLE);
        } catch (Exception ignored) {
            // 残っていても次の実行で作り直す
        }
    }
}
