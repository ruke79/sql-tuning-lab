package io.webboy.verify.labs.concurrency;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.LongAdder;

@Component
public class CounterStrategyCase extends VerificationCase {

    private static final int THREADS = 8;
    private static final int ITERATIONS = 200_000;

    /** 測定前に一度回して JIT コンパイルと LongAdder のセル拡張を済ませておく。 */
    private static final int WARMUP_ITERATIONS = 20_000;

    /** マシンが忙しいと1回の測定が丸ごと遅れる。複数回測って最速値を使う。 */
    private static final int ROUNDS = 5;

    private long guarded;

    @Override
    public String id() {
        return "CON-02";
    }

    @Override
    public String category() {
        return "concurrency";
    }

    @Override
    public String question() {
        return "カウンタを synchronized、AtomicLong、LongAdder で実装したときの違いは何ですか？";
    }

    @Override
    public String claim() {
        return "3つとも正確だが、競合が激しいほど LongAdder が有利だ — セル分散で CAS の再試行を減らすからである";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        Object lock = new Object();
        guarded = 0;
        AtomicLong atomic = new AtomicLong();
        LongAdder adder = new LongAdder();

        Runnable syncWork = () -> {
            synchronized (lock) {
                guarded++;
            }
        };
        Runnable atomicWork = atomic::incrementAndGet;
        Runnable adderWork = adder::increment;

        List<Measurement> measured = measureInterleaved(List.of(syncWork, atomicWork, adderWork));
        Measurement sync = measured.get(0);
        Measurement atomicRun = measured.get(1);
        Measurement adderRun = measured.get(2);
        long syncValue = guarded;

        // ウォームアップも同じカウンタを増やす(LongAdder のセル拡張はインスタンスに残ってこそ意味があるので
        // ウォームアップ用インスタンスを別に使えない)。そのため期待合計にウォームアップ分も含める —
        // ここを入れ忘れて「測定は直したのに正確性の検証が壊れる」状態を一度作ってしまった。
        long expectedAfterRuns = (long) THREADS * (WARMUP_ITERATIONS + (long) ITERATIONS * ROUNDS);

        evidence.fact("スレッド数 / スレッドあたりの増分", THREADS + " / " + ITERATIONS);
        evidence.fact("測定方式",
                "ウォームアップ " + WARMUP_ITERATIONS + "回の後、3方式を交互に " + ROUNDS + "回測定し最小値を使用");
        evidence.fact("期待合計(ウォームアップ + 測定 " + ROUNDS + "回)", expectedAfterRuns);
        evidence.fact("synchronized 結果 / 最小所要(ms)", syncValue + " / " + sync.best());
        evidence.fact("AtomicLong 結果 / 最小所要(ms)", atomic.get() + " / " + atomicRun.best());
        evidence.fact("LongAdder 結果 / 最小所要(ms)", adder.sum() + " / " + adderRun.best());
        evidence.fact("測定回ごとの所要(ms) — sync / atomic / adder",
                sync.rounds() + " / " + atomicRun.rounds() + " / " + adderRun.rounds());
        evidence.fact("LongAdder が AtomicLong より速い倍率",
                adderRun.best() <= 0 ? "測定不能" : String.format("%.1f倍", (double) atomicRun.best() / adderRun.best()));
        evidence.fact("利用可能コア数", Runtime.getRuntime().availableProcessors());

        evidence.expectEquals("synchronized は正確である", expectedAfterRuns, syncValue);
        evidence.expectEquals("AtomicLong は正確である", expectedAfterRuns, atomic.get());
        evidence.expectEquals("LongAdder は正確である", expectedAfterRuns, adder.sum());
        evidence.expectFlaky("高競合下では LongAdder が AtomicLong より速い",
                adderRun.best() < atomicRun.best());

        evidence.note("LongAdder の sum() はスナップショットではない — 正確な瞬間値が必要なら AtomicLong を使う。");
        evidence.note("この測定は JMH ではなく壁時計による測定なので、絶対値ではなく「桁」だけを信頼する。ただし2点は必ず押さえる必要がある — **ウォームアップ**(JIT コンパイル前だと3方式ともインタプリタ速度なので差が潰れ、LongAdder はセルがまだ拡張されておらず AtomicLong と同じになる)と、**複数回測って最小値を使うこと**(マシンが忙しいと1回分が丸ごと遅れる)だ。");
        evidence.note("これはこのラボが実際に経験したことだ。最初はウォームアップなしで1回だけ測り、そのときこの項目は9回中6回 INCONCLUSIVE で揺れた。より大きな原因は別にあった — 処理を `Consumer<Integer>` で受け取っていたため**毎回の反復でオートボクシング**が起き(スレッドあたり20万個)、その割り当てコストが CAS 競合の差を丸ごと覆い隠していた。`Runnable` に変えると LongAdder は1桁ミリ秒まで下がった。");
        evidence.note("もう1点 — 3方式は**交互に**測る必要がある。1方式をまとめて測り切ってから次に移ると、その間に負荷が変わったとき片方だけが損をする。全件実行で実際にそうして逆転した(AtomicLong が静かな瞬間を捉えて 24ms、LongAdder 34ms)。このラボは回ごとに sync → atomic → adder の順で回して測る。");
        evidence.note("それでもこの項目は `expectFlaky` として残しておく。4コアのマシンで他の処理と CPU を分け合うと LongAdder のセル分散の利点が減り、実際に逆転しうる。原稿も「競合が激しいほど有利」と条件付きで述べており、その条件が成り立たない環境では **INCONCLUSIVE が正直な答え**だ。");
        evidence.note("測定コードが測定対象を覆い隠す典型例だ。「ベンチマークで差が見えない」なら対象よりハーネスを先に疑うべきだ — ボクシング、ウォームアップ不足、デッドコード除去(JIT)、1回だけの測定が常連である。");
    }

