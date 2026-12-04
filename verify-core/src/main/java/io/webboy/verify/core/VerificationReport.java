package io.webboy.verify.core;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.List;
import java.util.Map;

public final class VerificationReport {

    private VerificationReport() {
    }

    public static String toConsole(List<VerificationResult> results) {
        StringBuilder sb = new StringBuilder();
        sb.append("\n==================== 面接回答の検証結果 ====================\n");
        sb.append(String.format("%-12s %-12s %-14s %8s  %s%n", "ID", "CATEGORY", "VERDICT", "TIME(ms)", "CLAIM"));
        sb.append("-".repeat(110)).append('\n');
        for (VerificationResult r : results) {
            sb.append(String.format("%-12s %-12s %-14s %8d  %s%n",
                    r.id(), r.category(), badge(r), r.elapsedMillis(), truncate(r.claim(), 60)));
        }
        sb.append("-".repeat(110)).append('\n');
        sb.append(summaryLine(results)).append('\n');
        return sb.toString();
    }

    /**
     * ケース 1つをコンソールに詳しく展開する — ケース単位の実行で<b>何を見てそう判定したか</b>を
     * レポートファイルを開かずにすぐ確認するためのものである。
     */
    public static String describe(VerificationResult r) {
        String line = "─".repeat(100);
        StringBuilder sb = new StringBuilder();
        sb.append('\n').append(line).append('\n');
        sb.append(String.format("%s  [%s]  %s  (%d ms)%n", r.id(), r.category(), badge(r), r.elapsedMillis()));
        sb.append("質問: ").append(r.question()).append('\n');
        sb.append("主張: ").append(r.claim()).append('\n');
        if (r.error() != null) {
            sb.append("エラー: ").append(r.error()).append('\n');
        }
        if (!r.facts().isEmpty()) {
            sb.append("── 観測値\n");
            r.facts().forEach((key, value) ->
                    sb.append("   · ").append(key).append(" = ").append(truncate(value, 120)).append('\n'));
        }
        if (!r.expectations().isEmpty()) {
            sb.append("── 検証項目\n");
            for (Evidence.Expectation expectation : r.expectations()) {
                sb.append("   ").append(expectation.satisfied() ? "[O]" : "[X]").append(' ')
                        .append(expectation.description())
                        .append(expectation.flaky() ? "   (環境依存)" : "")
                        .append('\n');
            }
        }
        if (!r.notes().isEmpty()) {
            sb.append("── メモ\n");
            for (String note : r.notes()) {
                sb.append("   - ").append(note).append('\n');
            }
        }
        sb.append(line).append('\n');
        return sb.toString();
    }

    public static String summaryLine(List<VerificationResult> results) {
        long confirmed = results.stream().filter(r -> r.verdict() == Verdict.CONFIRMED).count();
        long refuted = results.stream().filter(r -> r.verdict() == Verdict.REFUTED).count();
        long inconclusive = results.stream().filter(r -> r.verdict() == Verdict.INCONCLUSIVE).count();
        long error = results.stream().filter(r -> r.verdict() == Verdict.ERROR).count();
        return "合計 " + results.size() + "件 | CONFIRMED " + confirmed
                + " | REFUTED " + refuted + " | INCONCLUSIVE " + inconclusive + " | ERROR " + error;
    }

    public static String toMarkdown(List<VerificationResult> results) {
        StringBuilder sb = new StringBuilder();
        sb.append("# 面接回答の検証レポート\n\n");
        sb.append("- 生成日時: ")
          .append(LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm:ss")))
          .append('\n');
        sb.append("- 実行環境: Java ").append(System.getProperty("java.version"))
          .append(" / ").append(System.getProperty("os.name"))
          .append(" / CPU ").append(Runtime.getRuntime().availableProcessors()).append("コア\n");
        sb.append("- ").append(summaryLine(results)).append("\n\n");

        sb.append("## 要約\n\n");
        sb.append("| ID | 分類 | 判定 | 所要(ms) | 主張 |\n|---|---|---|---|---|\n");
        for (VerificationResult r : results) {
            sb.append("| ").append(r.id())
              .append(" | ").append(r.category())
              .append(" | ").append(badge(r))
              .append(" | ").append(r.elapsedMillis())
              .append(" | ").append(escape(truncate(r.claim(), 80)))
              .append(" |\n");
        }
        sb.append('\n');

        sb.append("## 詳細\n\n");
        for (VerificationResult r : results) {
            sb.append("### ").append(r.id()).append(" — ").append(badge(r)).append("\n\n");
            sb.append("**質問**: ").append(r.question()).append("\n\n");
            sb.append("**主張**: ").append(r.claim()).append("\n\n");
            if (r.error() != null) {
                sb.append("**エラー**: `").append(r.error()).append("`\n\n");
            }
            if (!r.expectations().isEmpty()) {
                sb.append("**検証項目**\n\n");
                for (Evidence.Expectation e : r.expectations()) {
                    sb.append("- ").append(e.satisfied() ? "[x] " : "[ ] ")
                      .append(e.description())
                      .append(e.flaky() ? "  _(環境依存)_" : "")
                      .append('\n');
                }
                sb.append('\n');
            }
            if (!r.facts().isEmpty()) {
                sb.append("**観測値**\n\n| 項目 | 値 |\n|---|---|\n");
                for (Map.Entry<String, String> f : r.facts().entrySet()) {
                    sb.append("| ").append(f.getKey()).append(" | `")
                      .append(escape(f.getValue())).append("` |\n");
                }
                sb.append('\n');
            }
            if (!r.notes().isEmpty()) {
                sb.append("**メモ**\n\n");
                for (String n : r.notes()) {
                    sb.append("- ").append(n).append('\n');
                }
                sb.append('\n');
            }
        }
        return sb.toString();
    }

    public static Path write(List<VerificationResult> results, Path target) throws IOException {
        Path parent = target.toAbsolutePath().getParent();
        if (parent != null) {
            Files.createDirectories(parent);
        }
        Files.writeString(target, toMarkdown(results), StandardCharsets.UTF_8);
        return target;
    }

    private static String badge(VerificationResult r) {
        return switch (r.verdict()) {
            case CONFIRMED -> "CONFIRMED";
            case REFUTED -> "REFUTED";
            case INCONCLUSIVE -> r.nondeterministic() ? "INCONCLUSIVE*" : "INCONCLUSIVE";
            case ERROR -> "ERROR";
        };
    }

    private static String truncate(String s, int max) {
        if (s == null) {
            return "";
        }
        return s.length() <= max ? s : s.substring(0, max - 1) + "…";
    }

    private static String escape(String s) {
        return s == null ? "" : s.replace("|", "\\|").replace("\n", " ");
    }
}
