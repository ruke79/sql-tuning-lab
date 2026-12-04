package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.List;
import java.util.Set;

/**
 * Q14 発展 — プリペアドステートメントでも防げない箇所。
 *
 * <p>{@code DB-04} は値(value)をバインドすればインジェクションが防げることを示した。しかし <b>カラム名と
 * テーブル名はバインドの対象ではない。</b> 原稿が「実務ではこの動的ソート機能が最大の穴」と
 * 述べたその箇所を実際に破ってみて、ホワイトリストが唯一の防御であることを確認する。
 */
@Component
public class DynamicSortInjectionCase extends VerificationCase {

    private static final Set<String> ALLOWED_SORT_COLUMNS = Set.of("id", "username", "created_at");

    private final JdbcTemplate jdbc;

    public DynamicSortInjectionCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-19";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "プリペアドステートメントを使えば SQL インジェクション対策は終わりですか?";
    }

    @Override
    public String claim() {
        return "値はバインドされるが、ORDER BY のカラム名・テーブル名はバインドの対象ではない。ソートカラムをユーザー入力で文字列連結すると、プリペアドステートメントを使っていても破られ、この箇所の防御はホワイトリストしかない";
    }

    @Override
    protected void verify(Evidence evidence) {
        jdbc.execute("DROP TABLE IF EXISTS sort_demo");
        jdbc.execute("CREATE TABLE sort_demo (id int PRIMARY KEY, username text, secret text, created_at timestamptz DEFAULT now())");
        // ソートの効果を見分けるには、格納順がアルファベット順であってはならない
        jdbc.update("INSERT INTO sort_demo (id, username, secret) VALUES (1,'carol','C-SECRET'),(2,'alice','A-SECRET'),(3,'bob','B-SECRET')");

        // 攻撃者はソートパラメータに式を入れて「データをソート基準として」引き出す (ブラインド抽出)
        String attack = "CASE WHEN (SELECT secret FROM sort_demo WHERE id=1) LIKE 'A%' THEN username ELSE secret END";

        String boundResult = sortWithBoundColumn("username");
        List<String> injected = jdbc.queryForList(
                "SELECT username FROM sort_demo ORDER BY " + attack, String.class);
        boolean oracleLeaked = !injected.equals(List.of("carol", "alice", "bob"));   // 注入した式が実際にソートに関与した

        String rejected = safeSort(attack);
        List<String> safe = jdbc.queryForList(
                "SELECT username FROM sort_demo ORDER BY " + safeSort("username"), String.class);

        evidence.fact("ソートカラムを ? でバインドしたときの返却順", boundResult);
        evidence.fact("格納順", "[carol, alice, bob]");
        evidence.fact("注入したソート式", attack);
        evidence.fact("注入後の返却順", injected.toString());
        evidence.fact("注入で秘密値の先頭文字を割り出せるか", oracleLeaked);
        evidence.fact("ホワイトリストが注入文字列に下した判定", rejected);
        evidence.fact("ホワイトリスト通過時の正常なソート", safe.toString());

        evidence.expect("ソートカラムをバインドすると例外は出ないが「定数でソート」になり何の効果もない",
                boundResult.equals("[carol, alice, bob]"));   // 格納順のまま = ソートされていない
        evidence.expect("文字列連結したソート式はそのまま実行され、情報が漏れる", oracleLeaked);
        evidence.expectEquals("ホワイトリストは許可リストにない入力をデフォルト値に戻す", "id", rejected);
        evidence.expectEquals("許可されたカラムはそのまま使う", "username", safeSort("username"));
        evidence.expectEquals("ホワイトリストを通したソートは正常に動作する", List.of("alice","bob","carol"), safe);

        jdbc.execute("DROP TABLE IF EXISTS sort_demo");

        evidence.note("ソートカラムを ? で渡してもエラーにならない点が特に危険だ。PostgreSQL はその値を定数として扱いソートが黙って消えるので、「バインドしたから大丈夫」と流すと、機能は壊れたまま脆弱性はそのまま残る。");
        evidence.note("この攻撃はデータを画面に直接出さなくてもよい — ソートの「順序」を見るだけで条件の真偽が分かり、一文字ずつ秘密を復元できる(ブラインドインジェクション)。");
        evidence.note("防御は「エスケープ」ではなく「許可リスト」だ。ユーザー入力をカラム名として使わず、入力をあらかじめ決めたカラム集合にマッピングする。ソート方向(ASC/DESC)も同じ扱いが必要だ。");
        evidence.note("MyBatis の ${} は文字列置換なので、まさにこの問題を起こす。#{} はバインドなので安全だが、ソートカラムには #{} を使えないという点が落とし穴だ。");
        evidence.note("Spring Data の Pageable/Sort も結局カラム名を SQL に入れるので、外部から受け取ったソートフィールドはホワイトリスト検証を通す必要がある。");
    }

    /**
     * ソートカラムを ? で渡すと、PostgreSQL はそれを「カラム」ではなく「文字列定数」として受け取る。
     * 例外は出ないが、全行のソートキーが同じになりソートが事実上行われない —
     * 「バインドしたから安全だ」と勘違いするのにうってつけの挙動だ。
     */
    private String sortWithBoundColumn(String column) {
        return jdbc.queryForList("SELECT username FROM sort_demo ORDER BY ?", String.class, column).toString();
    }

    /** 許可リストになければデフォルトのカラムに戻す。 */
    private String safeSort(String requested) {
        return ALLOWED_SORT_COLUMNS.contains(requested) ? requested : "id";
    }
}
