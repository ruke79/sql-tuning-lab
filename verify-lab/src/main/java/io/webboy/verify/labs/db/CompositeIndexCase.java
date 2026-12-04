package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Q5 · Q189 — 複合インデックス {@code (A, B)} は先頭カラム A が条件にあるときに使われる。
 *
 * <p>原稿はこの命題を2回(Q5 インデックスの原理、Q189 短答)述べ、互いを参照している。
 * 理由は B+Tree が <b>A で先にソート</b>されているため、A が不確定だとツリーを降りる出発点がないからだ。
 * ここではカバリングインデックス(Index Only Scan)までまとめて観測する。
 */
@Component
public class CompositeIndexCase extends VerificationCase {

    private static final int ROWS = 200_000;

    /** {@code cost=開始..総} から総コストを取り出す。 */
    private static final Pattern TOTAL_COST = Pattern.compile("cost=[0-9.]+\\.\\.([0-9.]+)");

    private final JdbcTemplate jdbc;

    public CompositeIndexCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-14";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "複合インデックス (A, B) を作ったのに B だけを条件に入れるとどうなりますか？";
    }

    @Override
    public String claim() {
        return "複合インデックスは先頭カラムが条件にあって初めてまともに使われる。A で検索するとインデックスを使うが、B だけで検索するとインデックススキャンにならないか非効率な経路になり、検索カラムがすべてインデックスに含まれていればテーブルを読まない Index Only Scan になる";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // 実行計画の選択は統計とコストモデルに左右される
    }

    @Override
    protected void verify(Evidence evidence) {
        jdbc.execute("DROP TABLE IF EXISTS composite_demo");
        jdbc.execute("CREATE TABLE composite_demo (a int, b int, payload text)");
        jdbc.update("INSERT INTO composite_demo SELECT g % 1000, g % 997, 'payload-' || g "
                + "FROM generate_series(1, " + ROWS + ") g");
        jdbc.execute("CREATE INDEX idx_composite_ab ON composite_demo (a, b)");
        // ANALYZE だけでは Index Only Scan は出ない。PostgreSQL はインデックスエントリだけで
        // 答えられても「その行がこのトランザクションから見えるか」を知る必要があり、その情報はヒープにある。
        // VACUUM が visibility map に「このページの行はすべて可視」と記録して初めて
        // ヒープアクセスを省略できる — INSERT しただけのテーブルで Index Only Scan が
        // 出ない理由はまさにこれだ。
        jdbc.execute("VACUUM (ANALYZE) composite_demo");

        String leading = explain("SELECT count(*) FROM composite_demo WHERE a = 42");
        String both = explain("SELECT count(*) FROM composite_demo WHERE a = 42 AND b = 42");
        String trailingOnly = explain("SELECT count(*) FROM composite_demo WHERE b = 42");
        String covering = explain("SELECT b FROM composite_demo WHERE a = 42");
        String needsHeap = explain("SELECT payload FROM composite_demo WHERE a = 42");

        boolean leadingUsesIndex = usesIndex(leading);
        boolean bothUsesIndex = usesIndex(both);
        double leadingCost = totalCost(leading);
        double trailingCost = totalCost(trailingOnly);
        boolean coveringIsIndexOnly = covering.toLowerCase(Locale.ROOT).contains("index only scan");
        boolean heapIsNotIndexOnly = !needsHeap.toLowerCase(Locale.ROOT).contains("index only scan");

        evidence.fact("行数 / インデックス", ROWS + " / (a, b)");
        evidence.fact("先頭カラムのみ (a=42)", leading);
        evidence.fact("両カラムとも (a=42 AND b=42)", both);
        evidence.fact("後続カラムのみ (b=42)", trailingOnly);
        evidence.fact("検索カラムがすべてインデックスにある (SELECT b WHERE a=42)", covering);
        evidence.fact("インデックスにないカラムを検索 (SELECT payload WHERE a=42)", needsHeap);

        evidence.fact("先頭カラム検索の計画コスト", String.format("%.2f", leadingCost));
        evidence.fact("後続カラムのみ検索の計画コスト", String.format("%.2f", trailingCost));
        evidence.fact("コスト倍率(後続 ÷ 先頭)", String.format("%.0f倍", trailingCost / leadingCost));

        evidence.expect("先頭カラムの条件はインデックスを使う", leadingUsesIndex);
        evidence.expect("両カラムとも指定すれば当然インデックスを使う", bothUsesIndex);
        evidence.expect("後続カラムだけでは探索範囲を絞れず、コストが10倍以上に跳ね上がる",
                trailingCost > leadingCost * 10);
        evidence.expect("検索カラムがすべてインデックスにあり VACUUM 済みなら Index Only Scan になる", coveringIsIndexOnly);
        evidence.expect("インデックスにないカラムを検索するとテーブル(ヒープ)を読む必要がある", heapIsNotIndexOnly);

        jdbc.execute("DROP TABLE IF EXISTS composite_demo");

        evidence.note("理由は B+Tree のソート順だ。(a, b) インデックスはまず a でソートされ、同じ a の中で b でソートされる — a が不確定だとツリーを降りる出発点がない。電話帳を「名」で引けないのと同じだ。");
        evidence.note("注意 — 後続カラムだけを指定しても PostgreSQL 16 の EXPLAIN は 'Index Only Scan ... Index Cond: (b = 42)' と出力する。このラボも最初は「Index Cond があればまともに使えている」と判別して間違えた。Index Cond と表示されてもツリーを絞り込んで降りたわけではなく、インデックス全体を舐めながら条件をインデックス内で確認しただけだ。");
        evidence.note("だから「インデックスを使ったか」はスキャンノード名や Index Cond の有無ではなく、コスト・推定行数・(EXPLAIN ANALYZE なら)実際に読んだブロック数で判断すべきだ。上の観測値では先頭カラムはコスト 8 台、後続カラムのみは 3700 台で数百倍の差がある — 同じ 'Index Cond' なのにだ。");
        evidence.note("そのため複合インデックスのカラム順は「選択度」ではなく「実際のクエリで常に条件に入るカラムは何か」で決める。マルチテナントなら tenant_id が事実上常に先頭だ(DB-13)。");
        evidence.note("面接ではあまり出ない実務の落とし穴: Index Only Scan は「インデックスだけで答えられる」だけでは足りず、visibility map がセットされている必要がある。だから大量ロードした直後のテーブルは VACUUM するまで Index Only Scan にならない。EXPLAIN で Heap Fetches が大きく出ているなら同じ理由だ。");
        evidence.note("カバリングインデックスはヒープアクセスをなくして速いが、インデックスが太くなり書き込みコストとキャッシュ占有が増える。PostgreSQL は INCLUDE 句でキーでないカラムだけを載せることもできる。");
    }

    private String explain(String sql) {
        List<String> lines = jdbc.queryForList("EXPLAIN " + sql, String.class);
        return String.join(" / ", lines).replaceAll("\\s+", " ").trim();
    }

    /** 計画に自前のインデックス名が出てくるか。 */
    private boolean usesIndex(String plan) {
        return plan.toLowerCase(Locale.ROOT).contains("idx_composite_ab");
    }

    /**
     * 計画の最上位ノードの総コスト({@code cost=開始..総} の後ろの値)を取り出す。
     *
     * <p>「インデックスをまともに使ったか」をノード名や Index Cond の有無で判別できないので(上のメモ)、
     * オプティマイザが付けたコストを直接比較する。
     */
    private double totalCost(String plan) {
        Matcher matcher = TOTAL_COST.matcher(plan);
        if (!matcher.find()) {
            throw new IllegalStateException("計画からコストを読み取れなかった: " + plan);
        }
        return Double.parseDouble(matcher.group(1));
    }
}
