package io.webboy.verify.labs.jpa;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.orm.ObjectOptimisticLockingFailureException;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.UUID;

@Component
public class OptimisticLockCase extends VerificationCase {

    private final NoteRepository notes;
    private final TransactionTemplate tx;

    public OptimisticLockCase(NoteRepository notes, TransactionTemplate tx) {
        this.notes = notes;
        this.tx = tx;
    }

    @Override
    public String id() {
        return "JPA-04";
    }

    @Override
    public String category() {
        return "jpa";
    }

    @Override
    public String question() {
        return "楽観ロック(@Version)はいつ、どの例外で衝突を知らせますか？";
    }

    @Override
    public String claim() {
        return "UPDATE の WHERE 句に version が付き、影響行が 0 なら flush 時に ObjectOptimisticLockingFailureException が出る";
    }

    @Override
    protected void verify(Evidence evidence) {
        String tag = UUID.randomUUID().toString().substring(0, 8);
        Long id = tx.execute(status -> notes.save(new Note("optimistic-" + tag)).getId());

        Note stale = tx.execute(status -> notes.findById(id).orElseThrow());
        Long staleVersion = stale.getVersion();

        tx.executeWithoutResult(status -> {
            Note fresh = notes.findById(id).orElseThrow();
            fresh.setText("updated-by-other-" + tag);
        });

        Long currentVersion = tx.execute(status -> notes.findById(id).orElseThrow().getVersion());

        String outcome;
        try {
            tx.executeWithoutResult(status -> {
                stale.setText("conflicting-" + tag);
                notes.save(stale);
            });
            outcome = "例外なし (衝突未検出)";
        } catch (ObjectOptimisticLockingFailureException e) {
            outcome = "ObjectOptimisticLockingFailureException";
        }

        String finalText = tx.execute(status -> notes.findById(id).orElseThrow().getText());

        evidence.fact("読んでおいた(stale)バージョン", staleVersion);
        evidence.fact("別トランザクションの更新後のバージョン", currentVersion);
        evidence.fact("stale エンティティの保存結果", outcome);
        evidence.fact("最終テキスト", finalText);

        evidence.expect("別トランザクションの更新で version が増える", currentVersion > staleVersion);
        evidence.expectEquals("stale バージョンで保存すると楽観ロック例外が出る",
                "ObjectOptimisticLockingFailureException", outcome);
        evidence.expect("衝突した更新は反映されない", !finalText.startsWith("conflicting-"));

        evidence.note("楽観ロックは「衝突はまれだ」という前提の上にある — 衝突が多いと再試行コストが悲観ロックより大きくなる。");
        evidence.note("再試行は必ず新しいトランザクションで、エンティティを読み直してから行う。");
    }
}
