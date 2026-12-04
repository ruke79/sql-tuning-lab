package io.webboy.verify.labs;

import io.webboy.verify.core.CaseFilter;
import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import io.webboy.verify.core.VerificationRegistry;
import io.webboy.verify.core.VerificationReport;
import io.webboy.verify.core.VerificationResult;
import org.junit.jupiter.api.AfterAll;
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
 * 登録されたケースを<b>1 件ずつ独立したテスト</b>として実行する。
 *
 * <p>以前は全件を 1 つのテストの中で回していた。それだとどのケースが壊れたかを知るには失敗メッセージを
 * 読む必要があり、1 つ壊れると残りも一緒に赤く見えた。今はケースごとにテストノードができるので、
 * IDE・Gradle のレポートで<b>ケース単位で成功/失敗が見え</b>、失敗したものだけを再実行できる。
 *
 * <p>1 件だけ実行するには {@code verify.only} を指定する。
 *
 * <pre>
 * ./gradlew :verify-labs:test -Dverify.only=DB-14          # ケース 1 件
 * ./gradlew :verify-labs:test -Dverify.only=SEC            # id 接頭辞 → SEC-01〜05
 * ./gradlew :verify-labs:test -Dverify.only=observability  # 分類全体
 * ./gradlew :verify-labs:test -Dverify.only=DB-14,SEC-03   # 複数
 * </pre>
 *
 * <p>成果物: 全件を実行すると {@code build/reports/verification.md}、
 * {@code verify.only} で選んで実行すると {@code build/reports/verification-selected.md} に残る —
 * 1 件だけ確認するつもりで全体レポートを上書きしないよう分けた。
 */
@SpringBootTest
@TestInstance(TestInstance.Lifecycle.PER_CLASS)
class VerificationSuiteTest {

    private static final Path FULL_REPORT = Path.of("build/reports/verification.md");
    /** 一部だけ選んで実行したときは、全体レポートを上書きせずこちらに残す。 */
    private static final Path SELECTED_REPORT = Path.of("build/reports/verification-selected.md");

    @Autowired
    private VerificationRegistry registry;

    /** 結果を PG テーブルにも格納する — Grafana ダッシュボードのデータソース (verify.sink.enabled で無効化する) */
    @Autowired
    private io.webboy.verify.labs.sink.VerificationResultJdbcSink sink;

    /** ケースごとのテストが埋め、すべて終わった後にレポートとして書き出す。 */
    private final List<VerificationResult> results = new ArrayList<>();

    @TestFactory
    @DisplayName("面接での回答が実際の実行結果と一致するか")
    Stream<DynamicTest> ケース別検証() {
        List<VerificationCase> selected = select();
        return selected.stream().map(c -> DynamicTest.dynamicTest(displayName(c), () -> verify(c)));
    }

    /**
     * フィルタが何も選ばないと例外になるが、Gradle は例外の<b>メッセージ</b>をコンソールに出さない
     * (クラス名と行番号しか出ない)。タイプミスしたときに使える id 一覧をすぐ見せるため、自前で出力する。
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

        // 判定根拠をコンソールにそのまま展開する — レポートファイルを開かなくても確認できるように。
        // (既定の実行では Gradle が標準出力を隠すので、見るには -Dverify.only を指定するか
        //  build.gradle の showStandardStreams を有効にする。)
        System.out.println(VerificationReport.describe(result));

        assertThat(result.acceptable())
                .as(() -> describeFailure(result))
                .isTrue();
    }

    @AfterAll
    void レポートを残す() throws Exception {
        if (results.isEmpty()) {
            return;
        }
        results.sort(java.util.Comparator.comparing(VerificationResult::category)
                .thenComparing(VerificationResult::id));
        boolean filtered = System.getProperty(CaseFilter.PROPERTY) != null;
        Path report = VerificationReport.write(results, filtered ? SELECTED_REPORT : FULL_REPORT);
        System.out.println(VerificationReport.toConsole(results));
        System.out.println("レポート保存先: " + report.toAbsolutePath());
        sink.record(results, filtered ? "test-suite-selected" : "test-suite");
    }

    /** {@code [DB-14] db — 複合インデックス (A, B) を作ったのに …} の形で一覧からすぐ読めるようにする。 */
    private static String displayName(VerificationCase testCase) {
        return "[" + testCase.id() + "] " + testCase.category() + " — " + testCase.question();
    }

    private static String describeFailure(VerificationResult result) {
        StringBuilder sb = new StringBuilder();
        sb.append(result.id()).append(" の判定が ").append(result.verdict()).append(" だ。\n")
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
