package io.webboy.verify.labs.spring;

import io.webboy.verify.labs.jpa.Note;
import io.webboy.verify.labs.jpa.NoteRepository;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

@Service
public class PropagationService {

    private final NoteRepository notes;
    private final InnerTransactionService inner;

    public PropagationService(NoteRepository notes, InnerTransactionService inner) {
        this.notes = notes;
        this.inner = inner;
    }

    /** 外側トランザクションはロールバックされるが、REQUIRES_NEW で書いた内部トランザクションは生き残る。 */
    @Transactional
    public void outerFailsAfterInnerRequiresNew(String outerText, String innerText) {
        notes.save(new Note(outerText));
        inner.writeInNewTransaction(innerText);
        throw new IllegalStateException("意図的な失敗 — 外側トランザクションをロールバック");
    }

    /** 内部が REQUIRED なら同じトランザクションなので一緒にロールバックされる。 */
    @Transactional
    public void outerFailsAfterInnerRequired(String outerText, String innerText) {
        notes.save(new Note(outerText));
        inner.writeInSameTransaction(innerText);
        throw new IllegalStateException("意図的な失敗 — 外側トランザクションをロールバック");
    }
}
