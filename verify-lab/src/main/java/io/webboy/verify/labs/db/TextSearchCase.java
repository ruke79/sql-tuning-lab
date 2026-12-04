package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.List;
import java.util.Locale;

/**
 * Q158 — 「LIKE 検索はインデックスが効かないので Elasticsearch が必要だ」という話の正確な境界。
 *
 * <p>正確には<b>前方一致はインデックスを使い、中間一致は使えない。</b> 理由は B+Tree が値の
 * 先頭から順に並んでいるからで(DB-14 と同じ原理)、PostgreSQL はその限界を GIN インデックスで越える。
 * ES 導入の判断は「RDBMS の中で解けないか」を確認してから行うのが順序だ。
 */
@Component
public class TextSearchCase extends VerificationCase {

    private static final int ROWS = 100_000;

    private final JdbcTemplate jdbc;

    public TextSearchCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-15";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "RDBMS のテキスト検索はどこで限界が来ますか? Elasticsearch はいつ入れますか?";
    }

    @Override
    public String claim() {
        return "B+Tree インデックスは値の先頭から順に並んでいるので、LIKE 'キーワード%'(前方一致)は使えるが LIKE '%キーワード%'(中間一致)は使えず全件スキャンになる。ただし PostgreSQL は全文検索(GIN)インデックスでその限界を越えられるので、Elasticsearch の導入はそれでも駄目なときに判断すべきことだ";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) {
        jdbc.execute("DROP TABLE IF EXISTS text_demo");
        jdbc.execute("CREATE TABLE text_demo (id serial PRIMARY KEY, title text)");
        // 検索語が希少でないと、オプティマイザがインデックスを選ぶ理由が生まれない。
        // 全件が同じ単語を持っていればインデックスを使っても使わなくても同じなので、100 件中 1 件だけ 'ergonomic' を持たせる。
        jdbc.update("INSERT INTO text_demo (title) SELECT 'product ' || g || ' premium '"
                + " || CASE WHEN g % 100 = 0 THEN 'ergonomic' ELSE 'standard' END || ' keyboard' "
                + "FROM generate_series(1, " + ROWS + ") g");
        jdbc.execute("CREATE INDEX idx_text_title ON text_demo (title text_pattern_ops)");
        jdbc.execute("ANALYZE text_demo");

        String prefixPlan = explain("SELECT count(*) FROM text_demo WHERE title LIKE 'product 42%'");
        long prefixMicros = timed("SELECT count(*) FROM text_demo WHERE title LIKE 'product 42%'");

        String infixPlan = explain("SELECT count(*) FROM text_demo WHERE title LIKE '%ergonomic key%'");
        long infixMicros = timed("SELECT count(*) FROM text_demo WHERE title LIKE '%ergonomic key%'");

        // PostgreSQL の全文検索インデックス — 形態素解析ではないが、語彙単位の検索はインデックスで処理される
        jdbc.execute("CREATE INDEX idx_text_fts ON text_demo USING GIN (to_tsvector('simple', title))");
        jdbc.execute("ANALYZE text_demo");
        String ftsPlan = explain("SELECT count(*) FROM text_demo "
                + "WHERE to_tsvector('simple', title) @@ to_tsquery('simple', 'ergonomic')");
        long ftsMicros = timed("SELECT count(*) FROM text_demo "
                + "WHERE to_tsvector('simple', title) @@ to_tsquery('simple', 'ergonomic')");

        boolean prefixUsesIndex = prefixPlan.toLowerCase(Locale.ROOT).contains("idx_text_title");
        boolean infixIsSeqScan = infixPlan.toLowerCase(Locale.ROOT).contains("seq scan");
        boolean ftsUsesIndex = ftsPlan.toLowerCase(Locale.ROOT).contains("idx_text_fts");

        evidence.fact("行数", ROWS);
        evidence.fact("前方一致 LIKE 'product 42%' の計画", prefixPlan);
        evidence.fact("前方一致の所要時間(us)", prefixMicros);
        evidence.fact("中間一致 LIKE '%ergonomic key%' の計画", infixPlan);
        evidence.fact("中間一致の所要時間(us)", infixMicros);
        evidence.fact("GIN 全文検索の計画", ftsPlan);
        evidence.fact("GIN 全文検索の所要時間(us)", ftsMicros);

        evidence.expect("前方一致は B+Tree インデックスを使う", prefixUsesIndex);
        evidence.expect("中間一致はインデックスを使えず全件スキャンになる", infixIsSeqScan);
        evidence.expect("PostgreSQL の GIN 全文検索インデックスは語彙検索をインデックスで処理する", ftsUsesIndex);
        evidence.fact("中間一致 / 前方一致の倍率",
                prefixMicros == 0 ? "測定不可" : String.format("%.1f倍", (double) infixMicros / prefixMicros));
        // `>=` にすると両方 0 でも通ってしまう。マイクロ秒で測り、余裕を要求する(実測で約 10 倍)。
        evidence.expectFlaky("全件スキャンはインデックス検索より 3 倍以上遅い", infixMicros > prefixMicros * 3);

        jdbc.execute("DROP TABLE IF EXISTS text_demo");

        evidence.note("前方一致でインデックスを使うには、ロケールによって text_pattern_ops 演算子クラスが必要だ — デフォルトのインデックスでは LIKE が効かない場合があり、「インデックスを作ったのになぜ使われない」のよくある原因だ。");
        evidence.note("中間一致までインデックスで処理するには pg_trgm 拡張の GIN/GiST インデックスを使う。つまり「中間一致は必ずフルスキャン」ではなく「デフォルトの B+Tree では不可能」が正確な表現だ。");
        evidence.note("GIN 全文検索は語彙単位のマッチングなので、形態素解析・同義語・タイポ補正・ランキングは別問題だ。日本語・韓国語の形態素解析が必要なら辞書が要り、そこが Elasticsearch 導入を真剣に検討するラインだ。");
        evidence.note("ES を入れた瞬間に「検索専用システムの運用」と「DB→ES 同期パイプライン(DB-10 の CDC)」が新たに生まれる。検索がプロダクトの中核価値でないなら、そのコストが利得を上回る。");
    }

    private String explain(String sql) {
        List<String> lines = jdbc.queryForList("EXPLAIN " + sql, String.class);
        return String.join(" / ", lines).replaceAll("\\s+", " ").trim();
    }

    private long timed(String sql) {
        long began = System.nanoTime();
        jdbc.queryForObject(sql, Long.class);
        return (System.nanoTime() - began) / 1_000L;
    }
}
