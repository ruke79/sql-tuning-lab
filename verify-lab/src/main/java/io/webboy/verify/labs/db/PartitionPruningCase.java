package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.List;
import java.util.Locale;

/**
 * Q47 — パーティショニング戦略。PostgreSQL 16 がラボに入ったことで、ようやく実行検証が可能になった質問だ。
 *
 * <p>確認するのは 2 つだ。
 * <ul>
 *   <li>パーティションキーが条件にあれば、オプティマイザは残りのパーティションをそもそも読まない(pruning)</li>
 *   <li>古いデータの削除は DELETE ではなく DROP PARTITION であるべきだ — コストが違う</li>
 * </ul>
 */
@Component
public class PartitionPruningCase extends VerificationCase {

    private static final int ROWS = 60_000;

    private final JdbcTemplate jdbc;

    public PartitionPruningCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-08";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "大容量テーブルにパーティショニングをどう適用しますか? 効果はどこから生まれますか?";
    }

    @Override
    public String claim() {
        return "パーティションキーが条件にあれば、オプティマイザは該当パーティションだけを読む(プルーニング)。キーが抜けると全パーティションを走査するので利得が消え、古いデータの削除は DELETE ではなく DROP PARTITION が正解だ";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // 実行計画の選択と所要時間は統計・マシンに左右される
    }

    @Override
    protected void verify(Evidence evidence) {
        create();

        String pruned = explain("SELECT count(*) FROM part_demo WHERE created >= DATE '2025-01-01'");
        String allPartitions = explain("SELECT count(*) FROM part_demo WHERE payload = 'x'");

        int prunedPartitions = countPartitionsInPlan(pruned);
        int scannedPartitions = countPartitionsInPlan(allPartitions);

        long rowsIn2024 = jdbc.queryForObject("SELECT count(*) FROM part_2024", Long.class);

        // 古いデータの削除 — 同じ量を消す 2 つの方法のコスト差
        long dropMillis = timed(() -> jdbc.execute("DROP TABLE part_2024"));
        long deleteMillis = timed(() -> jdbc.update("DELETE FROM part_flat WHERE created < DATE '2025-01-01'"));

        // 統計はバックグラウンドで反映されるので、強制的に書き出してから読む (PostgreSQL 15+)
        jdbc.queryForList("SELECT pg_stat_force_next_flush()::text", String.class);
        long deadTuples = jdbc.queryForObject(
                "SELECT coalesce(n_dead_tup, 0) FROM pg_stat_user_tables WHERE relname = 'part_flat'", Long.class);

        evidence.fact("全行数 / パーティション数", ROWS + " / 2");
        evidence.fact("パーティションキー条件がある取得の計画", pruned);
        evidence.fact("パーティションキー条件がない取得の計画", allPartitions);
        evidence.fact("キーがあるときに読んだパーティション数", prunedPartitions);
        evidence.fact("キーがないときに読んだパーティション数", scannedPartitions);
        evidence.fact("削除対象の行数(2024年)", rowsIn2024);
        evidence.fact("DROP PARTITION の所要時間(ms)", dropMillis);
        evidence.fact("同じ量を DELETE したときの所要時間(ms)", deleteMillis);
        evidence.fact("DELETE 後に残った dead tuple 数", deadTuples);

        evidence.expectEquals("パーティションキーが条件にあれば 1 パーティションだけを読む", 1, prunedPartitions);
        evidence.expect("パーティションキーが抜けると全パーティションを読む", scannedPartitions >= 2);
        evidence.expectFlaky("DROP PARTITION は同じ量の DELETE より速い", dropMillis <= deleteMillis);
        // 統計の反映タイミングに左右されるので flaky。DROP PARTITION 側はテーブル自体が消えるので dead tuple という概念がない。
        evidence.expectFlaky("DELETE は dead tuple を残すが DROP PARTITION は残さない", deadTuples > 0);

        cleanup();

        evidence.note("プルーニングは「パーティションキーが WHERE にあるときだけ」働く。取得パターンがパーティションキーを使わなければ、パーティショニングは管理上の便宜だけが残り性能上の利得はない — だからキー選定がすべてだ。");
        evidence.note("パーティショニングの本当の価値は取得性能よりも「古いデータを秒単位で捨てられる」という運用性だ。DELETE は dead tuple と VACUUM の負担を残す。");
        evidence.note("パーティションごとにインデックスが別々にできるので、グローバルなユニーク制約を張るにはパーティションキーが制約に含まれていなければならない — 設計初期に引っかかる制約だ。");
    }

    private void create() {
        cleanup();
        jdbc.execute("CREATE TABLE part_demo (id int, created date, payload text) PARTITION BY RANGE (created)");
        jdbc.execute("CREATE TABLE part_2024 PARTITION OF part_demo FOR VALUES FROM ('2024-01-01') TO ('2025-01-01')");
        jdbc.execute("CREATE TABLE part_2025 PARTITION OF part_demo FOR VALUES FROM ('2025-01-01') TO ('2026-01-01')");
        jdbc.update("INSERT INTO part_demo SELECT g, DATE '2024-06-01' + (g % 500), 'x' FROM generate_series(1, " + ROWS + ") g");
        jdbc.execute("ANALYZE part_demo");

        // 比較群: 同じデータをパーティションなしで 1 テーブルに入れたもの
        jdbc.execute("CREATE TABLE part_flat (id int, created date, payload text)");
        jdbc.update("INSERT INTO part_flat SELECT g, DATE '2024-06-01' + (g % 500), 'x' FROM generate_series(1, " + ROWS + ") g");
        jdbc.execute("ANALYZE part_flat");
    }

    private void cleanup() {
        jdbc.execute("DROP TABLE IF EXISTS part_demo CASCADE");
        jdbc.execute("DROP TABLE IF EXISTS part_2024");
        jdbc.execute("DROP TABLE IF EXISTS part_2025");
        jdbc.execute("DROP TABLE IF EXISTS part_flat");
    }

    private String explain(String sql) {
        List<String> lines = jdbc.queryForList("EXPLAIN " + sql, String.class);
        return String.join(" / ", lines).replaceAll("\\s+", " ").trim();
    }

    /** 計画文字列に現れたパーティションテーブル(part_2024 / part_2025)の種類数。 */
    private int countPartitionsInPlan(String plan) {
        String lower = plan.toLowerCase(Locale.ROOT);
        int count = 0;
        if (lower.contains("part_2024")) {
            count++;
        }
        if (lower.contains("part_2025")) {
            count++;
        }
        return count;
    }

    private long timed(Runnable work) {
        long began = System.nanoTime();
        work.run();
        return (System.nanoTime() - began) / 1_000_000L;
    }
}