    /**
     * @param rounds 回ごとの所要(ms)
     */
    private record Measurement(List<Long> rounds) {
        long best() {
            return rounds.stream().mapToLong(Long::longValue).min().orElse(-1);
        }
    }

    /**
     * ウォームアップ後に {@link #ROUNDS} 回測定するが、<b>回ごとに3方式を交互に</b>測る。
     *
     * <p>1方式をまとめて測り切ってから次に移ると、その間にマシンの負荷が変わったとき
     * <b>片方だけが損をする。</b>実際に全件実行(87個のケースが先に回った後)でそうして逆転した —
     * AtomicLong が静かな瞬間を捉えて 24ms、LongAdder は 34ms になった。
     * 交互に測れば負荷変動が3方式に均等にかかる。
     */
    private List<Measurement> measureInterleaved(List<Runnable> works) throws Exception {
        for (Runnable work : works) {
            race(work, WARMUP_ITERATIONS);
        }
        List<List<Long>> rounds = new ArrayList<>();
        for (int i = 0; i < works.size(); i++) {
            rounds.add(new ArrayList<>());
        }
        for (int round = 0; round < ROUNDS; round++) {
            for (int i = 0; i < works.size(); i++) {
                rounds.get(i).add(race(works.get(i), ITERATIONS));
            }
        }
        return rounds.stream().map(Measurement::new).toList();
    }

    /**
     * 処理を {@link Runnable} で受け取ることが重要だ。{@code Consumer<Integer>} で受け取ると
     * 反復ごとにオートボクシングが起き、<b>割り当てコストが競合の差を覆い隠してしまう</b>。
     */
    private long race(Runnable work, int iterations) throws Exception {
        ExecutorService pool = Executors.newFixedThreadPool(THREADS);
        CountDownLatch start = new CountDownLatch(1);
        CountDownLatch done = new CountDownLatch(THREADS);
        try {
            for (int t = 0; t < THREADS; t++) {
                pool.submit(() -> {
                    try {
                        start.await();
                        for (int i = 0; i < iterations; i++) {
                            work.run();
                        }
                    } catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                    } finally {
                        done.countDown();
                    }
                });
            }
            long began = System.nanoTime();
            start.countDown();
            done.await(60, TimeUnit.SECONDS);
            return (System.nanoTime() - began) / 1_000_000L;
        } finally {
            pool.shutdownNow();
        }
    }
}
