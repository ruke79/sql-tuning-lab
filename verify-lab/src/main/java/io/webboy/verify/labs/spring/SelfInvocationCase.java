package io.webboy.verify.labs.spring;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.aop.support.AopUtils;
import org.springframework.stereotype.Component;

@Component
public class SelfInvocationCase extends VerificationCase {

    private final SelfInvocationService service;

    public SelfInvocationCase(SelfInvocationService service) {
        this.service = service;
    }

    @Override
    public String id() {
        return "SPRING-01";
    }

    @Override
    public String category() {
        return "spring";
    }

    @Override
    public String question() {
        return "同じクラス内で @Transactional メソッドを呼ぶと、トランザクションはかかりますか？";
    }

    @Override
    public String claim() {
        return "Spring AOP はプロキシベースなので this 呼び出しはプロキシを迂回する — 自己呼び出しでは @Transactional が無視される";
    }

    @Override
    protected void verify(Evidence evidence) {
        String viaThis = service.callInnerDirectly();
        String viaProxy = service.callInnerThroughProxy();
        String direct = service.innerTransactional();

        evidence.fact("自己呼び出し(this.innerTransactional())", viaThis);
        evidence.fact("プロキシを取り直して呼び出し", viaProxy);
        evidence.fact("外部から直接呼び出し", direct);
        evidence.fact("Bean が CGLIB プロキシか", AopUtils.isCglibProxy(service));

        evidence.expectEquals("自己呼び出しではトランザクションがない", "NONE", viaThis);
        evidence.expectEquals("外部呼び出しではトランザクションが開始される", "ACTIVE", direct);
        evidence.expectEquals("プロキシを再び経由するとトランザクションが開始される", "ACTIVE", viaProxy);

        evidence.note("@Retryable、@Cacheable、@Async も同じ罠にはまる。");
        evidence.note("根本的な解決策は ObjectProvider による自己注入ではなく、別の Bean に責務を分離することだ。");
    }
}
