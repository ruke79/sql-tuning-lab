package io.webboy.verify.labs.jvm;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

@Component
public class IntegerCacheCase extends VerificationCase {

    @Override
    public String id() {
        return "JVM-01";
    }

    @Override
    public String category() {
        return "jvm";
    }

    @Override
    public String question() {
        return "Integer を == で比較すると、値が同じなのになぜ false になることがあるのですか？";
    }

    @Override
    public String claim() {
        return "Integer.valueOf は -128〜127 をキャッシュするので、その範囲は同じインスタンス、範囲外なら毎回新しいオブジェクトだ";
    }

    @Override
    protected void verify(Evidence evidence) {
        int inRange = 127;
        int outOfRange = 128;

        Integer a = inRange;
        Integer b = inRange;
        Integer c = outOfRange;
        Integer d = outOfRange;

        evidence.fact("127 == 127 (ボクシング)", a == b);
        evidence.fact("128 == 128 (ボクシング)", c == d);
        evidence.fact("128.equals(128)", c.equals(d));
        evidence.fact("IntegerCache.high の設定値",
                String.valueOf(System.getProperty("java.lang.Integer.IntegerCache.high")));
        evidence.fact("new Integer の代替 — valueOf(127) の同一性", Integer.valueOf(127) == Integer.valueOf(127));

        evidence.expect("キャッシュ範囲内では == が true", a == b);
        evidence.expect("キャッシュ範囲外では == が false", c != d);
        evidence.expect("equals は値の比較なので常に true", c.equals(d));

        evidence.note("Long、Short、Byte、Character も同じキャッシュを持つ。Double/Float にはない。");
        evidence.note("-XX:AutoBoxCacheMax で上限を上げるとこの実験の結果が変わる — 「動くから正しい」が危険な理由だ。");
        evidence.note("実務での事故パターン: DB から読んだ Long id を == で比較 — 値が小さいときだけ通るバグになる。");
    }
}
