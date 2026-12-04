package io.webboy.verify.labs.jvm;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

@Component
public class StringInternCase extends VerificationCase {

    @Override
    public String id() {
        return "JVM-02";
    }

    @Override
    public String category() {
        return "jvm";
    }

    @Override
    public String question() {
        return "String リテラルと new String() の違い、そして intern() は何をしますか？";
    }

    @Override
    public String claim() {
        return "リテラルは String Pool で共有され、実行時に生成された文字列は別インスタンスだ。intern() はプールの参照を返す";
    }

    @Override
    protected void verify(Evidence evidence) {
        String literal = "interview";
        String compileTimeConcat = "inter" + "view";
        String runtimeConcat = new StringBuilder("inter").append("view").toString();
        String explicitNew = new String("interview");

        evidence.fact("リテラル == コンパイル時の連結", literal == compileTimeConcat);
        evidence.fact("リテラル == 実行時の連結", literal == runtimeConcat);
        evidence.fact("リテラル == new String", literal == explicitNew);
        evidence.fact("リテラル == 実行時連結.intern()", literal == runtimeConcat.intern());
        evidence.fact("equals 比較はすべて", literal.equals(runtimeConcat) && literal.equals(explicitNew));

        evidence.expect("コンパイル時定数の連結はリテラルに畳み込まれる", literal == compileTimeConcat);
        evidence.expect("実行時の連結は新しいインスタンスだ", literal != runtimeConcat);
        evidence.expect("new String は常に新しいインスタンスだ", literal != explicitNew);
        evidence.expect("intern() はプールの参照を返す", literal == runtimeConcat.intern());
        evidence.expect("equals は内容の比較なのですべて true", literal.equals(runtimeConcat) && literal.equals(explicitNew));

        evidence.note("Java 7 から String Pool は PermGen ではなくヒープにある — intern() 乱用時の OOM の現れ方が変わった。");
        evidence.note("ユーザー入力のようにカーディナリティが高い文字列に intern() を使うと、プールが大きくなり GC 対象になりにくくなる。");
    }
}
