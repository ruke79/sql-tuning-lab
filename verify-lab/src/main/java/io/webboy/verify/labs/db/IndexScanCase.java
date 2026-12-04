package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.List;

@Component
public class IndexScanCase extends VerificationCase {

    private static final int ROWS = 100_000;
    private static final String INDEX_NAME = "IDX_SCAN_DEMO_K";

    private final JdbcTemplate jdbc;

    public IndexScanCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-03";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "インデックスがあれば常に速くなりますか?実行計画でどう確認しますか?";
    }

    @Override
    public String claim() {
        return "選択度の高い条件ではインデックスがフルスキャンに勝つ。確認方法は EXPLAIN でアクセスパスを見ることだ";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) {
        jdbc.execute("DROP TABLE IF EXISTS scan_demo");
        jdbc.execute("CREATE TABLE scan_demo (id INT PRIMARY KEY, k INT, payload VARCHAR(60))");
        jdbc.update("INSERT INTO scan_demo SELECT g, g % " + ROWS + ", 'payload' FROM generate_series(1, " + ROWS + ") AS g");
        jdbc.execute("ANALYZE scan_demo");

        String selectiveQuery = "SELECT count(*) FROM scan_demo WHERE k = 42";

        String planBefore = explain(selectiveQuery);
        long microsBefore = timeOf(selectiveQuery);

        jdbc.execute("CREATE INDEX " + INDEX_NAME + " ON scan_demo (k)");
        jdbc.execute("ANALYZE scan_demo");

        String planAfter = explain(selectiveQuery);
        long microsAfter = timeOf(selectiveQuery);

        String planLowSelectivity = explain("SELECT count(*) FROM scan_demo WHERE k >= 0");

        evidence.fact("行数", ROWS);
        evidence.fact("インデックス作成前の実行計画", planBefore);
        evidence.fact("インデックス作成後の実行計画", planAfter);
        evidence.fact("低選択度(k >= 0)の実行計画", planLowSelectivity);
        evidence.fact("インデックス作成前の所要(us)", microsBefore);
        evidence.fact("インデックス作成後の所要(us)", microsAfter);

        evidence.expect("インデックス作成の前後で実行計画が変わる", !planBefore.equals(planAfter));
        evidence.expectFlaky("高選択度の条件ではインデックスが選ばれる",
                planAfter.toUpperCase().contains(INDEX_NAME));
        evidence.fact("インデックス適用前/後の倍率",
                microsAfter == 0 ? "測定不能" : String.format("%.1f倍", (double) microsBefore / microsAfter));
        // `after <= before` にすると両方 0 でも通ってしまう — 根拠なしに CONFIRMED が付く。
        // ミリ秒で切っていた頃は実際に 0 対 0 になりえた。マイクロ秒で測り、余裕を要求する。
        evidence.expectFlaky("インデックス適用後が 3 倍以上速い", microsAfter * 3 < microsBefore);
        evidence.expectFlaky("低選択度ではオプティマイザがインデックスを使わない",
                !planLowSelectivity.toUpperCase().contains(INDEX_NAME));

        jdbc.execute("DROP TABLE IF EXISTS scan_demo");

        evidence.note("切り替わり点(インデックス → フルスキャン)を決めるのは選択度ではなく「読む必要のあるページの割合」だ — クラスタリング(correlation)の関数である。");
        evidence.note("PostgreSQL 実機なので、EXPLAIN の文字列(Seq Scan / Index Scan / Index Only Scan)とコスト見積もりをそのまま読める。"
                + "ただし統計が最新である必要があるので、大量 INSERT の後には ANALYZE が先に必要だ — このケースも毎回 ANALYZE してから測定する。");
        evidence.note("count(*) はインデックスだけで答えが出るので Index Only Scan になるが、visibility map が更新される前ならヒープフェッチが混ざる。");
        evidence.note("インデックスはタダではない — DML のたびにインデックスも更新され、HOT update の最適化が崩れる。");
    }

    /** PostgreSQL の EXPLAIN は計画ツリーを複数行で返すので、1 行にまとめて見る。 */
    private String explain(String sql) {
        List<String> lines = jdbc.queryForList("EXPLAIN " + sql, String.class);
        return String.join(" / ", lines).replaceAll("\\s+", " ").trim();
    }

    private long timeOf(String sql) {
        long began = System.nanoTime();
        jdbc.queryForObject(sql, Long.class);
        return (System.nanoTime() - began) / 1_000L;
    }
}
