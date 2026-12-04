package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;

@Component
public class IsolationLevelCase extends VerificationCase {

    private final DataSource dataSource;
    private final JdbcTemplate jdbc;

    public IsolationLevelCase(DataSource dataSource, JdbcTemplate jdbc) {
        this.dataSource = dataSource;
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-01";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "READ COMMITTED と REPEATABLE READ の違いを実際の現象で説明してください。";
    }

    @Override
    public String claim() {
        return "READ COMMITTED は同じトランザクション内で 2 回読むと値が変わりうる(non-repeatable read)が、REPEATABLE READ は変わらない";
    }

    /** PostgreSQL の MVCC スナップショットは決定的なので、H2 のときと違って環境依存扱いにはしない。 */
    @Override
    public boolean nondeterministic() {
        return false;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        jdbc.execute("DROP TABLE IF EXISTS iso_demo");
        jdbc.execute("CREATE TABLE iso_demo (id INT PRIMARY KEY, val INT)");
        jdbc.update("INSERT INTO iso_demo VALUES (1, 100) ON CONFLICT (id) DO UPDATE SET val = EXCLUDED.val");

        int readCommittedDelta = readTwiceWhileUpdated(Connection.TRANSACTION_READ_COMMITTED);
        int repeatableReadDelta = readTwiceWhileUpdated(Connection.TRANSACTION_REPEATABLE_READ);

        evidence.fact("DB 製品", databaseProduct());
        evidence.fact("READ COMMITTED — 2 回目の読み取り - 1 回目の読み取り", readCommittedDelta);
        evidence.fact("REPEATABLE READ — 2 回目の読み取り - 1 回目の読み取り", repeatableReadDelta);

        evidence.expect("READ COMMITTED では再読み取りの値が変わる(non-repeatable read)", readCommittedDelta != 0);
        evidence.expect("REPEATABLE READ ではスナップショットが維持される", repeatableReadDelta == 0);

        jdbc.execute("DROP TABLE IF EXISTS iso_demo");

        evidence.note("このラボの DB は PostgreSQL 16 だ。PostgreSQL の REPEATABLE READ はトランザクション最初の文の時点の "
                + "スナップショットを最後まで維持する方式(スナップショット分離)なので、ファントムリードまで一緒に防がれる — "
                + "gap lock で防ぐ MySQL InnoDB とは仕組みが違うので、「標準の表」をそのまま暗記して答えてはいけない。");
        evidence.note("面接で表の暗記より大事なのは「自分が使う DB の既定の分離レベルが何か」だ — "
                + "PostgreSQL/Oracle は READ COMMITTED、MySQL InnoDB は REPEATABLE READ が既定だ。");
        evidence.note("MySQL InnoDB との比較が必要なら compose.yaml に MySQL サービスを追加し、"
                + "DB_URL だけ変えて同じケースを実行すればよい。");
    }

    private int readTwiceWhileUpdated(int isolationLevel) throws Exception {
        try (Connection reader = dataSource.getConnection()) {
            reader.setAutoCommit(false);
            reader.setTransactionIsolation(isolationLevel);
            int first = readValue(reader);

            try (Connection writer = dataSource.getConnection()) {
                writer.setAutoCommit(true);
                try (PreparedStatement ps = writer.prepareStatement("UPDATE iso_demo SET val = val + 1 WHERE id = 1")) {
                    ps.executeUpdate();
                }
            }

            int second = readValue(reader);
            reader.rollback();
            return second - first;
        }
    }

    private String databaseProduct() throws Exception {
        try (Connection connection = dataSource.getConnection()) {
            return connection.getMetaData().getDatabaseProductName()
                    + " " + connection.getMetaData().getDatabaseProductVersion();
        }
    }

    private int readValue(Connection connection) throws Exception {
        try (PreparedStatement ps = connection.prepareStatement("SELECT val FROM iso_demo WHERE id = 1");
             ResultSet rs = ps.executeQuery()) {
            rs.next();
            return rs.getInt(1);
        }
    }
}
