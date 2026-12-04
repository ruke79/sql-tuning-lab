package io.webboy.verify.labs.spring;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.Map;
import java.util.concurrent.TimeUnit;

@Component
public class AsyncContextCase extends VerificationCase {

    private final AsyncProbeService probe;
    private final TransactionTemplate tx;

    public AsyncContextCase(AsyncProbeService probe, TransactionTemplate tx) {
        this.probe = probe;
        this.tx = tx;
    }

    @Override
    public String id() {
        return "SPRING-06";
    }

    @Override
    public String category() {
        return "spring";
    }

    @Override
    public String question() {
        return "@Async メソッドは呼び出し側のトランザクションと ThreadLocal コンテキストを引き継ぎますか？";
    }

    @Override
    public String claim() {
        return "別スレッドで実行されるので、トランザクションも ThreadLocal も伝播しない";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        String callerThread = Thread.currentThread().getName();
        AsyncProbeService.CONTEXT.set("caller-value");
        try {
            Map<String, String> snapshot = tx.execute(status -> {
                try {
                    return probe.probe().get(5, TimeUnit.SECONDS);
                } catch (Exception e) {
                    throw new IllegalStateException(e);
                }
            });

            evidence.fact("呼び出し側スレッド", callerThread);
            evidence.fact("非同期実行スレッド", snapshot.get("thread"));
            evidence.fact("非同期側のトランザクション有効", snapshot.get("transactionActive"));
            evidence.fact("非同期側の ThreadLocal 値", snapshot.get("threadLocal"));

            evidence.expect("非同期処理は別スレッドで実行される", !callerThread.equals(snapshot.get("thread")));
            evidence.expectEquals("トランザクションが伝播しない", "false", snapshot.get("transactionActive"));
            evidence.expectEquals("ThreadLocal が伝播しない", "null", snapshot.get("threadLocal"));

            evidence.note("MDC、SecurityContext、RequestContextHolder も同じ理由で失われる — TaskDecorator でコピーする必要がある。");
        } finally {
            AsyncProbeService.CONTEXT.remove();
        }
    }
}
