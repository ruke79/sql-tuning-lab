package io.webboy.verify.labs.jvm;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.util.ArrayList;
import java.util.List;

/** Q93 — 「不変にする」と「防御的コピーをする」はセットである。 */
@Component
public class DefensiveCopyCase extends VerificationCase {

    /** record だが可変コレクションをそのまま持っているので不変ではない。 */
    public record LeakyOrder(String id, List<String> items) {
    }

    /** コンパクトコンストラクタで不変のコピーを作る。 */
    public record SafeOrder(String id, List<String> items) {
        public SafeOrder {
            items = List.copyOf(items);
        }
    }

    @Override
    public String id() {
        return "JVM-05";
    }

    @Override
    public String category() {
        return "jvm";
    }

    @Override
    public String question() {
        return "record を使えば自動的に不変オブジェクトになりますか?";
    }

    @Override
    public String claim() {
        return "record はフィールドの再代入を防ぐだけだ。可変コレクションをそのまま保持すると、外部の参照から内容が変わって不変性が崩れる";
    }

    @Override
    protected void verify(Evidence evidence) {
        List<String> source = new ArrayList<>(List.of("book", "pen"));

        LeakyOrder leaky = new LeakyOrder("order-1", source);
        SafeOrder safe = new SafeOrder("order-1", source);

        int leakyBefore = leaky.items().size();
        int safeBefore = safe.items().size();

        source.add("injected-by-caller");   // 生成後に呼び出し側が元のリストを変更

        String mutationOutcome;
        try {
            safe.items().add("hacked");
            mutationOutcome = "変更成功(不変ではない)";
        } catch (UnsupportedOperationException e) {
            mutationOutcome = "UnsupportedOperationException";
        }

        evidence.fact("生成時点の要素数 (leaky / safe)", leakyBefore + " / " + safeBefore);
        evidence.fact("呼び出し側が元のリストを変更した後の leaky の要素数", leaky.items().size());
        evidence.fact("呼び出し側が元のリストを変更した後の safe の要素数", safe.items().size());
        evidence.fact("safe.items() の直接変更を試行", mutationOutcome);

        evidence.expectEquals("防御的コピーのない record は外部から内容が変わる", 3, leaky.items().size());
        evidence.expectEquals("List.copyOf でコピーすれば影響を受けない", 2, safe.items().size());
        evidence.expectEquals("コピーは変更そのものが不可能である", "UnsupportedOperationException", mutationOutcome);

        evidence.note("getter で内部コレクションをそのまま返すのも同じ穴だ — 返すときも不変ビューを渡す。");
        evidence.note("「値」を表すオブジェクトは不変、状態を持つ「エンティティ」は可変として扱う、という区別が実務の基準である。");
    }
}
