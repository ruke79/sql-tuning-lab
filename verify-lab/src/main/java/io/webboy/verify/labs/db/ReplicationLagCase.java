package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;

/**
 * Q157 (Q65 の実務上の副作用) — 「投稿したのに一覧に出てこない」。
 *
 * <p>レプリカは非同期で追従するので、書き込み直後にレプリカを読むと古い値が見える。
 * 解決策としてよく使われる「セッションフラグ + 一定時間プライマリ読み取り」より正確な方法が
 * <b>LSN 比較</b>だ — 自分が書いた位置までレプリカが追いついたかを直接確認する。
 *
 * <p>レプリカがなければ判定せず INCONCLUSIVE として残す(compose.yaml の postgres-replica)。
 */
@Component
public class ReplicationLagCase extends VerificationCase {

    /** 再生遅延(recovery_min_apply_delay)がかかっていても余裕で追いつけるだけの時間を与える。 */
    private static final long REPLAY_TIMEOUT_MILLIS = 30_000;

    private final JdbcTemplate primary;
    private final String replicaUrl;
    private final String username;
    private final String password;

    public ReplicationLagCase(
            JdbcTemplate primary,
            @Value("${verify.replica.url:jdbc:postgresql://localhost:${REPLICA_PORT:5433}/verifylab}") String replicaUrl,
            @Value("${spring.datasource.username:verifylab}") String username,
            @Value("${spring.datasource.password:verifylab}") String password) {
        this.primary = primary;
        this.replicaUrl = replicaUrl;
        this.username = username;
        this.password = password;
    }

    @Override
    public String id() {
        return "DB-24";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "レプリカを追加したら、ユーザーが直前に書いたデータを読めない問題が起きました。";
    }

    @Override
    public String claim() {
        return "レプリケーションは非同期なので、書き込み直後にレプリカを読むと古い値が見える(read-your-writes 違反)。時間ベースの推測の代わりに書き込み時点の LSN を持ち回り、レプリカがそこまで追いついたかを確認すれば、追いついた場合だけレプリカに振り分けてプライマリの負荷を最小化できる";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // レプリケーション遅延は環境に左右される
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        if (!replicaAvailable()) {
            evidence.fact("レプリカ URL", replicaUrl);
            evidence.expectFlaky("検証にはストリーミングレプリカが必要 — 接続できない", false);
            evidence.note("`docker compose up -d postgres-replica` で起動すれば検証される。別のレプリカを使うには verify.replica.url で指定する。");
            return;
        }

        primary.execute("DROP TABLE IF EXISTS replica_demo");
        primary.execute("CREATE TABLE replica_demo (id int PRIMARY KEY, note text)");
        String ddlLsn = primary.queryForObject("SELECT pg_current_wal_insert_lsn()::text", String.class);

        try (Connection replica = DriverManager.getConnection(replicaUrl, username, password)) {
            // DDL がレプリカに反映されるまで — 時間を推測せず LSN で待つ
            waitUntilReplayed(replica, ddlLsn, REPLAY_TIMEOUT_MILLIS);

            boolean readOnly = queryBoolean(replica, "SELECT pg_is_in_recovery()");
            String writeAttempt = tryWriteOnReplica(replica);
            // レプリカに人為的な再生遅延がかかっているか(compose.yaml の recovery_min_apply_delay)
            String applyDelay = queryString(replica, "SHOW recovery_min_apply_delay");
            boolean delayConfigured = !"0".equals(applyDelay.trim());

            // 書き込み直後にすぐレプリカを読む
            primary.update("INSERT INTO replica_demo VALUES (1, 'just-written')");
            String writeLsn = primary.queryForObject("SELECT pg_current_wal_insert_lsn()::text", String.class);
            long immediately = countOnReplica(replica);

            // LSN が追いついたか確認してから読む
            boolean caughtUp = waitUntilReplayed(replica, writeLsn, REPLAY_TIMEOUT_MILLIS);
            long afterCatchUp = countOnReplica(replica);
            String lag = primary.queryForObject(
                    "SELECT coalesce(max(pg_wal_lsn_diff(sent_lsn, replay_lsn)), 0)::text FROM pg_stat_replication",
                    String.class);

            evidence.fact("レプリカがリカバリモードか(読み取り専用)", readOnly);
            evidence.fact("レプリカへの書き込みを試みた結果", writeAttempt);
            evidence.fact("レプリカの recovery_min_apply_delay", applyDelay);
            evidence.fact("書き込み直後にレプリカで読んだ行数", immediately);
            evidence.fact("書き込み時点の LSN", writeLsn);
            evidence.fact("LSN まで追いついた後にレプリカで読んだ行数", afterCatchUp);
            evidence.fact("現在のレプリケーション遅延(bytes)", lag);

            evidence.expect("レプリカは読み取り専用である", readOnly);
            evidence.expect("レプリカには書き込めない", writeAttempt.contains("SQLState"));
            evidence.expect("LSN 確認後は自分が書いたデータを読める", caughtUp && afterCatchUp == 1);

            // 再生遅延が設定されていれば「書き込み直後には見えない」が決定的に観測される。
            // 設定がなければ(同一ホストで数 ms 以内に追いつけば)観測の窓が開かないことがあるので、
            // 判定を断定せず INCONCLUSIVE として残す。
            String staleRead = "書き込み直後に即座に読むとまだ見えない(read-your-writes 違反)";
            if (delayConfigured) {
                evidence.expect(staleRead + " — 再生遅延 " + applyDelay + " で観測", immediately == 0);
            } else {
                evidence.expectFlaky(staleRead, immediately == 0);
            }
        } finally {
            primary.execute("DROP TABLE IF EXISTS replica_demo");
        }

        evidence.note("このラボはレプリカに recovery_min_apply_delay=2s を設定して WAL の再生を実際に遅らせている。プライマリとレプリカが同じ Docker ホスト上にあるとレプリケーションが数 ms 以内に追いつき、「古い値が見える」という窓自体が開かないからだ。結果を作り出したのではなく、実務で不規則に現れる遅延を観測可能な大きさに固定したものだ — 遅延がかかっていない環境ではこの項目を断定せず INCONCLUSIVE として残す。");
        evidence.note("セッションフラグで「N秒間プライマリ読み取り」をする方式がよくあるが、N を実測遅延の p99 より大きく取る必要があり、その分プライマリの負荷が増える。LSN 比較は正確な代わりに実装の手間が増える。");
        evidence.note("すべての読み取りを対象にする必要はない。「書いた直後にすぐ読む画面」(投稿完了、マイページ)だけに適用すれば、プライマリの負荷増加を最小限に抑えられる。");
        evidence.note("同期レプリケーション(synchronous_commit=on + synchronous_standby_names)で遅延を 0 にすることもできるが、そうすると書き込み遅延がレプリカ往復分だけ増え、レプリカが落ちると書き込みが止まる — 可用性と一貫性のトレードオフだ。");
        evidence.note("この現象は MSA-02 の結果整合性と同じ問題だ。技術的には正常動作なのに、ユーザーにはバグに見えるという点が核心である。");
    }

