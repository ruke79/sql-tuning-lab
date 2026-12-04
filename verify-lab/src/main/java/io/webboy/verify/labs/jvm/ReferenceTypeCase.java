package io.webboy.verify.labs.jvm;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.lang.ref.ReferenceQueue;
import java.lang.ref.SoftReference;
import java.lang.ref.WeakReference;

@Component
public class ReferenceTypeCase extends VerificationCase {

    @Override
    public String id() {
        return "JVM-04";
    }

    @Override
    public String category() {
        return "jvm";
    }

    @Override
    public String question() {
        return "Strong / Soft / Weak 参照の違いは何で、キャッシュ実装にどう使われますか？";
    }

    @Override
    public String claim() {
        return "Weak は GC が走るとすぐ回収され、Soft はメモリが不足するまで生き残る";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        ReferenceQueue<byte[]> queue = new ReferenceQueue<>();

        byte[] weakTarget = new byte[1024];
        WeakReference<byte[]> weak = new WeakReference<>(weakTarget, queue);

        byte[] softTarget = new byte[1024];
        SoftReference<byte[]> soft = new SoftReference<>(softTarget);

        byte[] strongTarget = new byte[1024];
        WeakReference<byte[]> weakButStronglyHeld = new WeakReference<>(strongTarget);

        weakTarget = null;
        softTarget = null;

        System.gc();
        Thread.sleep(200);
        Object enqueued = queue.poll();

        evidence.fact("GC 後の WeakReference.get()", weak.get() == null ? "null (回収済み)" : "生存");
        evidence.fact("GC 後の SoftReference.get()", soft.get() == null ? "null (回収済み)" : "生存");
        evidence.fact("強参照が残っている WeakReference.get()",
                weakButStronglyHeld.get() == null ? "null" : "生存");
        evidence.fact("ReferenceQueue に登録済み", enqueued != null);
        evidence.fact("最大ヒープ(MB)", Runtime.getRuntime().maxMemory() / (1024 * 1024));

        evidence.expect("強参照があれば Weak の対象も回収されない", weakButStronglyHeld.get() != null);
        evidence.expectFlaky("GC が走ると Weak の対象は回収される", weak.get() == null);
        evidence.expectFlaky("メモリに余裕があれば Soft の対象は生き残る", soft.get() != null);

        evidence.note("System.gc() は要求にすぎず保証ではない — このケースが nondeterministic である理由だ。");
        evidence.note("WeakHashMap はキーが Weak、値が Strong なので、値がキーを参照していると決して回収されない。");
        evidence.note("Soft 参照キャッシュは GC 圧力の解消が遅れ、かえって GC 時間を増やしうるので、実務では Caffeine のようなサイズベースのキャッシュが好まれる。");
        evidence.note("強参照確認用ダミーの長さ: " + strongTarget.length);
    }
}
