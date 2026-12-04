package io.webboy.verify.labs.jpa;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

@Component
public class BatchSizeCase extends VerificationCase {

    private static final int BATCH_SIZE = 10;

    private final AuthorRepository authors;
    private final PublisherRepository publishers;
    private final SeedService seed;
    private final HibernateStats stats;
    private final TransactionTemplate tx;

    public BatchSizeCase(AuthorRepository authors, PublisherRepository publishers, SeedService seed,
                         HibernateStats stats, TransactionTemplate tx) {
        this.authors = authors;
        this.publishers = publishers;
        this.seed = seed;
        this.stats = stats;
        this.tx = tx;
    }

    @Override
    public String id() {
        return "JPA-05";
    }

    @Override
    public String category() {
        return "jpa";
    }

    @Override
    public String question() {
        return "ページングが必要で fetch join を使えないとき、N+1 をどう減らしますか？";
    }

    @Override
    public String claim() {
        return "@BatchSize(default_batch_fetch_size)を使うと子の取得が IN 句にまとめられ、1+N が 1+ceil(N/batch) に減る";
    }

    @Override
    protected void verify(Evidence evidence) {
        seed.ensureSeeded();

        long withoutBatch = stats.countStatements(() -> tx.executeWithoutResult(status ->
                authors.findAll().forEach(a -> a.getBooks().size())));

        long withBatch = stats.countStatements(() -> tx.executeWithoutResult(status ->
                publishers.findAll().forEach(p -> p.getMagazines().size())));

        long naiveForPublishers = 1L + SeedService.PUBLISHERS;
        long expectedBatched = 1L + (long) Math.ceil((double) SeedService.PUBLISHERS / BATCH_SIZE);

        evidence.fact("BatchSize なし — 親 " + SeedService.AUTHORS + "件の SQL 数", withoutBatch);
        evidence.fact("BatchSize " + BATCH_SIZE + " — 親 " + SeedService.PUBLISHERS + "件の SQL 数", withBatch);
        evidence.fact("BatchSize がなかった場合の予想 SQL 数", naiveForPublishers);
        evidence.fact("理論上の期待値 1+ceil(N/batch)", expectedBatched);

        evidence.expect("バッチフェッチは N+1 より SQL 数がはるかに少ない", withBatch < naiveForPublishers);
        evidence.expectEqualsFlaky("SQL 数が理論値と一致する", expectedBatched, withBatch);

        evidence.note("全体への適用は spring.jpa.properties.hibernate.default_batch_fetch_size で行う。");
        evidence.note("このラボではグローバル設定を有効にしていない — 有効にすると JPA-01 の N+1 再現が消える。");
    }
}
