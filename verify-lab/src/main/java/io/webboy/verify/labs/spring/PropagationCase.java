package io.webboy.verify.labs.spring;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import io.webboy.verify.labs.jpa.NoteRepository;
import org.springframework.stereotype.Component;

import java.util.UUID;

@Component
public class PropagationCase extends VerificationCase {

    private final PropagationService service;
    private final NoteRepository notes;

    public PropagationCase(PropagationService service, NoteRepository notes) {
        this.service = service;
        this.notes = notes;
    }

    @Override
    public String id() {
        return "SPRING-03";
    }

    @Override
    public String category() {
        return "spring";
    }

    @Override
    public String question() {
        return "REQUIRED と REQUIRES_NEW の違いをロールバックの観点から説明してください。";
    }

    @Override
    public String claim() {
        return "REQUIRES_NEW は物理的に別トランザクションなので外側がロールバックされても残り、REQUIRED は同じトランザクションなので一緒に消える";
    }

    @Override
    protected void verify(Evidence evidence) {
        String tag = UUID.randomUUID().toString().substring(0, 8);

        String outerNew = "outer-new-" + tag;
        String innerNew = "inner-new-" + tag;
        try {
            service.outerFailsAfterInnerRequiresNew(outerNew, innerNew);
        } catch (IllegalStateException expected) {
            evidence.fact("REQUIRES_NEW シナリオの例外", expected.getMessage());
        }

        String outerSame = "outer-same-" + tag;
        String innerSame = "inner-same-" + tag;
        try {
            service.outerFailsAfterInnerRequired(outerSame, innerSame);
        } catch (IllegalStateException expected) {
            evidence.fact("REQUIRED シナリオの例外", expected.getMessage());
        }

        long outerNewCount = notes.countByText(outerNew);
        long innerNewCount = notes.countByText(innerNew);
        long outerSameCount = notes.countByText(outerSame);
        long innerSameCount = notes.countByText(innerSame);

        evidence.fact("外側(REQUIRES_NEW シナリオ)の保存件数", outerNewCount);
        evidence.fact("内部 REQUIRES_NEW の保存件数", innerNewCount);
        evidence.fact("外側(REQUIRED シナリオ)の保存件数", outerSameCount);
        evidence.fact("内部 REQUIRED の保存件数", innerSameCount);

        evidence.expectEquals("外側トランザクションのデータはロールバックされる", 0L, outerNewCount);
        evidence.expectEquals("REQUIRES_NEW 内部のデータは生き残る", 1L, innerNewCount);
        evidence.expectEquals("REQUIRED シナリオでは外側もロールバック", 0L, outerSameCount);
        evidence.expectEquals("REQUIRED 内部も一緒にロールバックされる", 0L, innerSameCount);

        evidence.note("REQUIRES_NEW はコネクションをもう 1 本占有する — プールサイズの見積もりで必ず考慮する。");
    }
}
