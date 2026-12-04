package io.webboy.verify.labs.concurrency;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.util.concurrent.TimeUnit;

@Component
public class VolatileVisibilityCase extends VerificationCase {

    private static final long DEADLINE_MILLIS = 3_000L;
    /**
     * 信号を遅く送るほど、スピンループがコンパイルされる時間が増える。
     * 300ms ではウォームアップを入れても 8 回中 1 回がコンパイル前に信号を受け取り、再現に失敗した。
     */
    private static final long SIGNAL_AFTER_MILLIS = 800L;

    /**
     * 測定前に同じループを一度回し、JIT にコンパイルさせる。
     *
     * <p>これがないと、マシンが忙しいときに<b>信号が来る 300ms 以内にコンパイルが終わらず</b>、
     * インタプリタが毎回フィールドを読み直すので、通常フィールドでも変更が見えて「見えない」が再現しない。
     * 実際に 8 回中 2 回がそのようにぶれ、そのときの観測値は例外なく {@code plain = 300ms}(=信号時刻)だった。
     */
    private static final long WARMUP_MILLIS = 600L;

    private boolean plainFlag = true;
    private volatile boolean volatileFlag = true;

    @Override
    public String id() {
        return "CON-03";
    }

    @Override
    public String category() {
        return "concurrency";
    }

    @Override
    public String question() {
        return "volatile は何を保証し、何を保証しませんか?";
    }

    @Override
    public String claim() {
        return "volatile は可視性と並べ替え禁止を保証する(原子性ではない)。通常フィールドは別スレッドから変更が見えないことがある";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        // 信号を送らずに一度ずつ回し、2 つのループをコンパイルさせる(上の WARMUP_MILLIS の説明を参照)。
        long warmupPlain = spin(false, WARMUP_MILLIS, false);
        long warmupVolatile = spin(true, WARMUP_MILLIS, false);

        plainFlag = true;
        long plainElapsed = spin(false, DEADLINE_MILLIS, true);

        volatileFlag = true;
        long volatileElapsed = spin(true, DEADLINE_MILLIS, true);

        boolean plainStoppedEarly = plainElapsed < DEADLINE_MILLIS - 500;
        boolean volatileStoppedEarly = volatileElapsed < DEADLINE_MILLIS - 500;

        evidence.fact("ウォームアップのスピン(ms) — 通常 / volatile", warmupPlain + " / " + warmupVolatile);
        evidence.fact("通常フィールドのループ終了まで(ms)", plainElapsed);
        evidence.fact("volatile フィールドのループ終了まで(ms)", volatileElapsed);
        evidence.fact("タイムアウト上限(ms)", DEADLINE_MILLIS);
        evidence.fact("信号時刻(ms)", SIGNAL_AFTER_MILLIS);
        evidence.fact("通常フィールドが信号を受け取ったか", plainStoppedEarly);

        evidence.expect("volatile フィールドの変更は別スレッドからすぐ見える", volatileStoppedEarly);
        evidence.expectFlaky("通常フィールドは変更が見えず、ループがタイムアウトまで回る", !plainStoppedEarly);

        evidence.note("この結果は JIT 最適化(ホイスティング)の有無に依存する — インタプリタモードや短い実行では見えることもある。そのためこのケースは測定前に同じループを " + WARMUP_MILLIS + "ms 回してコンパイルを済ませておく。ウォームアップを抜くと、マシンが忙しいときに信号(" + SIGNAL_AFTER_MILLIS + "ms)よりコンパイルが遅れ、通常フィールドなのに変更が見えて再現に失敗する — 実際に 8 回中 2 回そうなり、そのときの値はちょうど " + SIGNAL_AFTER_MILLIS + "ms だった。");
        evidence.note("裏を返せば、この「見えない」は JVM が保証する動作ではなく、**最適化が生んだ観測可能な症状**である。そのため判定を `expectFlaky` にしている — 見えない現象が再現しなかったからといって回答が誤りなわけではない。");
        evidence.note("「たまたま動く」は正しさの根拠ではない。JMM が保証しないものに依存してはならない、というのがこの実験の要点である。");
        evidence.note("volatile は count++ のような複合演算の原子性は保証しない — CON-02 参照。");
    }

    /**
     * @param durationMillis スピンの上限
     * @param signal         {@link #SIGNAL_AFTER_MILLIS} の後にフラグを下ろすか(ウォームアップでは下ろさない)
     */
    private long spin(boolean useVolatile, long durationMillis, boolean signal) throws Exception {
        long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(durationMillis);
        Thread spinner = new Thread(() -> {
            long spins = 0;
            if (useVolatile) {
                while (volatileFlag && System.nanoTime() < deadline) {
                    spins++;
                }
            } else {
                while (plainFlag && System.nanoTime() < deadline) {
                    spins++;
                }
            }
            if (spins < 0) {
                throw new IllegalStateException("最適化防止用 — 到達しない");
            }
        }, "visibility-spinner");
        spinner.setDaemon(true);

        long began = System.nanoTime();
        spinner.start();
        if (signal) {
            Thread.sleep(SIGNAL_AFTER_MILLIS);
            if (useVolatile) {
                volatileFlag = false;
            } else {
                plainFlag = false;
            }
        }
        spinner.join(durationMillis + 2_000L);
        return (System.nanoTime() - began) / 1_000_000L;
    }
}
