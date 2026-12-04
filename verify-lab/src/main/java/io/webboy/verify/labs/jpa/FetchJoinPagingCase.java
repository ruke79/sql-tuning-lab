package io.webboy.verify.labs.jpa;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import jakarta.persistence.EntityManager;
import jakarta.persistence.PersistenceContext;
import org.hibernate.Version;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionTemplate;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Q99 — 1:N コレクションに fetch join をかけてページングするとどう切り出すか。<b>答えは Hibernate のバージョンによって異なる。</b>
 *
 * <ul>
 *   <li>Hibernate 6 (Spring Boot 3.3 · 6.5.x で実測): SQL に limit がない。全件を読んでメモリ上で
 *       切り出す(HHH90003004 警告)。大量データなら OOM。</li>
 *   <li>Hibernate 7 (Spring Boot 4.2 · 7.4.x で実測): ルートエンティティだけをサブクエリで
 *       {@code offset/fetch first} で切り出し、外側でコレクションを結合する。コレクションは切られない。</li>
 * </ul>
 *
 * 元の命題は 6 基準でしか書かれていなかったので、Boot 4.2 に上げた後 REFUTED になった
 * (docs/experiments.md X-4)。そこで期待値を実行中の Hibernate メジャーバージョンに応じて選ぶ。
 */
@Component
public class FetchJoinPagingCase extends VerificationCase {

    private static final int PAGE_SIZE = 2;

    private final SeedService seed;
    private final TransactionTemplate tx;

    @PersistenceContext
    private EntityManager em;

    public FetchJoinPagingCase(SeedService seed, TransactionTemplate tx) {
        this.seed = seed;
        this.tx = tx;
    }

    @Override
    public String id() {
        return "JPA-06";
    }

    @Override
    public String category() {
        return "jpa";
    }

    @Override
    public String question() {
        return "1対多コレクションに fetch join を使いながらページングすると何が起きますか？";
    }

    @Override
    public String claim() {
        return "Hibernate 6 まではコレクション fetch join + ページングに SQL の limit がなく、全件をメモリ上で切り出す(OOM の危険)。"
                + "Hibernate 7 からはルートエンティティをサブクエリで切り出して DB がページングし、コレクションは欠けなく埋める";
    }

    @Override
    protected void verify(Evidence evidence) {
        seed.ensureSeeded();

        String hibernateVersion = Version.getVersionString();
        // マニフェストがないクラスパス(シェーディング/IDE)では "[WORKING]" のようなプレースホルダが来る → -1
        Matcher m = Pattern.compile("^(\\d+)\\.").matcher(hibernateVersion);
        int major = m.find() ? Integer.parseInt(m.group(1)) : -1;

        List<Author> page = new ArrayList<>();
        List<String> fetchJoinSql = capture(() -> {
            List<Author> r = em.createQuery("select distinct a from Author a left join fetch a.books", Author.class)
                    .setMaxResults(PAGE_SIZE)
                    .getResultList();
            page.addAll(r);
            // コレクションが切られていないか — トランザクション内でサイズを読む(fetch 済みなので追加 SQL なし)
            r.forEach(a -> a.getBooks().size());
        });
        List<Integer> booksPerAuthor = page.stream().map(a -> a.getBooks().size()).toList();
        boolean collectionsComplete = booksPerAuthor.stream().allMatch(n -> n == SeedService.BOOKS_PER_AUTHOR);

        List<String> noDistinctSql = capture(() ->
                em.createQuery("select a from Author a left join fetch a.books", Author.class)
                        .setMaxResults(PAGE_SIZE)
                        .getResultList()
                        .size());

        List<String> plainSql = capture(() ->
                em.createQuery("select a from Author a", Author.class)
                        .setMaxResults(PAGE_SIZE)
                        .getResultList()
                        .size());

        boolean fetchJoinHasLimit = containsLimit(fetchJoinSql);
        boolean limitInSubquery = limitInsideSubquery(fetchJoinSql);
        boolean plainHasLimit = containsLimit(plainSql);

        evidence.fact("Hibernate バージョン", hibernateVersion);
        evidence.fact("ページサイズ", PAGE_SIZE);
        evidence.fact("全著者数 / 著者あたりの書籍数", SeedService.AUTHORS + " / " + SeedService.BOOKS_PER_AUTHOR);
        evidence.fact("fetch join(distinct) + setMaxResults SQL", first(fetchJoinSql));
        evidence.fact("fetch join SQL に limit 句があるか", fetchJoinHasLimit);
        evidence.fact("limit がルートのサブクエリ内にあるか", limitInSubquery);
        evidence.fact("返ってきた著者数", page.size());
        evidence.fact("著者ごとの書籍数", booksPerAuthor);
        evidence.fact("fetch join(distinct なし) + setMaxResults SQL", first(noDistinctSql));
        evidence.fact("distinct なしでも limit があるか", containsLimit(noDistinctSql));
        evidence.fact("通常の検索 + setMaxResults SQL", first(plainSql));

        evidence.expect("通常の検索は DB 側で limit により切り出す", plainHasLimit);
        if (major < 0) {
            // バージョンが分からなければどの期待値を使うか決められない — クラッシュ(ERROR)ではなく判定不能として残す
            evidence.expectFlaky("Hibernate のメジャーバージョンを判別できる (" + hibernateVersion + ")", false);
        } else if (major <= 6) {
            evidence.expect("[Hibernate ≤6] コレクション fetch join は SQL に limit が付かない(メモリページング)", !fetchJoinHasLimit);
            evidence.note("Hibernate 6 はこの状況で HHH90003004 警告を出し、全件をメモリに載せる。警告を無視すると本番で OOM になる。");
        } else {
            evidence.expect("[Hibernate ≥7] limit がルートエンティティのサブクエリ内に付く(DB ページング)", limitInSubquery);
            evidence.expectEquals("[Hibernate ≥7] ページサイズ分の著者を返す", PAGE_SIZE, page.size());
            evidence.expect("[Hibernate ≥7] 各著者のコレクションは切られない", collectionsComplete);
            evidence.note("Hibernate 7 はルートだけをサブクエリで切り出すので、メモリページング・OOM の危険はなくなった。"
                    + "ただしバージョンを下げたり 6 系のプロジェクトでは依然としてメモリページングなので、答えは「バージョンによって異なる」が正しい。");
        }
        evidence.note("1:1・N:1 の単純な関連には fetch join が安全で、バージョンに関係なく 1:N コレクション + ページングには @BatchSize(JPA-05)が移植性のある答えだ。");
    }

    private List<String> capture(Runnable work) {
        CapturingStatementInspector.start();
        try {
            tx.executeWithoutResult(status -> work.run());
        } catch (RuntimeException e) {
            CapturingStatementInspector.stop();
            throw e;
        }
        return CapturingStatementInspector.stop();
    }

    private boolean containsLimit(List<String> statements) {
        return statements.stream()
                .map(s -> s.toLowerCase(Locale.ROOT))
                .anyMatch(s -> s.contains("limit") || s.contains("fetch first") || s.contains("fetch next"));
    }

    /** "from (select ... fetch first|limit ...) alias" の形 — ルートだけをサブクエリで切り出す。 */
    private boolean limitInsideSubquery(List<String> statements) {
        return statements.stream()
                .map(s -> s.toLowerCase(Locale.ROOT))
                .anyMatch(s -> s.matches("(?s).*from\\s*\\(\\s*select.*(limit|fetch first|fetch next)[^)]*\\).*join.*"));
    }

    private String first(List<String> statements) {
        return statements.isEmpty() ? "(収集された SQL なし)" : statements.get(0);
    }
}
