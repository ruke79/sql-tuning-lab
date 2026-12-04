package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.List;

/**
 * Q126 — マルチテナント SaaS のプールモデルで最も怖いのは、開発者が {@code WHERE tenant_id} を
 * 一度書き忘れることだ。そのミスを人の注意力ではなく <b>DB が防いでくれる</b>ことを確認する。
 *
 * <p>PostgreSQL の Row-Level Security はポリシーに合わない行をそもそも見せない。
 * 条件を書き忘れた全件取得(`SELECT * FROM ...`)をそのまま投げても、自テナントの行だけが返る。
 *
 * <p>注意: スーパーユーザーとテーブル所有者はデフォルトで RLS を迂回する。そのためこのケースは
 * 一般ロールを作って {@code SET ROLE} で切り替えてから観測する — アプリケーションが接続する方式と同じだ。
 */
@Component
public class RowLevelSecurityCase extends VerificationCase {

    private static final String APP_ROLE = "verify_tenant_app";

    private final DataSource dataSource;
    private final JdbcTemplate jdbc;

    public RowLevelSecurityCase(DataSource dataSource, JdbcTemplate jdbc) {
        this.dataSource = dataSource;
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-13";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "マルチテナント SaaS でテナント間のデータ漏洩をどう防ぎますか?";
    }

    @Override
    public String claim() {
        return "プールモデル(同一テーブル + tenant_id)の本当のリスクは WHERE 句の書き忘れだ。PostgreSQL の Row-Level Security を有効にすると、条件を書き忘れた取得でも自テナントの行だけが返り、他テナントの行は UPDATE・DELETE もできない — アプリケーションにバグがあっても DB が最後の防波堤になる";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        if (!prepare(evidence)) {
            return;
        }

        try (Connection connection = dataSource.getConnection()) {
            // RLS なし: 条件を書き忘れると全テナントが見える
            long withoutRls = countAll(connection, null);

            jdbc.execute("ALTER TABLE tenant_demo ENABLE ROW LEVEL SECURITY");
            jdbc.execute("ALTER TABLE tenant_demo FORCE ROW LEVEL SECURITY");
            jdbc.execute("DROP POLICY IF EXISTS tenant_isolation ON tenant_demo");
            jdbc.execute("CREATE POLICY tenant_isolation ON tenant_demo "
                    + "USING (tenant_id = current_setting('app.tenant_id', true))");
            jdbc.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON tenant_demo TO " + APP_ROLE);

            long tenantA = countAll(connection, "tenant-a");
            long tenantB = countAll(connection, "tenant-b");
            long crossUpdate = updateOtherTenant(connection, "tenant-a");
            String leakedNames = namesVisible(connection, "tenant-a");

            evidence.fact("全行数 (テナント 2 つ × 2 件)", withoutRls);
            evidence.fact("RLS なしで条件を書き忘れた取得結果の行数", withoutRls);
            evidence.fact("RLS 適用 + tenant-a セッションでの同じ取得結果の行数", tenantA);
            evidence.fact("RLS 適用 + tenant-b セッションでの同じ取得結果の行数", tenantB);
            evidence.fact("tenant-a セッションから見える値", leakedNames);
            evidence.fact("tenant-a セッションが tenant-b の行を UPDATE した件数", crossUpdate);

            evidence.expectEquals("RLS がなければ条件漏れ時に全テナントが露出する", 4L, withoutRls);
            evidence.expectEquals("RLS を有効にすると条件を書き忘れても自テナントの行だけが見える", 2L, tenantA);
            evidence.expectEquals("別テナントのセッションも自分の行だけを見る", 2L, tenantB);
            evidence.expect("他テナントの行は見えすらしないので UPDATE も 0 件だ", crossUpdate == 0);
            evidence.expect("取得結果に他テナントの値が混ざらない", !leakedNames.contains("b-"));
        } finally {
            cleanup();
        }

        evidence.note("RLS はアプリケーションコードを信頼しない多層防御だ。ORM が生成したクエリでも手書き SQL でも、さらには運用者が psql で接続しても(スーパーユーザーでなければ)同じポリシーが適用される。");
        evidence.note("セッション変数(current_setting('app.tenant_id'))はコネクションプールで再利用されるため、コネクションを借りるたびに SET し、返却前に RESET する規律が必要だ — さもないと前のリクエストのテナントが新しいリクエストに残る(CON-04 の ThreadLocal リークと同じ構造だ)。");
        evidence.note("スーパーユーザーと BYPASSRLS 権限を持つロールはポリシーを迂回する。アプリケーションのアカウントは必ず一般ロールでなければならず、所有者まで防ぐには FORCE ROW LEVEL SECURITY が必要だ。");
        evidence.note("性能はタダではない — ポリシー条件がすべてのクエリに AND で付くため、tenant_id を先頭にした複合インデックス(DB-14)が事実上必須だ。");
    }

