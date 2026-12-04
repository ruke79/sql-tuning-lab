package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.CaseFilter;
import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import io.webboy.verify.core.VerificationRegistry;
import io.webboy.verify.core.VerificationReport;
import io.webboy.verify.core.VerificationResult;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.DynamicTest;
import org.junit.jupiter.api.TestFactory;
import org.junit.jupiter.api.TestInstance;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;

import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.stream.Stream;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * 実物の Kafka で MSA の回答を<b>ケースごとに独立したテスト</b>として検証する。
 *
 * <p>ブローカーがなければ各ケースが自ら INCONCLUSIVE を残し、テストは失敗ではなく
 * <b>スキップ</b>として表示される — 「ブローカーがなくて検証できなかった」と「回答が誤っている」を区別することが
 * このラボのルールである。ケース単位で分かれているので、どれがスキップされたかも個別に見える。
 *
 * <p>1つだけ回すには {@code -Dverify.only=KAFKA-05} のように指定する。
 *
 * <p>成果物: {@code verify-labs-kafka/build/reports/verification-kafka.md}
 */
@SpringBootTest
@TestInstance(TestInstance.Lifecycle.PER_CLASS)
class KafkaVerificationSuiteTest {

    private static final Path FULL_REPORT = Path.of("build/reports/verification-kafka.md");
    /** 一部だけ選んで回したときは、全体レポートを上書きせずこちらに残す。 */
    private static final Path SELECTED_REPORT = Path.of("build/reports/verification-kafka-selected.md");

    @Autowired
    private VerificationRegistry registry;

    /** 結果を verify-lab と同じ verify_result テーブルにロードする — Grafana のデータソース */
    @Autowired
    private io.webboy.verify.labs.kafka.sink.PlainJdbcResultSink sink;

    @Autowired
    private Brokers brokers;

    private final List<VerificationResult> results = new ArrayList<>();

    /** ブローカー確認は接続試行なので遅い — ケースごとにせず 1回だけ行う。 */
    private Boolean brokerUp;

    @TestFactory
    @DisplayName("Kafka 関連の回答が実際のブローカーで再現されるか")
    Stream<DynamicTest> ケース別検証() {
        List<VerificationCase> selected = select();
        return selected.stream().map(c -> DynamicTest.dynamicTest(displayName(c), () -> verify(c)));
    }

    /**
     * フィルタが何も選べないと例外が出るが、Gradle は例外の<b>メッセージ</b>をコンソールに出さない
     * (クラス名と行番号だけが出る)。タイプミスをしたときに使える id の一覧をすぐ見せるため、直接出力する。
     */
    private List<VerificationCase> select() {
        try {
            return CaseFilter.select(registry);
        } catch (IllegalArgumentException e) {
            System.out.println("\n[verify.only] " + e.getMessage() + "\n");
            throw e;
        }
    }

    private void verify(VerificationCase testCase) {
        VerificationResult result = testCase.execute();
        results.add(result);
        System.out.println(VerificationReport.describe(result));

        if (!brokerAvailable()) {
            // レポートには INCONCLUSIVE として残し、テストは「スキップ」にする。
            Assumptions.abort(testCase.id() + ": ブローカーに接続できないため検証をスキップする — "
                    + "`docker compose up -d kafka` の後に再実行する。(レポートには INCONCLUSIVE として記録される)");
        }

        assertThat(result.acceptable())
                .as(() -> describeFailure(result))
                .isTrue();
    }

    private boolean brokerAvailable() {
        if (brokerUp == null) {
            brokerUp = brokers.available();
        }
        return brokerUp;
    }

    @AfterAll
    void レポートを残す() throws Exception {
        if (results.isEmpty()) {
            return;
        }
        results.sort(java.util.Comparator.comparing(VerificationResult::id));
        boolean filtered = System.getProperty(CaseFilter.PROPERTY) != null;
        Path report = VerificationReport.write(results, filtered ? SELECTED_REPORT : FULL_REPORT);
        System.out.println(VerificationReport.toConsole(results));
        System.out.println("レポート保存先: " + report.toAbsolutePath());
        sink.record(results, filtered ? "test-suite-selected" : "test-suite");
    }

    private static String displayName(VerificationCase testCase) {
        return "[" + testCase.id() + "] " + testCase.category() + " — " + testCase.question();
    }

    private static String describeFailure(VerificationResult result) {
        StringBuilder sb = new StringBuilder();
        sb.append(result.id()).append(" の判定が ").append(result.verdict()).append(" である。\n")
          .append("  主張: ").append(result.claim());
        if (result.error() != null) {
            sb.append("\n  エラー: ").append(result.error());
        }
        for (Evidence.Expectation expectation : result.expectations()) {
            if (!expectation.satisfied()) {
                sb.append("\n  失敗した項目: ").append(expectation.description());
            }
        }
        return sb.toString();
    }
}
