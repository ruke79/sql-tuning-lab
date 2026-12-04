package io.webboy.verify.core;

import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;

/**
 * 検証ケースが実行中に収集した「証拠」の束。
 *
 * <p>使用ルール:
 * <ul>
 *   <li>{@code fact(...)}        — 判定に影響しない観測値。ドキュメントにそのまま載る。</li>
 *   <li>{@code expect(...)}      — 必ず成立すべき命題。1つでも崩れれば REFUTED。</li>
 *   <li>{@code expectFlaky(...)} — タイミング/JIT/GC 依存の命題。崩れても REFUTED ではなく INCONCLUSIVE。</li>
 * </ul>
 */
public final class Evidence {

    public record Expectation(String description, boolean satisfied, boolean flaky) {}

    private final Map<String, String> facts = new LinkedHashMap<>();
    private final List<Expectation> expectations = new ArrayList<>();
    private final List<String> notes = new ArrayList<>();

    public Evidence fact(String key, Object value) {
        facts.put(key, String.valueOf(value));
        return this;
    }

    public Evidence note(String note) {
        notes.add(note);
        return this;
    }

    public Evidence expect(String description, boolean satisfied) {
        expectations.add(new Expectation(description, satisfied, false));
        return this;
    }

    public Evidence expectFlaky(String description, boolean satisfied) {
        expectations.add(new Expectation(description, satisfied, true));
        return this;
    }

    public Evidence expectEquals(String description, Object expected, Object actual) {
        return expect(description + " [期待=" + expected + " / 実際=" + actual + "]",
                Objects.equals(String.valueOf(expected), String.valueOf(actual)));
    }

    public Evidence expectEqualsFlaky(String description, Object expected, Object actual) {
        return expectFlaky(description + " [期待=" + expected + " / 実際=" + actual + "]",
                Objects.equals(String.valueOf(expected), String.valueOf(actual)));
    }

    Map<String, String> facts() {
        return Collections.unmodifiableMap(facts);
    }

    List<Expectation> expectations() {
        return Collections.unmodifiableList(expectations);
    }

    List<String> notes() {
        return Collections.unmodifiableList(notes);
    }

    Verdict verdict() {
        if (expectations.isEmpty()) {
            return Verdict.INCONCLUSIVE;
        }
        boolean flakyMiss = false;
        for (Expectation e : expectations) {
            if (!e.satisfied()) {
                if (e.flaky()) {
                    flakyMiss = true;
                } else {
                    return Verdict.REFUTED;
                }
            }
        }
        return flakyMiss ? Verdict.INCONCLUSIVE : Verdict.CONFIRMED;
    }
}
