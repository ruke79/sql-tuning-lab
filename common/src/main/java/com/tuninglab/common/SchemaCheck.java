package com.tuninglab.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.JdbcTemplate;

import java.util.ArrayList;
import java.util.Collection;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/**
 * クエリ実行前に必要なテーブルが準備できているか確認する。
 *
 * 準備ができていない状態でクエリを投げると JDBC のスタックトレースばかりが大量に出て
 * 「何を先にやるべきか」が埋もれてしまう。そこで事前に確認し、やるべきことを知らせる。
 */
public final class SchemaCheck {

    private static final Logger log = LoggerFactory.getLogger(SchemaCheck.class);

    private SchemaCheck() {}

    /** 存在しないテーブルの一覧を返す。確認できなければ空リスト。 */
    public static List<String> missingTables(JdbcTemplate jdbc, Dialect dialect,
                                             Collection<String> expected) {
        String sql = switch (dialect) {
            case POSTGRES -> """
                    SELECT tablename FROM pg_tables
                    WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
                    """;
            case MYSQL -> """
                    SELECT table_name FROM information_schema.tables
                    WHERE table_schema = database()
                    """;
            case CLICKHOUSE -> null;   // データベース構造が別なので省略
        };
        if (sql == null) {
            return List.of();
        }
        List<String> present;
        try {
            present = jdbc.query(sql, (rs, i) -> rs.getString(1));
        } catch (Exception e) {
            log.debug("スキーマ確認に失敗(無視して続行): {}", e.getMessage());
            return List.of();
        }
        if (present == null) {
            return List.of();   // 確認不可 → ブロックしない
        }
        // DBMS/ドライバによってテーブル名の大文字小文字が異なって返ることがあるため、比較時に正規化する
        Set<String> presentLower = new HashSet<>();
        for (String p : present) {
            if (p != null) {
                presentLower.add(p.toLowerCase(Locale.ROOT));
            }
        }
        List<String> missing = new ArrayList<>();
        for (String t : expected) {
            if (!presentLower.contains(t.toLowerCase(Locale.ROOT))) {
                missing.add(t);
            }
        }
        return missing;
    }

    /**
     * ClickHouse 専用の準備確認。データベース/テーブル構造が異なるため別に扱う。
     *
     * @param database 例: "gharchive"
     * @param table    例: "github_events"
     */
    public static boolean clickhouseReady(JdbcTemplate jdbc, String database, String table) {
        Long exists;
        try {
            exists = jdbc.queryForObject(
                    "SELECT count() FROM system.tables WHERE database = '" + database
                            + "' AND name = '" + table + "'", Long.class);
        } catch (Exception e) {
            log.debug("スキーマ確認に失敗(無視して続行): {}", e.getMessage());
            return true;
        }
        if (exists == null || exists == 0) {
            log.error("");
            log.error("{}.{} テーブルがありません。", database, table);
            log.error("");
            log.error("先に以下を実行してください:");
            log.error("  ./gradlew :clickhouse-lab:bootRun --args=\"schema\"");
            log.error("  ./gradlew :clickhouse-lab:bootRun --args=\"load --from=2024-01-01 --to=2024-01-01 --hours=0-5\"");
            log.error("");
            return false;
        }
        try {
            Long rows = jdbc.queryForObject("SELECT count() FROM " + database + "." + table, Long.class);
            if (rows == null || rows == 0) {
                log.error("");
                log.error("{}.{} が空です。先にデータをロードしてください:", database, table);
                log.error("  ./gradlew :clickhouse-lab:bootRun --args=\"load --from=2024-01-01 --to=2024-01-01 --hours=0-5\"");
                log.error("");
                return false;
            }
            log.info("準備確認: {}.{} {} 行", database, table, rows);
        } catch (Exception e) {
            log.warn("行数の確認に失敗: {}", e.getMessage());
        }
        return true;
    }

    /**
     * 準備状態を点検し、問題があれば何をすべきかを出力したうえで false を返す。
     *
     * @param module    gradle モジュール名 (例: "tpch", "tpcds")
     * @param db        --db の値 (例: "postgres")
     * @param factTable 空かどうかを確認する代表テーブル (例: "lineitem")
     */
    public static boolean ready(JdbcTemplate jdbc, Dialect dialect, Collection<String> expected,
                                String module, String db, String factTable) {
        List<String> missing = missingTables(jdbc, dialect, expected);
        if (!missing.isEmpty()) {
            log.error("");
            log.error("テーブルがありません: {}", String.join(", ", missing));
            log.error("");
            log.error("先に以下を順番に実行してください:");
            log.error("  ./gradlew :{}:bootRun --args=\"generate\"", module);
            log.error("  ./gradlew :{}:bootRun --args=\"schema --db={}\"", module, db);
            log.error("  ./gradlew :{}:bootRun --args=\"load   --db={}\"", module, db);
            log.error("  ./gradlew :{}:bootRun --args=\"index  --db={}\"", module, db);
            log.error("");
            return false;
        }
        try {
            Long rows = jdbc.queryForObject("SELECT count(*) FROM " + factTable, Long.class);
            if (rows == null || rows == 0) {
                log.error("");
                log.error("{} テーブルが空です。先にデータをロードしてください:", factTable);
                log.error("  ./gradlew :{}:bootRun --args=\"generate\"", module);
                log.error("  ./gradlew :{}:bootRun --args=\"load --db={}\"", module, db);
                log.error("");
                return false;
            }
            log.info("準備確認: {} {} 行", factTable, rows);
        } catch (Exception e) {
            log.warn("{} 行数の確認に失敗: {}", factTable, e.getMessage());
        }
        return true;
    }
}
