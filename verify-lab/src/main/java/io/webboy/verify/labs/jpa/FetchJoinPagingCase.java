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
 * Q99 — 1:N 컬렉션에 fetch join 을 걸고 페이징하면 어떻게 자르는가. <b>답이 Hibernate 버전에 따라 다르다.</b>
 *
 * <ul>
 *   <li>Hibernate 6 (Spring Boot 3.3 · 6.5.x 에서 실측): SQL 에 limit 이 없다. 전건을 읽고 메모리에서
 *       자른다(HHH90003004 경고). 대량 데이터면 OOM.</li>
 *   <li>Hibernate 7 (Spring Boot 4.2 · 7.4.x 에서 실측): 루트 엔티티만 서브쿼리에서
 *       {@code offset/fetch first} 로 자르고, 바깥에서 컬렉션을 조인한다. 컬렉션은 잘리지 않는다.</li>
 * </ul>
 *
 * 원래 명제는 6 기준으로만 적혀 있어서, Boot 4.2 로 올린 뒤 REFUTED 가 됐다
 * (docs/experiments.md X-4). 그래서 기대값을 실행 중인 Hibernate 메이저 버전에 따라 고른다.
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
        return "1대다 컬렉션에 fetch join 을 쓰면서 페이징하면 어떤 일이 일어납니까?";
    }

    @Override
    public String claim() {
        return "Hibernate 6 까지는 컬렉션 fetch join + 페이징에 SQL limit 이 없어 전건을 메모리에서 자른다(OOM 위험). "
                + "Hibernate 7 부터는 루트 엔티티를 서브쿼리에서 잘라 DB 가 페이징하고, 컬렉션은 온전히 채운다";
    }

    @Override
    protected void verify(Evidence evidence) {
        seed.ensureSeeded();

        String hibernateVersion = Version.getVersionString();
        // 매니페스트가 없는 클래스패스(셰이딩/IDE)에서는 "[WORKING]" 같은 자리표시자가 온다 → -1
        Matcher m = Pattern.compile("^(\\d+)\\.").matcher(hibernateVersion);
        int major = m.find() ? Integer.parseInt(m.group(1)) : -1;

        List<Author> page = new ArrayList<>();
        List<String> fetchJoinSql = capture(() -> {
            List<Author> r = em.createQuery("select distinct a from Author a left join fetch a.books", Author.class)
                    .setMaxResults(PAGE_SIZE)
                    .getResultList();
            page.addAll(r);
            // 컬렉션이 잘리지 않았는가 — 트랜잭션 안에서 크기를 읽는다(이미 fetch 됐으므로 추가 SQL 없음)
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

        evidence.fact("Hibernate 버전", hibernateVersion);
        evidence.fact("페이지 크기", PAGE_SIZE);
        evidence.fact("전체 작가 수 / 작가당 책 수", SeedService.AUTHORS + " / " + SeedService.BOOKS_PER_AUTHOR);
        evidence.fact("fetch join(distinct) + setMaxResults SQL", first(fetchJoinSql));
        evidence.fact("fetch join SQL 에 limit 절이 있는가", fetchJoinHasLimit);
        evidence.fact("limit 이 루트 서브쿼리 안에 있는가", limitInSubquery);
        evidence.fact("돌려받은 작가 수", page.size());
        evidence.fact("작가별 책 수", booksPerAuthor);
        evidence.fact("fetch join(distinct 없음) + setMaxResults SQL", first(noDistinctSql));
        evidence.fact("distinct 없을 때도 limit 이 있는가", containsLimit(noDistinctSql));
        evidence.fact("일반 조회 + setMaxResults SQL", first(plainSql));

        evidence.expect("일반 조회는 DB 에서 limit 으로 자른다", plainHasLimit);
        if (major < 0) {
            // 버전을 모르면 어느 기대값을 쓸지 정할 수 없다 — 크래시(ERROR) 대신 판정 불가로 남긴다
            evidence.expectFlaky("Hibernate 메이저 버전을 판별할 수 있다 (" + hibernateVersion + ")", false);
        } else if (major <= 6) {
            evidence.expect("[Hibernate ≤6] 컬렉션 fetch join 은 SQL 에 limit 이 붙지 않는다(메모리 페이징)", !fetchJoinHasLimit);
            evidence.note("Hibernate 6 은 이 상황에서 HHH90003004 경고를 남기고 전건을 메모리로 올린다. 경고를 무시하면 운영에서 OOM 이 된다.");
        } else {
            evidence.expect("[Hibernate ≥7] limit 이 루트 엔티티 서브쿼리 안에 붙는다(DB 페이징)", limitInSubquery);
            evidence.expectEquals("[Hibernate ≥7] 페이지 크기만큼의 작가를 돌려준다", PAGE_SIZE, page.size());
            evidence.expect("[Hibernate ≥7] 각 작가의 컬렉션은 잘리지 않는다", collectionsComplete);
            evidence.note("Hibernate 7 은 루트만 서브쿼리에서 자르므로 메모리 페이징·OOM 위험이 사라졌다. "
                    + "다만 버전을 내리거나 6 계열 프로젝트에서는 여전히 메모리 페이징이므로, 답은 '버전에 따라 다르다'가 맞다.");
        }
        evidence.note("1:1·N:1 단순 연관에는 fetch join 이 안전하고, 버전과 무관하게 1:N 컬렉션 + 페이징에는 @BatchSize(JPA-05)가 이식성 있는 답이다.");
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

    /** "from (select ... fetch first|limit ...) alias" 모양 — 루트만 서브쿼리에서 자른다. */
    private boolean limitInsideSubquery(List<String> statements) {
        return statements.stream()
                .map(s -> s.toLowerCase(Locale.ROOT))
                .anyMatch(s -> s.matches("(?s).*from\\s*\\(\\s*select.*(limit|fetch first|fetch next)[^)]*\\).*join.*"));
    }

    private String first(List<String> statements) {
        return statements.isEmpty() ? "(수집된 SQL 없음)" : statements.get(0);
    }
}
