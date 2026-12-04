package io.webboy.verify.labs.concurrency;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

@Component
public class HashMapRaceCase extends VerificationCase {

    private static final int THREADS = 8;
    private static final int ITERATIONS = 20_000;
    private static final String KEY = "counter";

    @Override
    public String id() {
        return "CON-01";
    }

    @Override
    public String category() {
        return "concurrency";
    }

    @Override
    public String question() {
        return "HashMap を複数スレッドから同時に更新すると何が起きますか？";
    }

    @Override
    public String claim() {
        return "HashMap はスレッドセーフではないので更新消失/例外が発生し、ConcurrentHashMap は正確な値を保証する";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        AtomicInteger unsafeErrors = new AtomicInteger();
        Map<String, Integer> unsafe = new HashMap<>();
        unsafe.put(KEY, 0);
        runConcurrently(unsafe, unsafeErrors);

        AtomicInteger safeErrors = new AtomicInteger();
        Map<String, Integer> safe = new ConcurrentHashMap<>();
        safe.put(KEY, 0);
        runConcurrently(safe, safeErrors);

        int expected = THREADS * ITERATIONS;
        Integer unsafeValue = unsafe.get(KEY);
        Integer safeValue = safe.get(KEY);

        evidence.fact("期待される合計", expected);
        evidence.fact("HashMap の結果", unsafeValue);
        evidence.fact("HashMap の消失件数", unsafeValue == null ? "n/a" : (expected - unsafeValue));
        evidence.fact("HashMap 実行中の例外数", unsafeErrors.get());
        evidence.fact("ConcurrentHashMap の結果", safeValue);
        evidence.fact("ConcurrentHashMap 実行中の例外数", safeErrors.get());

        evidence.expectEquals("ConcurrentHashMap.merge はアトミックなので正確だ", expected, safeValue);
        evidence.expectEquals("ConcurrentHashMap は例外なく完走する", 0, safeErrors.get());
        evidence.expectFlaky("HashMap では更新消失または例外が発生する",
                unsafeValue == null || unsafeValue < expected || unsafeErrors.get() > 0);

        evidence.note("JDK 7 の無限ループ(resize 時のリンク逆転)は JDK 8 で消えたが、更新消失とデータ構造の破損はそのまま残っている。");
        evidence.note("Collections.synchronizedMap は複合操作(get してから put)まではアトミックにできない — compute/merge 系が必要だ。");
    }

    private void runConcurrently(Map<String, Integer> map, AtomicInteger errors) throws Exception {
        ExecutorService pool = Executors.newFixedThreadPool(THREADS);
        CountDownLatch start = new CountDownLatch(1);
        CountDownLatch done = new CountDownLatch(THREADS);
        try {
            for (int t = 0; t < THREADS; t++) {
                pool.submit(() -> {
                    try {
                        start.await();
                        for (int i = 0; i < ITERATIONS; i++) {
                            map.merge(KEY, 1, Integer::sum);
                        }
                    } catch (Throwable e) {
                        errors.incrementAndGet();
                    } finally {
                        done.countDown();
                    }
                });
            }
            start.countDown();
            done.await(30, TimeUnit.SECONDS);
        } finally {
            pool.shutdownNow();
        }
    }
}
