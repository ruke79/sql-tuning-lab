package io.webboy.verify.labs.concurrency;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.lang.management.ManagementFactory;
import java.lang.management.ThreadMXBean;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.locks.ReentrantLock;

@Component
public class DeadlockDetectionCase extends VerificationCase {

    @Override
    public String id() {
        return "CON-05";
    }

    @Override
    public String category() {
        return "concurrency";
    }

    @Override
    public String question() {
        return "デッドロックはどのように発生し、運用中にどう検知・予防しますか？";
    }

    @Override
    public String claim() {
        return "ロックの取得順序が食い違うとデッドロックが起きる。ThreadMXBean で検知でき、ロック順序を統一すれば予防できる";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        ReentrantLock lockA = new ReentrantLock();
        ReentrantLock lockB = new ReentrantLock();
        CountDownLatch bothHoldFirstLock = new CountDownLatch(2);
        AtomicBoolean interrupted1 = new AtomicBoolean();
        AtomicBoolean interrupted2 = new AtomicBoolean();

        Thread t1 = crossLockThread("deadlock-1", lockA, lockB, bothHoldFirstLock, interrupted1);
        Thread t2 = crossLockThread("deadlock-2", lockB, lockA, bothHoldFirstLock, interrupted2);
        t1.start();
        t2.start();

        Thread.sleep(500);

        ThreadMXBean mx = ManagementFactory.getThreadMXBean();
        long[] deadlocked = mx.findDeadlockedThreads();
        int deadlockedCount = deadlocked == null ? 0 : deadlocked.length;

        t1.interrupt();
        t2.interrupt();
        t1.join(3_000);
        t2.join(3_000);

        boolean recovered = !t1.isAlive() && !t2.isAlive();
        long orderedElapsed = runWithConsistentLockOrder();

        evidence.fact("検知されたデッドロックスレッド数", deadlockedCount);
        evidence.fact("割り込みで t1 が回復", interrupted1.get());
        evidence.fact("割り込みで t2 が回復", interrupted2.get());
        evidence.fact("ロック順序統一版の所要時間(ms)", orderedElapsed);

        evidence.expectFlaky("ThreadMXBean がデッドロックスレッド 2 つを検知する", deadlockedCount >= 2);
        evidence.expect("lockInterruptibly を使えば割り込みで回復できる", recovered);
        evidence.expect("ロック順序を統一すればデッドロックなしで完了する", orderedElapsed < 3_000);

        evidence.note("synchronized で起きたデッドロックは割り込みでは解けない — だから回復可能性が必要なら ReentrantLock を使う。");
        evidence.note("運用での検知手段: jstack の 'Found one Java-level deadlock'、JMX ThreadMXBean、Micrometer JvmThreadDeadlockMetrics。");
        evidence.note("予防の定石は検知ではなく「すべてのコードが同じ順序でロックを取るようにすること」または tryLock のタイムアウトだ。");
    }

    private Thread crossLockThread(String name, ReentrantLock first, ReentrantLock second,
                                   CountDownLatch gate, AtomicBoolean interruptedFlag) {
        Thread thread = new Thread(() -> {
            try {
                first.lockInterruptibly();
                try {
                    gate.countDown();
                    gate.await();
                    second.lockInterruptibly();
                    second.unlock();
                } finally {
                    first.unlock();
                }
            } catch (InterruptedException e) {
                interruptedFlag.set(true);
                Thread.currentThread().interrupt();
            }
        }, name);
        thread.setDaemon(true);
        return thread;
    }

    private long runWithConsistentLockOrder() throws Exception {
        ReentrantLock lockA = new ReentrantLock();
        ReentrantLock lockB = new ReentrantLock();
        CountDownLatch done = new CountDownLatch(2);
        long began = System.nanoTime();
        for (int i = 0; i < 2; i++) {
            Thread thread = new Thread(() -> {
                for (int n = 0; n < 1_000; n++) {
                    lockA.lock();
                    try {
                        lockB.lock();
                        lockB.unlock();
                    } finally {
                        lockA.unlock();
                    }
                }
                done.countDown();
            }, "ordered-" + i);
            thread.setDaemon(true);
            thread.start();
        }
        done.await(5, TimeUnit.SECONDS);
        return (System.nanoTime() - began) / 1_000_000L;
    }
}
