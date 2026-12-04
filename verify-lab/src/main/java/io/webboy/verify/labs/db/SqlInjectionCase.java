package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.Set;

/** Q104 — プリペアドステートメントが「構造上」安全な理由。 */
@Component
public class SqlInjectionCase extends VerificationCase {

    private static final String PAYLOAD = "' OR '1'='1";
    private static final Set<String> SORTABLE_COLUMNS = Set.of("id", "username");

    private final JdbcTemplate jdbc;

    public SqlInjectionCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-04";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "プリペアドステートメントはなぜ安全なのですか?エスケープ処理と何が違いますか?";
    }

    @Override
    public String claim() {
        return "構文木が先に確定するので、バインドされた値は SQL 構文の一部になれない。ただしカラム名・テーブル名はバインド対象ではないので、別途ホワイトリストが必要だ";
    }

    @Override
    protected void verify(Evidence evidence) {
        jdbc.execute("DROP TABLE IF EXISTS injection_demo");
        jdbc.execute("CREATE TABLE injection_demo (id INT PRIMARY KEY, username VARCHAR(50), secret VARCHAR(50))");
        jdbc.update("INSERT INTO injection_demo VALUES (1, 'alice', 's1'), (2, 'bob', 's2'), (3, 'carol', 's3')");

        String concatenated = "SELECT count(*) FROM injection_demo WHERE username = '" + PAYLOAD + "'";
        Long concatCount = jdbc.queryForObject(concatenated, Long.class);

        Long boundCount = jdbc.queryForObject(
                "SELECT count(*) FROM injection_demo WHERE username = ?", Long.class, PAYLOAD);

        Long normalCount = jdbc.queryForObject(
                "SELECT count(*) FROM injection_demo WHERE username = ?", Long.class, "alice");

        boolean allowedColumn = SORTABLE_COLUMNS.contains("username");
        boolean rejectedColumn = !SORTABLE_COLUMNS.contains("username; DROP TABLE injection_demo");

        evidence.fact("攻撃ペイロード", PAYLOAD);
        evidence.fact("全行数", 3);
        evidence.fact("文字列連結クエリが返した行数", concatCount);
        evidence.fact("バインドクエリが返した行数", boundCount);
        evidence.fact("正常値をバインドしたときの行数", normalCount);
        evidence.fact("ORDER BY ホワイトリスト通過 (username)", allowedColumn);
        evidence.fact("ORDER BY ホワイトリスト遮断 (インジェクション試行)", rejectedColumn);

        evidence.expectEquals("文字列連結では条件が無力化され、全件が露出する", 3L, concatCount);
        evidence.expectEquals("バインドすればペイロードは「文字列値」にすぎず 0 件である", 0L, boundCount);
        evidence.expectEquals("正常値のバインドは正常に動作する", 1L, normalCount);
        evidence.expect("カラム名はホワイトリストでのみ通す", allowedColumn && rejectedColumn);

        jdbc.execute("DROP TABLE IF EXISTS injection_demo");

        evidence.note("エスケープは「危険な文字を無害に変える」事後的な対症療法なので、DB の種類・文字エンコーディングによって漏れが生じる。");
        evidence.note("動的な ORDER BY / テーブル名はプレースホルダでバインドできないので、この保証の外側にある — 別途防御が必要だ。");
    }
}
