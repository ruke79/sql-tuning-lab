package io.webboy.verify.labs.jvm;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.regex.Pattern;

/** Q67 — CPU 100% の常連原因である正規表現の破滅的バックトラッキング。 */
@Component
public class RedosCase extends VerificationCase {

    /**
     * 爆発するパターン。繰り返されるグループの<b>本体が非決定的</b>({@code .*a} — どこまで消費するか決まらない)なので、
     * 外側の {@code {12}} がその分割をすべて試す。
     */
    private static final Pattern VULNERABLE = Pattern.compile("(.*a){12}b");

    /** 同じパターンをアトミックグループで包んだもの。グループの中へ戻らないので爆発が消える。 */
    private static final Pattern ATOMIC_FIX = Pattern.compile("(?>.*a){12}b");

    /**
     * 教科書に必ず出てくる例。このラボが元々使っていたパターンだが <b>Java 17 では爆発しない</b>
     * — 繰り返しの本体が単一の文字クラスで決定的なので、エンジンが戻る必要がない。
     * 観測値としてだけ残し、判定には使わない(§ 下のメモ)。
     */
    private static final Pattern TEXTBOOK = Pattern.compile("^(a+)+$");

    // (.*a){12}b 基準の実測: n=16 で約 1.4ms、n=22 で約 63ms — 40 倍以上開く。
    private static final int SHORT_LENGTH = 16;
    private static final int LONG_LENGTH = 22;

    @Override
    public String id() {
        return "JVM-06";
    }

    @Override
    public String category() {
        return "jvm";
    }

    @Override
    public String question() {
        return "CPU 使用率が 100% に張り付いているとき、どんな原因を疑いますか?";
    }

    @Override
    public String claim() {
        return "ネストした量指定子を持つ正規表現は、入力長に対して指数的に時間が伸びる — 1 スレッドが CPU 1 コアを掴んだまま戻ってこない";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        // JIT ウォームアップ。これを外すと最初の測定がインタプリタで走り、倍率がぼやける。
        for (int i = 0; i < 5; i++) {
            measure(VULNERABLE, input(SHORT_LENGTH));
        }

        long shortMicros = measure(VULNERABLE, input(SHORT_LENGTH));
        long longMicros = measure(VULNERABLE, input(LONG_LENGTH));
        long atomicMicros = measure(ATOMIC_FIX, input(LONG_LENGTH));
        long textbookMicros = measure(TEXTBOOK, input(LONG_LENGTH) + "!");

        int grew = LONG_LENGTH - SHORT_LENGTH;
        double ratio = shortMicros <= 0 ? Double.NaN : (double) longMicros / shortMicros;

        evidence.fact("脆弱なパターン", VULNERABLE.pattern());
        evidence.fact("同じパターン + アトミックグループ", ATOMIC_FIX.pattern());
        evidence.fact("入力長 " + SHORT_LENGTH + " のマッチ時間(us)", shortMicros);
        evidence.fact("入力長 " + LONG_LENGTH + " のマッチ時間(us)", longMicros);
        evidence.fact("長さ " + grew + " 増加による倍率", String.format("%.1f", ratio));
        evidence.fact("アトミックグループで直した後の同じ入力(us)", atomicMicros);
        evidence.fact("教科書の例 " + TEXTBOOK.pattern() + " の同じ長さでのマッチ時間(us)", textbookMicros);

        evidence.expect("脆弱なパターンは入力が " + grew + " 文字増えるだけで時間が何倍にも伸びる",
                longMicros > shortMicros * 3);
        evidence.expect("アトミックグループでバックトラッキングを防ぐと、同じ入力が即座に終わる",
                atomicMicros * 10 < longMicros);

        evidence.note("爆発の条件は「ネストした量指定子」という形ではなく「繰り返されるグループの本体が非決定的か」だ。(.*a){12} は .* がどこまで消費するか決まらないので、外側の繰り返しがその分割をすべて試す — だから入力が少し長くなるだけで時間が倍々に跳ね上がる。");
        evidence.note("逆に教科書の例 ^(a+)+$ は Java 17 では爆発しない(上の観測値)。繰り返しの本体が単一の文字クラスで決定的なので、エンジンが戻る必要がないからだ。このラボも最初はこのパターンを使っていたが、時間がまったく伸びなかったので原因を調べた — 「ネストした量指定子を使えば必ず爆発する」と覚えた回答は、実物の前では再現しないことがある。");
        evidence.note("実務の防御策: 入力長の上限、アトミックグループ(?>...)・強欲な量指定子(*+)、ユーザー入力から正規表現を作らない、別スレッド + タイムアウト、または RE2 系(線形時間)エンジンの使用。");
        evidence.note("調査手順は top -H でスレッドを特定 → スレッド ID を 16 進数に変換 → jstack ダンプで同じ位置が繰り返し現れるかを確認、だ。");
    }

    /** 'b' がないので絶対にマッチしない — エンジンはすべての分割を試し尽くしてからようやく失敗する。 */
    private String input(int aCount) {
        return "a".repeat(aCount);
    }

    /**
     * マッチをデーモンスレッドで回し、万一暴走しても検証自体は終わるようにする。
     *
     * @return 経過時間(マイクロ秒)。ミリ秒で測ると短い側が 0~1 に潰れて倍率が取れない。
     */
    private long measure(Pattern pattern, String input) throws Exception {
        AtomicLong elapsed = new AtomicLong(-1);
        Thread worker = new Thread(() -> {
            long began = System.nanoTime();
            pattern.matcher(input).matches();
            elapsed.set((System.nanoTime() - began) / 1_000L);
        }, "redos-probe");
        worker.setDaemon(true);
        worker.start();
        worker.join(TimeUnit.SECONDS.toMillis(20));
        return elapsed.get() < 0 ? TimeUnit.SECONDS.toMicros(20) : elapsed.get();
    }
}
