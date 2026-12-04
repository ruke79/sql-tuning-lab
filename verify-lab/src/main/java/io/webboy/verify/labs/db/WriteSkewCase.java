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

/**
 * Q97 拡張 — ロックをかけずに防げる 3 つ目の選択肢が SERIALIZABLE である。
 *
 * <p>write skew(書き込みスキュー): 2 つのトランザクションがそれぞれ「条件を確認して」別々の行を更新するが、
 * 合わせると不変条件が崩れる現象。2 つのトランザクションが同じ行に触れないため、
 * 楽観的ロック(バージョン衝突)でも REPEATABLE READ でも捕まえられない。
 *
 * <p>H2 では検証できなかったケースである。PostgreSQL の SERIALIZABLE は SSI(Serializable Snapshot
 * Isolation) の実装なので、このパターンを実際に検出して片方を 40001 で打ち切る。
 */
@Component
public class WriteSkewCase extends VerificationCase {

    private final DataSource dataSource;
    private final JdbcTemplate jdbc;

    public WriteSkewCase(DataSource dataSource, JdbcTemplate jdbc) {
        this.dataSource = dataSource;
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-09";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "「当直は最低 1 名」のような不変条件を、並行実行下でどう守りますか?";
    }

    @Override
    public String claim() {
        return "別々の行を更新する write skew は REPEATABLE READ でも楽観的ロックでも防げない — SERIALIZABLE なら片方が 40001 で取り消され、不変条件が守られる";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        Result repeatableRead = runPair(Connection.TRANSACTION_REPEATABLE_READ);
        Result serializable = runPair(Connection.TRANSACTION_SERIALIZABLE);

        evidence.fact("[REPEATABLE READ] 失敗したトランザクション数", repeatableRead.failures);
        evidence.fact("[REPEATABLE READ] 発生したエラー", repeatableRead.error);
        evidence.fact("[REPEATABLE READ] 最終的な当直人数", repeatableRead.remainingOnDuty);
        evidence.fact("[SERIALIZABLE] 失敗したトランザクション数", serializable.failures);
        evidence.fact("[SERIALIZABLE] 発生したエラー", serializable.error);
        evidence.fact("[SERIALIZABLE] 最終的な当直人数", serializable.remainingOnDuty);

        evidence.expectEquals("REPEATABLE READ では両方コミットされ、不変条件が崩れる(当直 0 名)",
                0, repeatableRead.remainingOnDuty);
        evidence.expectEquals("SERIALIZABLE では片方が取り消され、当直 1 名が残る",
                1, serializable.remainingOnDuty);
        evidence.expect("SERIALIZABLE の取り消しは直列化失敗(40001)である",
                serializable.error.contains("40001"));

        jdbc.execute("DROP TABLE IF EXISTS oncall_demo");

        evidence.note("write skew は「同じ行に触れない」ので、行単位のロックでもバージョン列でも捕まらない。読んだものと書いたものの依存関係を追跡する SSI でなければ捕まらない。");
        evidence.note("代償はリトライである。SERIALIZABLE は衝突を防ぐのではなく「誤った結果の代わりに 40001 を返す」 — アプリケーションに必ずリトライループが必要だ(DB-07 と同じ原則)。");
        evidence.note("ロックで解く代替案は、条件を 1 行に集約することだ(当直人数のカウンタ行を SELECT FOR UPDATE)。設計で write skew 自体をなくす方が安い。");
        evidence.note("MySQL InnoDB の SERIALIZABLE は SSI ではなく全 SELECT をロックする方式なので、性能特性がまったく異なる — 製品を変えたら測り直す必要がある。");
    }

    /** 2 つのトランザクションがそれぞれ「当直が 2 名いるから自分は抜けてよい」と判断し、別々の行をオフにする。 */
    private Result runPair(int isolationLevel) throws Exception {
        jdbc.execute("DROP TABLE IF EXISTS oncall_demo");
        jdbc.execute("CREATE TABLE oncall_demo (name text PRIMARY KEY, on_duty boolean NOT NULL)");
        jdbc.update("INSERT INTO oncall_demo VALUES ('alice', true), ('bob', true)");

        CountDownLatch bothRead = new CountDownLatch(2);
        CountDownLatch done = new CountDownLatch(2);
        AtomicInteger failures = new AtomicInteger();
        AtomicReference<String> error = new AtomicReference<>("-");

        Thread a = worker("alice", isolationLevel, bothRead, done, failures, error);
        Thread b = worker("bob", isolationLevel, bothRead, done, failures, error);
        a.start();
        b.start();
        done.await(20, TimeUnit.SECONDS);
        a.join(2_000);
        b.join(2_000);

        Long remaining = jdbc.queryForObject("SELECT count(*) FROM oncall_demo WHERE on_duty", Long.class);
        return new Result(failures.get(), error.get(), remaining == null ? -1 : remaining.intValue());
    }

    private Thread worker(String name, int isolationLevel, CountDownLatch bothRead, CountDownLatch done,
                          AtomicInteger failures, AtomicReference<String> error) {
        Thread thread = new Thread(() -> {
            try (Connection connection = dataSource.getConnection()) {
                connection.setAutoCommit(false);
                connection.setTransactionIsolation(isolationLevel);

                // 1) 条件確認: 当直が 2 名なら自分は抜けてよい
                int onDuty;
                try (var ps = connection.prepareStatement("SELECT count(*) FROM oncall_demo WHERE on_duty");
                     var rs = ps.executeQuery()) {
                    rs.next();
                    onDuty = rs.getInt(1);
                }

                // 2) 両トランザクションが「確認」を終えてから、それぞれ書き込みに進む
                bothRead.countDown();
                bothRead.await(5, TimeUnit.SECONDS);

                if (onDuty >= 2) {
                    try (var ps = connection.prepareStatement("UPDATE oncall_demo SET on_duty = false WHERE name = ?")) {
                        ps.setString(1, name);
                        ps.executeUpdate();
                    }
                }
                connection.commit();
            } catch (SQLException e) {
                failures.incrementAndGet();
                error.set(e.getClass().getSimpleName() + " (SQLState=" + e.getSQLState() + ")");
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            } finally {
                done.countDown();
            }
        }, "skew-" + name);
        thread.setDaemon(true);
        return thread;
    }

    private record Result(int failures, String error, int remainingOnDuty) {}
}
