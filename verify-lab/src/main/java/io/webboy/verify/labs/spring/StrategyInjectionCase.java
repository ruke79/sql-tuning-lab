package io.webboy.verify.labs.spring;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

@Component
public class StrategyInjectionCase extends VerificationCase {

    private final PaymentRouter router;

    public StrategyInjectionCase(PaymentRouter router) {
        this.router = router;
    }

    @Override
    public String id() {
        return "SPRING-07";
    }

    @Override
    public String category() {
        return "spring";
    }

    @Override
    public String question() {
        return "Strategy パターンを使うとき、戦略の選択ロジックはどこに置きますか？";
    }

    @Override
    public String claim() {
        return "Map<Bean名, Strategy> の自動注入で実行時に解決すれば呼び出し側に if-else 分岐が残らず、新しい戦略は @Component 一つで登録される";
    }

    @Override
    protected void verify(Evidence evidence) {
        evidence.fact("注入された戦略キー", router.supportedTypes());
        evidence.fact("CREDIT_CARD の結果", router.pay("CREDIT_CARD", 1000));
        evidence.fact("PAYPAY の結果", router.pay("PAYPAY", 2000));
        evidence.fact("後から追加された BANK_TRANSFER の結果", router.pay("BANK_TRANSFER", 3000));

        evidence.expect("登録されたすべての戦略が自動注入される",
                router.supportedTypes().containsAll(java.util.List.of("CREDIT_CARD", "PAYPAY", "BANK_TRANSFER")));
        evidence.expectEquals("Bean 名をキーに実行時に解決される", "PAYPAY:2000", router.pay("PAYPAY", 2000));
        evidence.expectEquals("ルーターのコードを直さなくても新しい手段が動く",
                "BANK_TRANSFER:3000", router.pay("BANK_TRANSFER", 3000));

        String unknown;
        try {
            router.pay("BITCOIN", 1);
            unknown = "例外なし";
        } catch (IllegalArgumentException e) {
            unknown = "IllegalArgumentException";
        }
        evidence.fact("未登録の手段の呼び出し", unknown);
        evidence.expectEquals("未登録の手段は明示的に失敗する", "IllegalArgumentException", unknown);

        evidence.note("戦略ごとに前処理・後処理が異なるなら Strategy 単独では足りない — Template Method と組み合わせ、骨格はテンプレートに置く。");
        evidence.note("キーに Bean 名を使うとタイプミスが実行時エラーになるので、運用では enum + @Component の命名規約を併せて検証するほうが安全だ。");
    }
}