    /** テスト用の一般ロールとデータを作る。権限がなければ判定せず INCONCLUSIVE として残す。 */
    private boolean prepare(Evidence evidence) {
        try {
            jdbc.execute("DROP TABLE IF EXISTS tenant_demo");
            jdbc.execute("CREATE TABLE tenant_demo (id serial PRIMARY KEY, tenant_id text NOT NULL, name text)");
            jdbc.update("INSERT INTO tenant_demo (tenant_id, name) VALUES "
                    + "('tenant-a','a-1'),('tenant-a','a-2'),('tenant-b','b-1'),('tenant-b','b-2')");
            jdbc.execute("DO $$ BEGIN "
                    + "IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '" + APP_ROLE + "') THEN "
                    + "CREATE ROLE " + APP_ROLE + " NOLOGIN; END IF; END $$");
            return true;
        } catch (Exception e) {
            evidence.fact("準備段階の失敗", e.getClass().getSimpleName() + ": " + e.getMessage());
            evidence.expectFlaky("RLS の検証にはロール作成権限が必要だ — このアカウントにはない", false);
            evidence.note("compose.yaml のアカウント(POSTGRES_USER)はスーパーユーザーなのでこのケースは動く。自前で立てた DB で一般アカウントを使うと判定せずに飛ばす。");
            return false;
        }
    }

    /** 条件をわざと書き忘れた取得。tenantId があれば RLS ポリシーが適用される一般ロールで実行する。 */
    private long countAll(Connection connection, String tenantId) throws SQLException {
        try (var statement = connection.createStatement()) {
            if (tenantId != null) {
                statement.execute("SET app.tenant_id = '" + tenantId + "'");
                statement.execute("SET ROLE " + APP_ROLE);
            }
            try (var rs = statement.executeQuery("SELECT count(*) FROM tenant_demo")) {   // WHERE 句なし
                rs.next();
                return rs.getLong(1);
            } finally {
                statement.execute("RESET ROLE");
            }
        }
    }

    private long updateOtherTenant(Connection connection, String tenantId) throws SQLException {
        try (var statement = connection.createStatement()) {
            statement.execute("SET app.tenant_id = '" + tenantId + "'");
            statement.execute("SET ROLE " + APP_ROLE);
            try {
                return statement.executeUpdate("UPDATE tenant_demo SET name = 'hacked' WHERE tenant_id = 'tenant-b'");
            } finally {
                statement.execute("RESET ROLE");
            }
        }
    }

    private String namesVisible(Connection connection, String tenantId) throws SQLException {
        try (var statement = connection.createStatement()) {
            statement.execute("SET app.tenant_id = '" + tenantId + "'");
            statement.execute("SET ROLE " + APP_ROLE);
            List<String> names = new java.util.ArrayList<>();
            try (var rs = statement.executeQuery("SELECT name FROM tenant_demo ORDER BY name")) {
                while (rs.next()) {
                    names.add(rs.getString(1));
                }
            } finally {
                statement.execute("RESET ROLE");
            }
            return String.join(", ", names);
        }
    }

    private void cleanup() {
        try {
            jdbc.execute("DROP TABLE IF EXISTS tenant_demo");
            jdbc.execute("DROP ROLE IF EXISTS " + APP_ROLE);
        } catch (Exception ignored) {
            // 後片付けの失敗は判定に影響しない
        }
    }
}
