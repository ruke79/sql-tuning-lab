package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import javax.sql.DataSource;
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
 * Q61 · Q100 — 冪等性の根拠をアプリケーションのメモリではなく DB 制約に移す。
 *
 * <p>{@code RES-01} は同じ命題を {@code ConcurrentHashMap} で検証する。それは
 * <b>単一プロセス内でのみ</b>有効な保証なので、原本リポジトリの「正直な告知」文書({@code docs/02-*.md})§5 に限界として記した。
 * PostgreSQL が入ったことで、その限界を実際に埋められるようになった — 異なるコネクション 20 本が
 * 同時に同じ冪等キーで入ってきても、ユニーク制約がちょうど 1 件だけを通す。
 */
@Component
public class UniqueConstraintIdempotencyCase extends VerificationCase {

    private static final int CONCURRENT_RETRIES = 20;

    private final DataSource dataSource;
    private final JdbcTemplate jdbc;

    public UniqueConstraintIdempotencyCase(DataSource dataSource, JdbcTemplate jdbc) {
        this.dataSource = dataSource;
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-12";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "リトライで同じリクエストが何度も来ても、決済が 1 回だけ行われるようにするにはどうしますか?";
    }

    @Override
    public String claim() {
        return "冪等キーにユニーク制約をかければ、インスタンスが複数台でも副作用はちょうど 1 回である — 照会してから挿入(check-then-act)は並行実行で漏れ、23505 を「処理済み」と解釈するのが定石だ";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        Result withConstraint = attemptAll(true);
        Result withoutConstraint = attemptAll(false);

        evidence.fact("同時リトライ数", CONCURRENT_RETRIES);
        evidence.fact("[ユニーク制約あり] 成功した挿入数", withConstraint.inserted);
        evidence.fact("[ユニーク制約あり] 重複で拒否された数", withConstraint.duplicates);
        evidence.fact("[ユニーク制約あり] 拒否 SQLState", withConstraint.error);
        evidence.fact("[ユニーク制約あり] 実際の決済実行回数", withConstraint.sideEffects);
        evidence.fact("[制約なしで照会後に挿入] 実際の決済実行回数", withoutConstraint.sideEffects);

        evidence.expectEquals("ユニーク制約があれば副作用はちょうど 1 回である", 1, withConstraint.sideEffects);
        evidence.expectEquals("残りのリトライはすべて重複として拒否される",
                CONCURRENT_RETRIES - 1, withConstraint.duplicates);
        evidence.expect("重複拒否は unique_violation(23505)である", withConstraint.error.contains("23505"));
        evidence.expect("制約なしで「照会後に挿入」すると重複実行が発生する", withoutConstraint.sideEffects > 1);

        jdbc.execute("DROP TABLE IF EXISTS idem_demo");

        evidence.note("RES-01 は同じ命題を単一 JVM の ConcurrentHashMap で検証する。インスタンスが増えるとその保証は消えるが、このケースのユニーク制約はインスタンス数に関係なく成立する — 分散環境で信頼できるのは DB 制約か Redis SET NX だ。");
        evidence.note("23505 を「エラー」として扱って 500 を返すと、クライアントがまたリトライする。「処理済みのリクエスト」と解釈して最初の結果をそのまま返すのが冪等 API の契約である。");
        evidence.note("INSERT ... ON CONFLICT DO NOTHING で例外なしに同じ効果を出せる。ただし「自分が入れたのか他者が入れたのか」を RETURNING で区別しないとレスポンスを作れない。");
        evidence.note("冪等キーの行は際限なく溜まるので、保持期間を決めてパーティション(DB-08)やバッチで削除する。");
    }

    private Result attemptAll(boolean withUniqueConstraint) throws Exception {
        jdbc.execute("DROP TABLE IF EXISTS idem_demo");
        jdbc.execute("CREATE TABLE idem_demo (idempotency_key text " + (withUniqueConstraint ? "UNIQUE" : "") + ", charged_at timestamptz DEFAULT now())");

        AtomicInteger inserted = new AtomicInteger();
        AtomicInteger duplicates = new AtomicInteger();
        List<String> errors = Collections.synchronizedList(new ArrayList<>());

        ExecutorService executor = Executors.newFixedThreadPool(CONCURRENT_RETRIES);
        CountDownLatch start = new CountDownLatch(1);
        CountDownLatch done = new CountDownLatch(CONCURRENT_RETRIES);
        try {
            for (int i = 0; i < CONCURRENT_RETRIES; i++) {
                executor.submit(() -> {
                    try (Connection connection = dataSource.getConnection()) {
                        start.await();
                        if (withUniqueConstraint) {
                            claimByConstraint(connection, inserted, duplicates, errors);
                        } else {
                            claimByCheckThenAct(connection, inserted);
                        }
                    } catch (Exception e) {
                        errors.add(e.getClass().getSimpleName());
                    } finally {
                        done.countDown();
                    }
                });
            }
            start.countDown();
            done.await(30, TimeUnit.SECONDS);
        } finally {
            executor.shutdownNow();
        }

        Long rows = jdbc.queryForObject("SELECT count(*) FROM idem_demo", Long.class);
        String error = errors.isEmpty() ? "-" : errors.get(0);
        return new Result(inserted.get(), duplicates.get(), rows == null ? -1 : rows.intValue(), error);
    }

    /** 定石: まず挿入を試み、ユニーク違反なら「処理済み」と解釈する。 */
    private void claimByConstraint(Connection connection, AtomicInteger inserted,
                                   AtomicInteger duplicates, List<String> errors) throws SQLException {
        try (var ps = connection.prepareStatement("INSERT INTO idem_demo (idempotency_key) VALUES ('order-42')")) {
            ps.executeUpdate();
            inserted.incrementAndGet();
        } catch (SQLException e) {
            if ("23505".equals(e.getSQLState())) {
                duplicates.incrementAndGet();
                errors.add("SQLState=" + e.getSQLState() + " (unique_violation)");
            } else {
                throw e;
            }
        }
    }

    /** よくある誤り: あるか確認して、なければ入れる。2 つの文の間に別のトランザクションが割り込む。 */
    private void claimByCheckThenAct(Connection connection, AtomicInteger inserted) throws SQLException {
        try (var ps = connection.prepareStatement("SELECT count(*) FROM idem_demo WHERE idempotency_key = 'order-42'");
             var rs = ps.executeQuery()) {
            rs.next();
            if (rs.getInt(1) > 0) {
                return;
            }
        }
        try (var ps = connection.prepareStatement("INSERT INTO idem_demo (idempotency_key) VALUES ('order-42')")) {
            ps.executeUpdate();
            inserted.incrementAndGet();
        }
    }

    /** 挿入に成功した回数 = 実際に決済が実行された回数。 */
    private record Result(int inserted, int duplicates, int sideEffects, String error) {}
}
