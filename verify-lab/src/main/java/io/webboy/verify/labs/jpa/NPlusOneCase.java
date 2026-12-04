package io.webboy.verify.labs.jpa;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

@Component
public class NPlusOneCase extends VerificationCase {

    private final AuthorRepository authors;
    private final SeedService seed;
    private final HibernateStats stats;
    private final TransactionTemplate tx;

    public NPlusOneCase(AuthorRepository authors, SeedService seed, HibernateStats stats, TransactionTemplate tx) {
        this.authors = authors;
        this.seed = seed;
        this.stats = stats;
        this.tx = tx;
    }

    @Override
    public String id() {
        return "JPA-01";
    }

    @Override
    public String category() {
        return "jpa";
    }

    @Override
    public String question() {
        return "N+1 問題とは何か、実際にクエリが何回発行されるかを説明してください。";
    }

    @Override
    public String claim() {
        return "遅延ロードのコレクションを走査すると 1(親) + N(子) 回のクエリが発行され、fetch join なら 1 回に減る";
    }

    @Override
    protected void verify(Evidence evidence) {
        seed.ensureSeeded();

        long naive = stats.countStatements(() -> tx.executeWithoutResult(status ->
                authors.findAll().forEach(a -> a.getBooks().size())));

        long fetchJoin = stats.countStatements(() -> tx.executeWithoutResult(status ->
                authors.findAllWithBooks().forEach(a -> a.getBooks().size())));

        long expectedNaive = 1L + SeedService.AUTHORS;

        evidence.fact("著者数 (N)", SeedService.AUTHORS);
        evidence.fact("findAll() + コレクションアクセス時の SQL 数", naive);
        evidence.fact("fetch join 時の SQL 数", fetchJoin);

        evidence.expectEquals("遅延ロードは 1 + N 回の SQL を発生させる", expectedNaive, naive);
        evidence.expectEquals("fetch join は 1 回に減らす", 1L, fetchJoin);
        evidence.expect("fetch join のほうが常に少ない", fetchJoin < naive);

        evidence.note("コレクション fetch join をページングと併用すると Hibernate が全件をメモリに載せる(HHH90003004) — そのときは @BatchSize が正解だ。");
    }
}
