package com.tuninglab.common;

import org.springframework.jdbc.core.JdbcTemplate;

import java.util.List;

/** DBMS ごとの実行計画を収集する。 */
public class ExplainService {

    private final JdbcTemplate jdbc;
    private final Dialect dialect;

    public ExplainService(JdbcTemplate jdbc, Dialect dialect) {
        this.jdbc = jdbc;
        this.dialect = dialect;
    }

    /** 実行せずに推定計画だけを照会 */
    public String plan(String sql) {
        return switch (dialect) {
            case POSTGRES -> collect("EXPLAIN " + sql);
            case MYSQL -> collect("EXPLAIN FORMAT=TREE " + sql);
            case CLICKHOUSE -> collect("EXPLAIN indexes = 1 " + sql);
        };
    }

    /** 実際に実行した後の計画 + 実測コストを照会 (ClickHouse は PIPELINE で代替) */
    public String analyze(String sql) {
        return switch (dialect) {
            case POSTGRES -> collect("EXPLAIN (ANALYZE, BUFFERS) " + sql);
            case MYSQL -> collect("EXPLAIN ANALYZE " + sql);
            case CLICKHOUSE -> collect("EXPLAIN PIPELINE " + sql);
        };
    }

    private String collect(String explainSql) {
        List<String> lines = jdbc.query(explainSql, (rs, i) -> rs.getString(1));
        return String.join(System.lineSeparator(), lines);
    }
}
