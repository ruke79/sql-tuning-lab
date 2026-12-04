package com.tuninglab.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.JdbcTemplate;

import java.io.BufferedReader;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.Types;
import java.util.ArrayList;
import java.util.List;

/**
 * 区切り文字ファイル(.tbl/.dat/.csv)をバッチ INSERT でロードする。
 * - dbgen/dsdgen が作る行末の余分な区切り文字('|')は自動除去
 * - MySQL は JDBC URL に rewriteBatchedStatements=true が必須 (multi-value insert に書き換え)
 *
 * すべてのフィールドはファイルから文字列として読むので、型変換はドライバに委ねる。
 * PostgreSQL は setString() で渡すとパラメータ型が varchar に確定し、
 * integer/date カラムへの INSERT が "column is of type integer but expression is of type
 * character varying" エラーで失敗する。そのため PG では Types.OTHER でバインドし
 * OID を unspecified にして、サーバに対象カラムの型を推論させる。
 */
public class DelimitedFileLoader {

    private static final Logger log = LoggerFactory.getLogger(DelimitedFileLoader.class);

    private final JdbcTemplate jdbc;
    private final Dialect dialect;
    private final char delimiter;
    private final int batchSize;

    public DelimitedFileLoader(JdbcTemplate jdbc, Dialect dialect, char delimiter, int batchSize) {
        this.jdbc = jdbc;
        this.dialect = dialect;
        this.delimiter = delimiter;
        this.batchSize = batchSize;
    }

    public long load(Path file, String table, int columnCount) {
        String placeholders = String.join(",", java.util.Collections.nCopies(columnCount, "?"));
        String insertSql = "INSERT INTO " + table + " VALUES (" + placeholders + ")";

        long total = 0;
        long startMs = System.currentTimeMillis();
        try (BufferedReader reader = Files.newBufferedReader(file, StandardCharsets.UTF_8)) {
            List<String[]> batch = new ArrayList<>(batchSize);
            String line;
            while ((line = reader.readLine()) != null) {
                if (line.isEmpty()) continue;
                batch.add(split(line, columnCount));
                if (batch.size() >= batchSize) {
                    flush(insertSql, batch);
                    total += batch.size();
                    batch.clear();
                    if (total % 500_000 == 0) {
                        log.info("{} <- {} rows ({} rows/s)", table, total,
                                total * 1000 / Math.max(1, System.currentTimeMillis() - startMs));
                    }
                }
            }
            if (!batch.isEmpty()) {
                flush(insertSql, batch);
                total += batch.size();
            }
        } catch (IOException e) {
            throw new RuntimeException("Failed to read " + file, e);
        }
        log.info("{} <- {} rows loaded in {} s", table, total,
                (System.currentTimeMillis() - startMs) / 1000);
        return total;
    }

    private String[] split(String line, int columnCount) {
        // dbgen スタイル: 行末に区切り文字がもう 1つ付く → 除去
        if (!line.isEmpty() && line.charAt(line.length() - 1) == delimiter) {
            line = line.substring(0, line.length() - 1);
        }
        String[] parts = line.split(java.util.regex.Pattern.quote(String.valueOf(delimiter)), -1);
        if (parts.length != columnCount) {
            throw new IllegalStateException(
                    "Expected " + columnCount + " columns but got " + parts.length + ": " + line);
        }
        return parts;
    }

    private void flush(String insertSql, List<String[]> batch) {
        jdbc.batchUpdate(insertSql, batch, batch.size(), (PreparedStatement ps, String[] row) -> {
            for (int i = 0; i < row.length; i++) {
                setValue(ps, i + 1, row[i]);
            }
        });
    }

    private void setValue(PreparedStatement ps, int idx, String raw) throws SQLException {
        boolean isNull = raw == null || raw.isEmpty() || raw.equals("\\N");
        if (dialect == Dialect.POSTGRES) {
            // Oid.UNSPECIFIED でバインド → サーバが対象カラムの型にキャスト
            ps.setObject(idx, isNull ? null : raw, Types.OTHER);
        } else if (isNull) {
            ps.setNull(idx, Types.VARCHAR);
        } else {
            ps.setString(idx, raw);   // MySQL は文字列 → 数値/日付の暗黙変換をサポート
        }
    }
}
