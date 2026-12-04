package io.webboy.verify.labs.sink;

import io.webboy.verify.core.VerificationResult;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import java.util.stream.Collectors;

/**
 * 検証結果を PostgreSQL テーブルに格納する — Grafana が読むデータソース。
 *
 * <p>設計判断:
 * <ul>
 *   <li><b>md レポートを置き換えない。</b> レポートは人が読む判定根拠であり、
 *       このテーブルはダッシュボードが読む時系列だ。目的が違うので両方残す。</li>
 *   <li><b>run_id で実行単位をまとめる。</b> Grafana の「最新実行」パネルが
 *       {@code WHERE run_id = (SELECT ... ORDER BY run_at DESC LIMIT 1)} で切り出して使う。</li>
 *   <li><b>expectations/notes はテキストに展開して入れる。</b> ダッシュボードで根拠を見せる
 *       用途なので構造化は不要で、JSONB にするとケース側のシリアライズへの依存が生じる。</li>
 *   <li><b>格納の失敗で検証を失敗させてはならない。</b> テーブルや権限がなくても
 *       検証自体は有効だ — 警告だけ残して握りつぶす。</li>
 * </ul>
 */
@Component
public class VerificationResultJdbcSink {

    private static final org.slf4j.Logger log =
            org.slf4j.LoggerFactory.getLogger(VerificationResultJdbcSink.class);

    private final JdbcTemplate jdbc;
    private final boolean enabled;

    public VerificationResultJdbcSink(JdbcTemplate jdbc,
                                      @Value("${verify.sink.enabled:true}") boolean enabled) {
        this.jdbc = jdbc;
        this.enabled = enabled;
    }

    /** @param trigger 何がこの実行を起こしたか — {@code test-suite} | {@code web} */
    public void record(List<VerificationResult> results, String trigger) {
        if (!enabled || results.isEmpty()) {
            return;
        }
        try {
            ensureTable();
            String runId = UUID.randomUUID().toString();
            Timestamp now = Timestamp.from(Instant.now());
            for (VerificationResult r : results) {
                jdbc.update("""
                        INSERT INTO verify_result
                          (run_id, run_at, trigger_kind, case_id, category, question, claim,
                           verdict, acceptable, nondeterministic, elapsed_ms, expectations, facts, error)
                        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """,
                        runId, now, trigger, r.id(), r.category(), r.question(), r.claim(),
                        r.verdict().name(), r.acceptable(), r.nondeterministic(), r.elapsedMillis(),
                        expectationsText(r), factsText(r), r.error());
            }
            log.info("verify_result 格納: run_id={} cases={} trigger={}", runId, results.size(), trigger);
        } catch (Exception e) {
            log.warn("verify_result 格納失敗(検証の判定には影響なし): {}", e.getMessage());
        }
    }

    /**
     * スキーマはコードが所有する。Grafana のプロビジョニング(docker/verify/grafana)とこの DDL が
     * 同じカラム名を参照するので、変えるときはダッシュボード JSON も一緒に変える必要がある。
     */
    private void ensureTable() {
        jdbc.execute("""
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
        jdbc.execute("CREATE INDEX IF NOT EXISTS ix_vr_run ON verify_result(run_id)");
        jdbc.execute("CREATE INDEX IF NOT EXISTS ix_vr_at  ON verify_result(run_at)");
    }

    private String expectationsText(VerificationResult r) {
        return r.expectations().stream()
                .map(e -> (e.satisfied() ? "✔ " : "✘ ") + e.description() + (e.flaky() ? " (flaky)" : ""))
                .collect(Collectors.joining("\n"));
    }

    private String factsText(VerificationResult r) {
        return r.facts().entrySet().stream()
                .map(e -> e.getKey() + " = " + e.getValue())
                .collect(Collectors.joining("\n"));
    }
}
