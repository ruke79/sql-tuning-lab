package io.webboy.verify.labs.kafka.sink;

import io.webboy.verify.core.VerificationResult;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import java.util.stream.Collectors;

/**
 * Kafka の検証結果を verify-lab と<b>同じ</b> {@code verify_result} テーブルにロードする。
 * Grafana ダッシュボードのすべてのパネルが category でまとめるので、このモジュールの "kafka" 分類は
 * ダッシュボードを修正せずにそのまま表示される。
 *
 * <p>verify-lab の sink と違い Spring DataSource を使わない — このモジュールはブローカーがなくても
 * コンテキストが起動する必要があるため、DataSourceAutoConfiguration を無効にしているからである(application.yml 参照)。
 * そのため DriverManager で直接接続し、DB がなければ警告だけ残して握りつぶす。
 */
@Component
public class PlainJdbcResultSink {

    private static final org.slf4j.Logger log =
            org.slf4j.LoggerFactory.getLogger(PlainJdbcResultSink.class);

    private final String url;
    private final String user;
    private final String password;
    private final boolean enabled;

    public PlainJdbcResultSink(
            @Value("${verify.sink.url:jdbc:postgresql://${DB_HOST:localhost}:${DB_PORT:5432}/verifylab}") String url,
            @Value("${verify.sink.username:verifylab}") String user,
            @Value("${verify.sink.password:verifylab}") String password,
            @Value("${verify.sink.enabled:true}") boolean enabled) {
        this.url = url;
        this.user = user;
        this.password = password;
        this.enabled = enabled;
    }

    public void record(List<VerificationResult> results, String trigger) {
        if (!enabled || results.isEmpty()) {
            return;
        }
        try (Connection c = DriverManager.getConnection(url, user, password)) {
            ensureTable(c);
            String runId = UUID.randomUUID().toString();
            Timestamp now = Timestamp.from(Instant.now());
            try (PreparedStatement ps = c.prepareStatement("""
                    INSERT INTO verify_result
                      (run_id, run_at, trigger_kind, case_id, category, question, claim,
                       verdict, acceptable, nondeterministic, elapsed_ms, expectations, facts, error)
                    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """)) {
                for (VerificationResult r : results) {
                    int i = 1;
                    ps.setString(i++, runId);
                    ps.setTimestamp(i++, now);
                    ps.setString(i++, trigger);
                    ps.setString(i++, r.id());
                    ps.setString(i++, r.category());
                    ps.setString(i++, r.question());
                    ps.setString(i++, r.claim());
                    ps.setString(i++, r.verdict().name());
                    ps.setBoolean(i++, r.acceptable());
                    ps.setBoolean(i++, r.nondeterministic());
                    ps.setLong(i++, r.elapsedMillis());
                    ps.setString(i++, r.expectations().stream()
                            .map(e -> (e.satisfied() ? "✔ " : "✘ ") + e.description() + (e.flaky() ? " (flaky)" : ""))
                            .collect(Collectors.joining("\n")));
                    ps.setString(i++, r.facts().entrySet().stream()
                            .map(e -> e.getKey() + " = " + e.getValue())
                            .collect(Collectors.joining("\n")));
                    ps.setString(i, r.error());
                    ps.addBatch();
                }
                ps.executeBatch();
            }
            log.info("verify_result ロード: run_id={} cases={} trigger={}", runId, results.size(), trigger);
        } catch (Exception e) {
            log.warn("verify_result ロード失敗(検証の判定には影響なし): {}", e.getMessage());
        }
    }

    /** verify-lab の VerificationResultJdbcSink と同じ DDL — どちらが先に動いても同じテーブル。 */
    private void ensureTable(Connection c) throws Exception {
        try (var st = c.createStatement()) {
            st.execute("""
                    CREATE TABLE IF NOT EXISTS verify_result (
                        id               BIGSERIAL PRIMARY KEY,
                        run_id           TEXT        NOT NULL,
                        run_at           TIMESTAMPTZ NOT NULL,
                        trigger_kind     TEXT        NOT NULL,
                        case_id          TEXT        NOT NULL,
                        category         TEXT        NOT NULL,
                        question         TEXT        NOT NULL,
                        claim            TEXT        NOT NULL,
                        verdict          TEXT        NOT NULL,
                        acceptable       BOOLEAN     NOT NULL,
                        nondeterministic BOOLEAN     NOT NULL,
                        elapsed_ms       BIGINT      NOT NULL,
                        expectations     TEXT,
                        facts            TEXT,
                        error            TEXT
                    )""");
            st.execute("CREATE INDEX IF NOT EXISTS ix_vr_run ON verify_result(run_id)");
            st.execute("CREATE INDEX IF NOT EXISTS ix_vr_at  ON verify_result(run_at)");
        }
    }
}
