package com.tuninglab.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.JdbcTemplate;

import java.sql.ResultSet;
import java.util.ArrayList;
import java.util.List;

/**
 * クエリを繰り返し実行して latency 統計を収集する。
 * - warmup 実行でバッファキャッシュを満たしてから測定 (cold/warm を比較したければ warmup=0)
 * - 結果行をすべて消費(fetch)し、実際の転送コストまで含める
 */
public class QueryBenchmark {

    private static final Logger log = LoggerFactory.getLogger(QueryBenchmark.class);

    private final JdbcTemplate jdbc;

    public QueryBenchmark(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    public BenchmarkResult run(String name, String sql, int warmup, int iterations) {
        for (int i = 0; i < warmup; i++) {
            consume(sql);
        }
        List<Double> times = new ArrayList<>(iterations);
        long rows = 0;
        for (int i = 0; i < iterations; i++) {
            long start = System.nanoTime();
            rows = consume(sql);
            double ms = (System.nanoTime() - start) / 1_000_000.0;
            times.add(ms);
            log.debug("{} run {}/{}: {} ms", name, i + 1, iterations, String.format("%.1f", ms));
        }
        return new BenchmarkResult(name, iterations, rows, times);
    }

    private long consume(String sql) {
        Long count = jdbc.query(sql, rs -> {
            long n = 0;
            int cols = rs.getMetaData().getColumnCount();
            while (rs.next()) {
                // すべてのカラムを実際に読み、lazy fetch の最適化を防ぐ
                for (int c = 1; c <= cols; c++) {
                    rs.getObject(c);
                }
                n++;
            }
            return n;
        });
        return count == null ? 0 : count;
    }

    /** ResultSet を消費せずに DML/DDL の実行時間を測定 */
    public double executeTimed(String sql) {
        long start = System.nanoTime();
        jdbc.execute(sql);
        return (System.nanoTime() - start) / 1_000_000.0;
    }
}
