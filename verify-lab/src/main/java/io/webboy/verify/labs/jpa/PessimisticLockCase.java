package io.webboy.verify.labs.jpa;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

/** Q97 — 悲観的ロックは他のトランザクションを実際に「待たせる」。 */
@Component
public class PessimisticLockCase extends VerificationCase {

    private static final long HOLD_MILLIS = 600L;

    private final NoteRepository notes;
    private final TransactionTemplate tx;

    public PessimisticLockCase(NoteRepository notes, TransactionTemplate tx) {
        this.notes = notes;
        this.tx = tx;
    }

    @Override
    public String id() {
        return "JPA-07";
    }

    @Override
    public String category() {
        return "jpa";
    }

    @Override
    public String question() {
        return "悲観的ロックと楽観的ロックは、実際の動作がどう違いますか?";
    }

    @Override
    public String claim() {
        return "悲観的ロック(SELECT FOR UPDATE)は競合時に後のトランザクションをロック解放までブロックする — ロック区間内に長い処理を入れると全体のスループットが落ちる";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        String tag = UUID.randomUUID().toString().substring(0, 8);
        Long id = tx.execute(status -> notes.save(new Note("pess-" + tag)).getId());

        CountDownLatch acquired = new CountDownLatch(1);
        AtomicLong holderElapsed = new AtomicLong();

        Thread holder = new Thread(() -> tx.executeWithoutResult(status -> {
            Note locked = notes.findByIdForUpdate(id).orElseThrow();
            locked.setText("held-by-holder-" + tag);
            acquired.countDown();
            long began = System.nanoTime();
            sleep(HOLD_MILLIS);
            holderElapsed.set((System.nanoTime() - began) / 1_000_000L);
        }), "pessimistic-holder");
        holder.setDaemon(true);
        holder.start();

        boolean started = acquired.await(5, TimeUnit.SECONDS);

        // (a) ロックをかけない単純な読み取りは待たない
        long readBegan = System.nanoTime();
        String plainRead = tx.execute(status -> notes.findById(id).orElseThrow().getText());
        long plainReadMillis = (System.nanoTime() - readBegan) / 1_000_000L;

        // (b) 同じ行を再び FOR UPDATE で取ると、holder がコミットするまで待つ
        AtomicReference<String> waiterText = new AtomicReference<>();
        long waitBegan = System.nanoTime();
        tx.executeWithoutResult(status -> waiterText.set(notes.findByIdForUpdate(id).orElseThrow().getText()));
        long waitedMillis = (System.nanoTime() - waitBegan) / 1_000_000L;

        holder.join(5_000);

        evidence.fact("holder がロックを取得したか", started);
        evidence.fact("holder のロック保持時間(ms)", holderElapsed.get());
        evidence.fact("ロックなし読み取りの所要(ms)", plainReadMillis);
        evidence.fact("ロックなし読み取りが見た値", plainRead);
        evidence.fact("FOR UPDATE の待ち時間(ms)", waitedMillis);
        evidence.fact("待機後に見た値", waiterText.get());

        evidence.expect("ロックなし読み取りはブロックされない", plainReadMillis < HOLD_MILLIS);
        evidence.expectFlaky("FOR UPDATE はロック解放まで待つ", waitedMillis >= HOLD_MILLIS / 2);
        evidence.expect("待機後は holder がコミットした値を見る",
                ("held-by-holder-" + tag).equals(waiterText.get()));

        evidence.note("ロック区間内で外部 API を呼ぶと、その遅延がそのまま他のトランザクションの待ち時間になる(Q48・Q97 共通の原則)。");
        evidence.note("ロック取得順序を統一しないと、悲観的ロックはそのままデッドロックになる — DB-07 参照。");
    }

    private void sleep(long millis) {
        try {
            Thread.sleep(millis);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
