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
import java.util.concurrent.atomic.AtomicLong;

/**
 * Q40 · Q73 — 無停止スキーマ変更の「無停止」が崩れる箇所。
 *
 * <p>{@code MSA-05} は Expand/Contract の<b>論理的な段階</b>がそれぞれロールバック可能かを見る。
 * このケースはその段階を実際に実行するときの<b>ロックコスト</b>を測る。H2 では DDL が即座に
 * 終わってしまい観測できなかった部分だ。
 *
 * <ul>
 *   <li>定数デフォルト値の ADD COLUMN はカタログを書き換えるだけで即座に終わる(PostgreSQL 11+)</li>
 *   <li>型変更はテーブルを再書き込みする — 行数に比例する</li>
 *   <li>DDL がロックを待つ間、<b>その後ろに並んだ普通の SELECT まで止まる</b></li>
 * </ul>
 */
@Component
public class DdlLockCase extends VerificationCase {

    private static final int ROWS = 200_000;
    private static final long READER_HOLD_MILLIS = 2_000L;

    private final DataSource dataSource;
    private final JdbcTemplate jdbc;

    public DdlLockCase(DataSource dataSource, JdbcTemplate jdbc) {
        this.dataSource = dataSource;
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-11";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "無停止スキーマ変更と言いましたが、実際に何がサービスを止めるのですか?";
    }

    @Override
    public String claim() {
        return "定数デフォルト値のカラム追加は即座に終わるが、型変更はテーブルを再書き込みする。そして DDL がロックを待つ間、その後ろに並んだ一般の SELECT まで止まるので、長いトランザクションが走る時間帯の DDL はそれ自体が障害だ";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // 所要時間と待ち時間はマシン・タイミングに左右される
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        jdbc.execute("DROP TABLE IF EXISTS ddl_demo");
        jdbc.execute("CREATE TABLE ddl_demo (id int PRIMARY KEY, v int)");
        jdbc.update("INSERT INTO ddl_demo SELECT g, g FROM generate_series(1, " + ROWS + ") g");

        long addColumnMillis = timed(() ->
                jdbc.execute("ALTER TABLE ddl_demo ADD COLUMN grade int NOT NULL DEFAULT 7"));
        long rewriteMillis = timed(() ->
                jdbc.execute("ALTER TABLE ddl_demo ALTER COLUMN v TYPE bigint"));

        Blocking blocking = measureLockQueue();

        evidence.fact("行数", ROWS);
        evidence.fact("ADD COLUMN (定数デフォルト値) の所要時間(ms)", addColumnMillis);
        evidence.fact("ALTER COLUMN TYPE int→bigint (再書き込み) の所要時間(ms)", rewriteMillis);
        evidence.fact("先行する読み取りトランザクションがテーブルを掴んでいた時間(ms)", READER_HOLD_MILLIS);
        evidence.fact("DDL の後ろに並んだ一般 SELECT の待ち時間(ms)", blocking.selectWaitMillis);
        evidence.fact("その SELECT が読んだ行数", blocking.rowsRead);

        evidence.expect("定数デフォルト値のカラム追加は行数に関係なく即座に終わる", addColumnMillis < 1_000);
        evidence.expectFlaky("型変更は再書き込みなのでカラム追加より時間がかかる", rewriteMillis > addColumnMillis);
        evidence.expectFlaky("DDL がロックを待つ間、後から来た SELECT も一緒に止まる",
                blocking.selectWaitMillis >= READER_HOLD_MILLIS / 2);
        evidence.expect("止まっていた SELECT はロックが解けた後に正常に完了する", blocking.rowsRead == ROWS);

        jdbc.execute("DROP TABLE IF EXISTS ddl_demo");

        evidence.note("PostgreSQL 11 から、定数デフォルト値の ADD COLUMN は既存行に触れない(カタログにだけ記録)。10 以下では全行の再書き込みだったので「バージョンによって答えが違う」質問だ。");
        evidence.note("最も危険なのは DDL 自体の実行時間ではなくロックキューだ。ACCESS EXCLUSIVE を待つ DDL はその後ろのすべての取得を一緒に止めるので、長いトランザクション・長時間の取得が走る時間帯を避け、lock_timeout を短く設定して「取れなければ諦めて再試行」させる。");
        evidence.note("インデックスは CREATE INDEX CONCURRENTLY で作れば書き込みを止めない。その代わり失敗時に無効なインデックスが残るので pg_index.indisvalid の確認が必要だ。");
        evidence.note("MSA-05 が検証する Expand/Contract の各段階は論理的にはロールバック可能だが、このケースが示すように「実行時点」は別に選ばなければならない — 手順とタイミングは別問題だ。");
    }

    /**
     * 読み取りトランザクション → DDL → 一般 SELECT の順にかけてロックキューを作る。
     * PostgreSQL のロックキューは FIFO なので、ACCESS EXCLUSIVE を待つ DDL の後ろの SELECT も一緒に止まる。
     */
    private Blocking measureLockQueue() throws Exception {
        CountDownLatch readerStarted = new CountDownLatch(1);
        CountDownLatch ddlRequested = new CountDownLatch(1);
        CountDownLatch finished = new CountDownLatch(2);
        AtomicLong ignored = new AtomicLong();

        Thread reader = daemon("ddl-reader", () -> {
            try (Connection connection = dataSource.getConnection()) {
                connection.setAutoCommit(false);
                query(connection, "SELECT count(*) FROM ddl_demo");
                readerStarted.countDown();
                Thread.sleep(READER_HOLD_MILLIS);
                connection.commit();
            } finally {
                finished.countDown();
            }
        });

        Thread ddl = daemon("ddl-writer", () -> {
            try (Connection connection = dataSource.getConnection()) {
                connection.setAutoCommit(true);
                readerStarted.await(5, TimeUnit.SECONDS);
                connection.createStatement().execute("SET lock_timeout = 15000");
                ddlRequested.countDown();
                long began = System.nanoTime();
                connection.createStatement().execute("ALTER TABLE ddl_demo ADD COLUMN tail int");
                ignored.set((System.nanoTime() - began) / 1_000_000L);
            } finally {
                finished.countDown();
            }
        });

        reader.start();
        ddl.start();
        ddlRequested.await(5, TimeUnit.SECONDS);
        Thread.sleep(300);   // DDL が実際にロックキューに入る時間を与える

        long began = System.nanoTime();
        long rows;
        try (Connection connection = dataSource.getConnection()) {
            connection.createStatement().execute("SET lock_timeout = 15000");
            rows = query(connection, "SELECT count(*) FROM ddl_demo");
        }
        long waited = (System.nanoTime() - began) / 1_000_000L;

        finished.await(20, TimeUnit.SECONDS);
        return new Blocking(waited, rows);
    }

    private long query(Connection connection, String sql) throws SQLException {
        try (var statement = connection.createStatement();
             var rs = statement.executeQuery(sql)) {
            rs.next();
            return rs.getLong(1);
        }
    }

    private Thread daemon(String name, ThrowingRunnable work) {
        Thread thread = new Thread(() -> {
            try {
                work.run();
            } catch (Exception e) {
                Thread.currentThread().interrupt();
            }
        }, name);
        thread.setDaemon(true);
        return thread;
    }

    private long timed(Runnable work) {
        long began = System.nanoTime();
        work.run();
        return (System.nanoTime() - began) / 1_000_000L;
    }

    private interface ThrowingRunnable {
        void run() throws Exception;
    }

    private record Blocking(long selectWaitMillis, long rowsRead) {}
}
