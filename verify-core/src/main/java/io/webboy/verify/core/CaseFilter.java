package io.webboy.verify.core;

import java.util.Arrays;
import java.util.List;
import java.util.Locale;

/**
 * 実行するケースを選ぶ — 「全部は回さず 1つだけ確認したい」ための仕組み。
 *
 * <p>式はカンマ区切りのリストで、各項目は次の 3つのいずれかとして解釈される。
 *
 * <ul>
 *   <li>正確なケース id — {@code DB-14}</li>
 *   <li>id の接頭辞 — {@code SEC} なら {@code SEC-01}~{@code SEC-05} すべて</li>
 *   <li>分類名 — {@code observability} ならその分類全体</li>
 * </ul>
 *
 * <p>大文字小文字は区別しない。何も指定しなければすべて実行する。
 */
public final class CaseFilter {

    /** テスト JVM に渡すシステムプロパティ名。 */
    public static final String PROPERTY = "verify.only";

    private CaseFilter() {
    }

    /** {@link #PROPERTY} の値を読んでケースを選ぶ。 */
    public static List<VerificationCase> select(VerificationRegistry registry) {
        return select(registry, System.getProperty(PROPERTY));
    }

    public static List<VerificationCase> select(VerificationRegistry registry, String expression) {
        if (expression == null || expression.isBlank()) {
            return registry.all();
        }
        List<String> tokens = Arrays.stream(expression.split(","))
                .map(String::trim)
                .filter(token -> !token.isEmpty())
                .map(token -> token.toUpperCase(Locale.ROOT))
                .toList();
        if (tokens.isEmpty()) {
            return registry.all();
        }

        List<VerificationCase> matched = registry.all().stream()
                .filter(candidate -> matches(candidate, tokens))
                .toList();
        if (matched.isEmpty()) {
            throw new IllegalArgumentException("-D" + PROPERTY + "=" + expression
                    + " に該当するケースがない。使える id: "
                    + registry.all().stream().map(VerificationCase::id).toList()
                    + " / 分類: " + registry.categories());
        }
        return matched;
    }

    private static boolean matches(VerificationCase candidate, List<String> tokens) {
        String id = candidate.id().toUpperCase(Locale.ROOT);
        String category = candidate.category().toUpperCase(Locale.ROOT);
        return tokens.stream().anyMatch(token ->
                id.equals(token) || id.startsWith(token) || category.equals(token));
    }
}