    private boolean replicaAvailable() {
        try (Connection connection = DriverManager.getConnection(replicaUrl, username, password)) {
            return queryBoolean(connection, "SELECT true");
        } catch (Exception e) {
            return false;
        }
    }

    private String tryWriteOnReplica(Connection replica) {
        try (var statement = replica.createStatement()) {
            statement.execute("INSERT INTO replica_demo VALUES (99, 'nope')");
            return "書き込み成功(想定外)";
        } catch (SQLException e) {
            return e.getClass().getSimpleName() + " (SQLState=" + e.getSQLState() + ")";
        }
    }

    private long countOnReplica(Connection replica) throws SQLException {
        try (var rs = replica.createStatement().executeQuery("SELECT count(*) FROM replica_demo")) {
            rs.next();
            return rs.getLong(1);
        }
    }

    /** レプリカが特定の LSN まで再生したかを確認する — 時間の推測ではなく位置の比較だ。 */
    private boolean waitUntilReplayed(Connection replica, String targetLsn, long timeoutMillis) throws Exception {
        long deadline = System.currentTimeMillis() + timeoutMillis;
        while (System.currentTimeMillis() < deadline) {
            try (var rs = replica.createStatement().executeQuery(
                    "SELECT pg_last_wal_replay_lsn() >= '" + targetLsn + "'::pg_lsn")) {
                rs.next();
                if (rs.getBoolean(1)) {
                    return true;
                }
            }
            Thread.sleep(50);
        }
        return false;
    }

    private String queryString(Connection connection, String sql) throws SQLException {
        try (var rs = connection.createStatement().executeQuery(sql)) {
            rs.next();
            return rs.getString(1);
        }
    }

    private boolean queryBoolean(Connection connection, String sql) throws SQLException {
        try (var rs = connection.createStatement().executeQuery(sql)) {
            rs.next();
            return rs.getBoolean(1);
        }
    }
}
