package io.webboy.verify.labs.jvm;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.util.HashSet;
import java.util.Objects;
import java.util.Set;

@Component
public class EqualsHashCodeCase extends VerificationCase {

    /** equals はオーバーライドしたが hashCode はしていない誤ったクラス。 */
    static final class EqualsOnly {
        private final String value;

        EqualsOnly(String value) {
            this.value = value;
        }

        @Override
        public boolean equals(Object o) {
            return o instanceof EqualsOnly other && Objects.equals(value, other.value);
        }
    }

    /** ハッシュ計算に使うフィールドが可変なクラス。 */
    static final class MutableKey {
        private int value;

        MutableKey(int value) {
            this.value = value;
        }

        void setValue(int value) {
            this.value = value;
        }

        @Override
        public boolean equals(Object o) {
            return o instanceof MutableKey other && value == other.value;
        }

        @Override
        public int hashCode() {
            return Integer.hashCode(value);
        }
    }

    @Override
    public String id() {
        return "JVM-03";
    }

    @Override
    public String category() {
        return "jvm";
    }

    @Override
    public String question() {
        return "equals だけオーバーライドして hashCode をオーバーライドしないと、どんな問題が起きますか?";
    }

    @Override
    public String claim() {
        return "ハッシュベースのコレクションがバケットを誤って探し、重複保存や検索失敗が起きる。キーのフィールドが可変でも同じ問題が起きる";
    }

    @Override
    protected void verify(Evidence evidence) {
        Set<EqualsOnly> brokenSet = new HashSet<>();
        brokenSet.add(new EqualsOnly("same"));
        brokenSet.add(new EqualsOnly("same"));
        boolean brokenContains = brokenSet.contains(new EqualsOnly("same"));

        MutableKey key = new MutableKey(1);
        Set<MutableKey> mutableSet = new HashSet<>();
        mutableSet.add(key);
        boolean foundBeforeMutation = mutableSet.contains(key);
        key.setValue(2);
        boolean foundAfterMutation = mutableSet.contains(key);
        boolean stillIterable = mutableSet.iterator().hasNext();

        evidence.fact("equals のみオーバーライド — 同じ値を 2 つ入れた後の size", brokenSet.size());
        evidence.fact("equals のみオーバーライド — contains の結果", brokenContains);
        evidence.fact("可変キー — 変更前の contains", foundBeforeMutation);
        evidence.fact("可変キー — 変更後の contains", foundAfterMutation);
        evidence.fact("可変キー — 要素はまだ残っているか", stillIterable);

        evidence.expectEquals("hashCode を未オーバーライドだと、論理的に同じオブジェクトが重複保存される", 2, brokenSet.size());
        evidence.expect("hashCode を未オーバーライドだと contains が失敗する", !brokenContains);
        evidence.expect("挿入直後は検索できる", foundBeforeMutation);
        evidence.expect("キーのフィールドを変えると自分自身も見つけられない", !foundAfterMutation);
        evidence.expect("要素は消えずに幽霊のように残る", stillIterable);

        evidence.note("JPA エンティティでよくある事故だ — 生成時に null だった @Id を hashCode に使うと、永続化後に Set から消える。");
        evidence.note("ハッシュコレクションのキーは不変にするのが原則である。");
    }
}
