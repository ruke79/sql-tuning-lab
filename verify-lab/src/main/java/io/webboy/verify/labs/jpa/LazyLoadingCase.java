package io.webboy.verify.labs.jpa;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.hibernate.LazyInitializationException;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.List;

@Component
public class LazyLoadingCase extends VerificationCase {

    private final AuthorRepository authors;
    private final SeedService seed;
    private final TransactionTemplate tx;

    public LazyLoadingCase(AuthorRepository authors, SeedService seed, TransactionTemplate tx) {
        this.authors = authors;
        this.seed = seed;
        this.tx = tx;
    }

    @Override
    public String id() {
        return "JPA-03";
    }

    @Override
    public String category() {
        return "jpa";
    }

    @Override
    public String question() {
        return "LazyInitializationException はいつ発生し、OSIV とどう関係しますか？";
    }

    @Override
    public String claim() {
        return "永続性コンテキストが閉じた後に遅延ロードのプロキシに触れると例外が出る。OSIV=false ならトランザクションの外で再現する";
    }

    @Override
    protected void verify(Evidence evidence) {
        seed.ensureSeeded();

        Author detached = tx.execute(status -> authors.findAll().get(0));

        String lazyOutcome;
        try {
            int size = detached.getBooks().size();
            lazyOutcome = "ロード成功 (size=" + size + ")";
        } catch (LazyInitializationException e) {
            lazyOutcome = "LazyInitializationException";
        }

        List<Author> fetched = tx.execute(status -> authors.findAllWithBooks());
        String fetchJoinOutcome;
        try {
            int size = fetched.get(0).getBooks().size();
            fetchJoinOutcome = "ロード成功 (size=" + size + ")";
        } catch (LazyInitializationException e) {
            fetchJoinOutcome = "LazyInitializationException";
        }

        evidence.fact("トランザクション外での遅延コレクションへのアクセス", lazyOutcome);
        evidence.fact("fetch join で事前ロードしてからアクセス", fetchJoinOutcome);

        evidence.expectEquals("準永続(detached)状態では遅延ロードは失敗する", "LazyInitializationException", lazyOutcome);
        evidence.expect("fetch join でロードしておけばトランザクション外でも安全だ",
                fetchJoinOutcome.startsWith("ロード成功"));

        evidence.note("spring.jpa.open-in-view=true(既定値)だとこの例外は隠れるが、その代わりコネクションをビューのレンダリングまで掴み続ける。");
        evidence.note("このラボは open-in-view=false に設定してある — だから例外がそのまま表に出る。");
    }
}
