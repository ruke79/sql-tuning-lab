package io.webboy.verify.labs.spring;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import io.webboy.verify.labs.jpa.NoteRepository;
import org.springframework.stereotype.Component;

import java.util.UUID;

@Component
public class CheckedExceptionRollbackCase extends VerificationCase {

    private final CheckedExceptionService service;
    private final NoteRepository notes;

    public CheckedExceptionRollbackCase(CheckedExceptionService service, NoteRepository notes) {
        this.service = service;
        this.notes = notes;
    }

    @Override
    public String id() {
        return "SPRING-04";
    }

    @Override
    public String category() {
        return "spring";
    }

    @Override
    public String question() {
        return "@Transactional はどの例外でロールバックしますか？";
    }

    @Override
    public String claim() {
        return "既定では RuntimeException/Error のみロールバックし、checked 例外はコミットされる — rollbackFor で明示する必要がある";
    }

    @Override
    protected void verify(Evidence evidence) {
        String tag = UUID.randomUUID().toString().substring(0, 8);

        String checkedText = "checked-" + tag;
        try {
            service.writeThenThrowChecked(checkedText);
        } catch (Exception ignored) {
            // 想定どおりの例外
        }

        String rollbackForText = "rollbackfor-" + tag;
        try {
            service.writeThenThrowCheckedWithRollbackFor(rollbackForText);
        } catch (Exception ignored) {
            // 想定どおりの例外
        }

        String runtimeText = "runtime-" + tag;
        try {
            service.writeThenThrowRuntime(runtimeText);
        } catch (RuntimeException ignored) {
            // 想定どおりの例外
        }

        long checkedCount = notes.countByText(checkedText);
        long rollbackForCount = notes.countByText(rollbackForText);
        long runtimeCount = notes.countByText(runtimeText);

        evidence.fact("checked 例外後に残った行", checkedCount);
        evidence.fact("rollbackFor=Exception 後に残った行", rollbackForCount);
        evidence.fact("RuntimeException 後に残った行", runtimeCount);

        evidence.expectEquals("checked 例外はロールバックされずコミットされる", 1L, checkedCount);
        evidence.expectEquals("rollbackFor を指定すると checked 例外もロールバックされる", 0L, rollbackForCount);
        evidence.expectEquals("RuntimeException は既定のロールバック対象だ", 0L, runtimeCount);

        evidence.note("Spring が checked 例外を「業務例外 = 回復可能」とみなすためで、JTA/EJB の慣例に従ったものだ。");
    }
}
