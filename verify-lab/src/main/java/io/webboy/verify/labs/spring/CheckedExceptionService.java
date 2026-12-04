package io.webboy.verify.labs.spring;

import io.webboy.verify.labs.jpa.Note;
import io.webboy.verify.labs.jpa.NoteRepository;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

@Service
public class CheckedExceptionService {

    private final NoteRepository notes;

    public CheckedExceptionService(NoteRepository notes) {
        this.notes = notes;
    }

    /** 既定ルール: RuntimeException/Error のみロールバック。checked 例外はコミットされる。 */
    @Transactional
    public void writeThenThrowChecked(String text) throws Exception {
        notes.save(new Note(text));
        throw new Exception("checked exception");
    }

    /** rollbackFor で checked 例外もロールバック対象に含める。 */
    @Transactional(rollbackFor = Exception.class)
    public void writeThenThrowCheckedWithRollbackFor(String text) throws Exception {
        notes.save(new Note(text));
        throw new Exception("checked exception");
    }

    @Transactional
    public void writeThenThrowRuntime(String text) {
        notes.save(new Note(text));
        throw new IllegalStateException("runtime exception");
    }
}
