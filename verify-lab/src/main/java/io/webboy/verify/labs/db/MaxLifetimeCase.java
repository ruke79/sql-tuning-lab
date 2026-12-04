package io.webboy.verify.labs.db;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.sql.Connection;
import java.sql.SQLException;

/**
 * Q16 · Q17 — maxLifetime はなぜ「DB が切断する時間より短く」なければならないのか。
 *
 * <p>DB(または経路上のファイアウォール)が先に切断したコネクションを、プールが「まだ生きている」と信じて保持し続けると、
 * 次にそれを借りたリクエストが<b>原因の分かりにくい通信エラー</b>で落ちる。ここでは PostgreSQL の
 * {@code idle_session_timeout} でサーバーが先に切断する状況を作り、そのエラーを実際に再現する。
 */
@Component
public class MaxLifetimeCase extends VerificationCase {

    private static final long SERVER_IDLE_TIMEOUT_MILLIS = 1_500L;

    private final String jdbcUrl;
    private final String username;
    private final String password;

    public MaxLifetimeCase(
            @Value("${spring.datasource.url}") String jdbcUrl,
            @Value("${spring.datasource.username:verifylab}") String username,
            @Value("${spring.datasource.password:verifylab}") String password) {
        this.jdbcUrl = jdbcUrl;
        this.username = username;
        this.password = password;
    }

    @Override
    public String id() {
        return "DB-17";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "HikariCP の maxLifetime は DB の設定とどう連動させるべきですか？";
    }

    @Override
    public String claim() {
        return "DB や経路上の機器が先に切断したコネクションをプールが保持していると、次のリクエストが原因不明の通信エラーで落ちる。maxLifetime をサーバーのタイムアウトより短くすればプールが先に破棄するので、そのエラーは消える";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // タイミングに左右される
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        String rawAfterKill = rawConnectionAfterServerKill();
        Pooled tooLong = attempt(30_000L);    // サーバーが先に切断する設定
        Pooled shortEnough = attempt(700L);   // プールが先に破棄する設定

        evidence.fact("サーバー側 idle_session_timeout(ms)", SERVER_IDLE_TIMEOUT_MILLIS);
        evidence.fact("プールなしで死んだコネクションをそのまま使った結果", rawAfterKill);
        evidence.fact("[maxLifetime 30秒 = サーバーより長い] 再利用の結果", tooLong.outcome);
        evidence.fact("[maxLifetime 30秒] 物理コネクションが入れ替わったか", tooLong.replaced);
        evidence.fact("[maxLifetime 0.7秒 = サーバーより短い] 再利用の結果", shortEnough.outcome);
        evidence.fact("[maxLifetime 0.7秒] 物理コネクションが入れ替わったか", shortEnough.replaced);

        evidence.expect("サーバーが先に切断したコネクションを検証なしで使うと、リクエストが通信エラーで落ちる",
                !rawAfterKill.equals("正常"));
        evidence.expectEquals("プールは貸出時の検証により、そのエラーをアプリケーションに見せない",
                "正常", tooLong.outcome);
        evidence.expect("代わりに死んだコネクションが黙って破棄され、新しい物理コネクションに入れ替わる", tooLong.replaced);
        evidence.expectEquals("maxLifetime を短くすれば、そもそも死んだコネクションを持たない",
                "正常", shortEnough.outcome);

        evidence.note("プールが「エラーを見せない」ことは「問題がない」という意味ではない。死んだコネクションを毎回作り直す分だけ遅延と負荷が生じ、貸出時の検証すら通過してしまう微妙なタイミング(検証直後にサーバーが切断する場合)ではそのまま失敗する。");
        evidence.note("HikariCP は maxLifetime に数 % のばらつきを持たせ、すべてのコネクションが同時に破棄されるのを避けている — その部分は任せてよい。");
        evidence.note("実務でより怖いのは DB ではなく経路上の NLB・ファイアウォールだ。DB の設定だけを見て安心せず、「経路上で最も短いタイムアウト」を基準にする。");
        evidence.note("保険として keepaliveTime を有効にすると、アイドルコネクションに定期的に軽い検証を送り、経路が生きているように見せられる。ただし対症療法であり、根本は maxLifetime の側だ。");
        evidence.note("このケースはサーバー側の idle_session_timeout で「先に切断する側」を作った。実際の障害では、このタイムアウトは DB の wait_timeout か LB のアイドルタイムアウトである。");
    }

    /** プールなしで(=検証なしで)サーバーが切断したコネクションをそのまま使ったときにアプリケーションが見るエラー。 */
    private String rawConnectionAfterServerKill() throws Exception {
        try (Connection connection = java.sql.DriverManager.getConnection(jdbcUrl, username, password)) {
            connection.createStatement().execute("SET idle_session_timeout = " + SERVER_IDLE_TIMEOUT_MILLIS);
            connection.createStatement().execute("SELECT 1");
            Thread.sleep(SERVER_IDLE_TIMEOUT_MILLIS + 1_500);   // サーバーがセッションを切断する
            try {
                connection.createStatement().execute("SELECT 1");
                return "正常";
            } catch (SQLException e) {
                return e.getClass().getSimpleName() + " (SQLState=" + e.getSQLState() + ")";
            }
        }
    }

    /** コネクションを1つ借りて返却し、サーバーのタイムアウトより長く放置した後、再び借りて使う。 */
    private Pooled attempt(long maxLifetimeMillis) throws Exception {
        HikariConfig config = new HikariConfig();
        config.setJdbcUrl(jdbcUrl);
        config.setUsername(username);
        config.setPassword(password);
        config.setMaximumPoolSize(1);
        config.setMinimumIdle(1);
        config.setMaxLifetime(maxLifetimeMillis);
        config.setConnectionTimeout(3_000);
        config.setPoolName("maxlifetime-" + maxLifetimeMillis);
        // 返却時の検証を切り、「死んだコネクションをそのまま貸し出す」状況を作る
        config.setConnectionTestQuery(null);
        config.setInitializationFailTimeout(-1);

        try (HikariDataSource pool = new HikariDataSource(config)) {
            long firstPid;
            try (Connection connection = pool.getConnection()) {
                connection.createStatement().execute(
                        "SET idle_session_timeout = " + SERVER_IDLE_TIMEOUT_MILLIS);
                firstPid = backendPid(connection);
            }

            Thread.sleep(SERVER_IDLE_TIMEOUT_MILLIS + 1_200);   // サーバーが切断する時間を与える

            try (Connection reused = pool.getConnection()) {
                long secondPid = backendPid(reused);
                return new Pooled("正常", firstPid != secondPid);
            } catch (SQLException e) {
                return new Pooled(e.getClass().getSimpleName() + " (SQLState=" + e.getSQLState() + ")", true);
            }
        }
    }

    /** サーバー側のプロセス ID — 値が変われば物理コネクションが入れ替わったということだ。 */
    private long backendPid(Connection connection) throws SQLException {
        try (var rs = connection.createStatement().executeQuery("SELECT pg_backend_pid()")) {
            rs.next();
            return rs.getLong(1);
        }
    }

    private record Pooled(String outcome, boolean replaced) {}
}
