package io.webboy.verify.labs.spring;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

@Component
public class PrototypeScopeCase extends VerificationCase {

    private final SingletonHolder holder;

    public PrototypeScopeCase(SingletonHolder holder) {
        this.holder = holder;
    }

    @Override
    public String id() {
        return "SPRING-05";
    }

    @Override
    public String category() {
        return "spring";
    }

    @Override
    public String question() {
        return "シングルトン Bean にプロトタイプ Bean を注入すると、毎回新しいインスタンスが生成されますか？";
    }

    @Override
    public String claim() {
        return "コンストラクタ注入はシングルトン生成時に一度だけ行われるので、ずっと同じインスタンスだ。毎回新しく受け取るには ObjectProvider/Lookup が必要だ";
    }

    @Override
    protected void verify(Evidence evidence) {
        long injected1 = holder.injectedSerial();
        long injected2 = holder.injectedSerial();
        long lookup1 = holder.lookupSerial();
        long lookup2 = holder.lookupSerial();

        evidence.fact("注入されたインスタンスの serial (1回目/2回目)", injected1 + " / " + injected2);
        evidence.fact("ObjectProvider 取得の serial (1回目/2回目)", lookup1 + " / " + lookup2);

        evidence.expect("注入方式は常に同じインスタンスだ", injected1 == injected2);
        evidence.expect("ObjectProvider は呼び出しごとに新しいインスタンスを作る", lookup1 != lookup2);

        evidence.note("プロトタイプ Bean はコンテナが破棄コールバック(@PreDestroy)を呼ばない — リソースの後始末は呼び出し側の責任だ。");
    }
}
