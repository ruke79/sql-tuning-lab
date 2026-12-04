package com.tuninglab.common;

/** 対象 DBMS の方言。EXPLAIN の文法とロード戦略が変わる。 */
public enum Dialect {
    POSTGRES,
    MYSQL,
    CLICKHOUSE;

    public static Dialect fromJdbcUrl(String url) {
        if (url.startsWith("jdbc:postgresql")) return POSTGRES;
        if (url.startsWith("jdbc:mysql")) return MYSQL;
        if (url.startsWith("jdbc:clickhouse") || url.startsWith("jdbc:ch")) return CLICKHOUSE;
        throw new IllegalArgumentException("Unknown JDBC url: " + url);
    }
}
