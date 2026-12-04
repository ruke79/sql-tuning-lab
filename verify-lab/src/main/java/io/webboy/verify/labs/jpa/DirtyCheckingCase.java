package io.webboy.verify.labs.jpa;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.UUID;

@Component
public class DirtyCheckingCase extends VerificationCase {

    private final NoteRepository notes;
    private final HibernateStats stats;
    private final TransactionTemplate tx;

    public DirtyCheckingCase(NoteRepository notes, HibernateStats stats, TransactionTemplate tx) {
        this.notes = notes;
        this.stats = stats;
        this.tx = tx;
    }

    @Override
    public String id() {
        return "JPA-02";
    }

    @Override
    public String category() {
        return "jpa";
    }

    @Override
    public String question() {
        return "JPA で save() を呼ばなくても UPDATE が発行されるのはなぜですか？";
    }

    @Override
    public String claim() {
        return "永続状態のエンティティはスナップショットと比較する変更検知(dirty checking)により、flush 時に UPDATE が自動生成される";
    }

    @Override
    protected void verify(Evidence evidence) {
        String before = "dirty-before-" + UUID.randomUUID().toString().substring(0, 8);
        String after = "dirty-after-" + UUID.randomUUID().toString().substring(0, 8);

        Long id = tx.execute(status -> notes.save(new Note(before)).getId());

        HibernateStats.Measured<Void> measured = stats.measure(() -> {
            tx.executeWithoutResult(status -> {
                Note managed = notes.findById(id).orElseThrow();
                managed.setText(after);
                // 意図的に save() を呼ばない
            });
            return null;
        });

        String reloaded = tx.execute(status -> notes.findById(id).orElseThrow().getText());

        evidence.fact("変更前のテキスト", before);
        evidence.fact("トランザクション終了後に取得したテキスト", reloaded);
        evidence.fact("save() なしで発生したエンティティ UPDATE 数", measured.entityUpdates());

        evidence.expectEquals("save() なしでも値が反映される", after, reloaded);
        evidence.expect("Hibernate 統計上 UPDATE が 1 件以上発生した", measured.entityUpdates() >= 1);

        evidence.note("逆に準永続(detached)状態では変更検知が働かない — merge が必要だ。");
        evidence.note("変更検知は flush 時に全エンティティをスナップショットと比較するので、永続性コンテキストに大量のエンティティを載せるとコストが大きくなる。");
    }
}
