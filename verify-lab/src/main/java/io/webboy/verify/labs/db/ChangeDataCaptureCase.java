package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.List;

/**
 * Q51 — CDC。Debezium・Kafka なしで、PostgreSQL の論理レプリケーションスロットだけで2点を確認する。
 *
 * <ul>
 *   <li>DELETE は捕捉されるが、<b>デフォルト設定では PK だけ</b>が残る — 削除された行の内容を使うには
 *       {@code REPLICA IDENTITY FULL} が必要だ</li>
 *   <li>消費されないスロットは<b>WAL を保持し続ける</b> — コンシューマが落ちるとディスクが埋まる</li>
 * </ul>
 *
 * <p>サーバーが {@code wal_level=logical} である必要がある。<b>このリポジトリのデフォルト設定ではない</b> —
 * {@code docker/postgres/postgresql.conf} は {@code wal_level = replica} であり、それがこのラボの
 * 測定基準だ(logical に変えると UPDATE あたりの WAL が約80バイト増え、§T-8 の数値が変わる)。
 * このケースを回すときだけ一時的に上げる:
 * {@code ALTER SYSTEM SET wal_level='logical';} の後に再起動し、終わったら {@code 'replica'} に戻す。
 * そうでないサーバーでは判定を下さず INCONCLUSIVE として残す。
 */
@Component
public class ChangeDataCaptureCase extends VerificationCase {

    private static final String SLOT = "verify_cdc_slot";

    private final JdbcTemplate jdbc;

    public ChangeDataCaptureCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-10";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "CDC で DB の変更を流すときの注意点は何ですか？";
    }

    @Override
    public String claim() {
        return "CDC は DELETE も捕捉するが、デフォルト設定では PK しか残らず「何が削除されたか」が分からない(REPLICA IDENTITY FULL が必要)。そして消費されないレプリケーションスロットは WAL を保持し続けてディスクを埋める";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // wal_level の設定と WAL の保持量はサーバー環境に左右される
    }

    @Override
    protected void verify(Evidence evidence) {
        String walLevel = jdbc.queryForObject("SHOW wal_level", String.class);
        evidence.fact("サーバーの wal_level", walLevel);

        if (!"logical".equals(walLevel)) {
            evidence.expectFlaky("論理デコーディングには wal_level=logical が必要 — このサーバーは " + walLevel, false);
            evidence.note("このリポジトリのデフォルトは wal_level=replica だ(docker/postgres/postgresql.conf)。このケースだけ ALTER SYSTEM SET wal_level='logical' の後に再起動して回し、終わったら replica に戻す — logical は UPDATE あたりの WAL を約80バイト増やし、§T-8 の測定基準を変えてしまう。");
            return;
        }

        dropSlotIfExists();
        jdbc.execute("DROP TABLE IF EXISTS cdc_demo");
        jdbc.execute("CREATE TABLE cdc_demo (id int PRIMARY KEY, name text, amount int)");
        jdbc.queryForObject("SELECT slot_name FROM pg_create_logical_replication_slot(?, 'test_decoding')",
                String.class, SLOT);

        try {
            // 1) デフォルトの REPLICA IDENTITY(= PK) 状態での変更
            jdbc.update("INSERT INTO cdc_demo VALUES (1, 'alice', 100)");
            jdbc.update("UPDATE cdc_demo SET amount = 150 WHERE id = 1");
            jdbc.update("DELETE FROM cdc_demo WHERE id = 1");
            List<String> defaultIdentity = changes();

            // 2) REPLICA IDENTITY FULL に変えた後の変更
            jdbc.execute("ALTER TABLE cdc_demo REPLICA IDENTITY FULL");
            jdbc.update("INSERT INTO cdc_demo VALUES (2, 'bob', 200)");
            jdbc.update("DELETE FROM cdc_demo WHERE id = 2");
            List<String> fullIdentity = changes();

            String defaultDelete = firstMatching(defaultIdentity, "DELETE");
            String fullDelete = firstMatching(fullIdentity, "DELETE");

            // 3) 消費せずに書き込むだけだと、スロットが WAL を保持する
            jdbc.update("INSERT INTO cdc_demo SELECT g, 'padding', g FROM generate_series(100, 3000) g");
            long retainedBytes = jdbc.queryForObject(
                    "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::bigint "
                            + "FROM pg_replication_slots WHERE slot_name = ?", Long.class, SLOT);
            boolean active = jdbc.queryForObject(
                    "SELECT active FROM pg_replication_slots WHERE slot_name = ?", Boolean.class, SLOT);

            evidence.fact("デフォルト identity の変更ストリーム", String.join(" | ", defaultIdentity));
            evidence.fact("デフォルト identity の DELETE 項目", defaultDelete);
            evidence.fact("REPLICA IDENTITY FULL の DELETE 項目", fullDelete);
            evidence.fact("消費されていないスロットが保持した WAL(bytes)", retainedBytes);
            evidence.fact("スロットがアクティブか(コンシューマ接続中か)", active);

            evidence.expect("INSERT/UPDATE/DELETE がすべてストリームに現れる",
                    containsAll(defaultIdentity, "INSERT", "UPDATE", "DELETE"));
            evidence.expect("デフォルト identity の DELETE には PK だけが残り、他のカラムはない",
                    defaultDelete.contains("id[integer]:1") && !defaultDelete.contains("alice"));
            evidence.expect("REPLICA IDENTITY FULL なら削除された行の全カラムの値が残る",
                    fullDelete.contains("bob") && fullDelete.contains("200"));
            evidence.expectFlaky("消費されないスロットは WAL を保持する", retainedBytes > 0);
        } finally {
            dropSlotIfExists();
            jdbc.execute("DROP TABLE IF EXISTS cdc_demo");
        }

        evidence.note("Debezium がやっていることの核心がこのスロットだ。コネクタが止まったまま放置されるとスロットが WAL を保持し続け、「アプリケーションは無事なのに DB のディスクが埋まる」という障害が起きる — pg_replication_slots は必ず監視する。");
        evidence.note("REPLICA IDENTITY FULL は UPDATE/DELETE のたびに変更前の行全体を WAL に記録するので、WAL 量と負荷が増える。「削除された値が必要なテーブルだけ」で有効にする判断が必要だ。");
        evidence.note("アプリケーションがイベントを直接発行する Outbox(MSA-01)との違い: CDC はコードに手を入れない代わりにスキーマ変更に弱く、Outbox はコードがイベントに責任を持つ代わりにテーブルを1つ余分に管理する。");
        evidence.note("truncate は別のイベントとして捕捉され、DDL は論理デコーディングではまったく捕捉されない — スキーマ変更は CDC パイプラインの外で別途調整する必要がある。");
    }

    private List<String> changes() {
        return jdbc.queryForList(
                "SELECT data FROM pg_logical_slot_get_changes(?, NULL, NULL)", String.class, SLOT);
    }

    private String firstMatching(List<String> changes, String keyword) {
        return changes.stream().filter(c -> c.contains(keyword)).findFirst().orElse("(なし)");
    }

    private boolean containsAll(List<String> changes, String... keywords) {
        for (String keyword : keywords) {
            if (changes.stream().noneMatch(c -> c.contains(keyword))) {
                return false;
            }
        }
        return true;
    }

    private void dropSlotIfExists() {
        // SELECT なので update() ではなく照会として呼ぶ必要がある (結果行が返ってくる)
        jdbc.queryForList("SELECT pg_drop_replication_slot(slot_name)::text FROM pg_replication_slots WHERE slot_name = ?",
                String.class, SLOT);
    }
}
