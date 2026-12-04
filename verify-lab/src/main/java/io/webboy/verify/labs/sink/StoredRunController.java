package io.webboy.verify.labs.sink;

import io.webboy.verify.core.VerificationResult;
import io.webboy.verify.core.VerificationRunner;
import io.webboy.verify.core.Verdict;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.util.List;
import java.util.Map;
import java.util.stream.Collectors;

/**
 * 全検証を実行し、結果を verify_result テーブルに格納するエンドポイント。
 *
 * <p>verify-core の {@code /verify/run} は 結果をレスポンスとして返すだけだ — コアが
 * どのストレージにも依存しないためである。格納はラボ側の判断なので、ラボ側のコントローラに分離した。
 *
 * <pre>
 *   curl -X POST localhost:8080/verify/run-and-store
 *   curl -X POST "localhost:8080/verify/run-and-store?category=db"
 * </pre>
 */
@RestController
@RequestMapping("${verify.base-path:/verify}")
public class StoredRunController {

    private final VerificationRunner runner;
    private final VerificationResultJdbcSink sink;

    public StoredRunController(VerificationRunner runner, VerificationResultJdbcSink sink) {
        this.runner = runner;
        this.sink = sink;
    }

    @PostMapping("/run-and-store")
    public Map<String, Object> runAndStore(@RequestParam(required = false) String category) {
        List<VerificationResult> results =
                (category == null) ? runner.runAll() : runner.runCategory(category);
        sink.record(results, "web");
        Map<Verdict, Long> byVerdict = results.stream()
                .collect(Collectors.groupingBy(VerificationResult::verdict, Collectors.counting()));
        return Map.of(
                "cases", results.size(),
                "verdicts", byVerdict,
                "acceptable", results.stream().filter(VerificationResult::acceptable).count());
    }
}
