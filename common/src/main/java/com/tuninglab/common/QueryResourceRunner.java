package com.tuninglab.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.core.io.Resource;
import org.springframework.core.io.support.PathMatchingResourcePatternResolver;
import org.springframework.jdbc.core.JdbcTemplate;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.List;

/**
 * classpath:queries/*.sql を探し、ベンチマーク実行 + 実行計画の収集を一度に処理する。
 * 各ベンチマークモジュールが共有する共通 CLI バックエンド。
 */
public class QueryResourceRunner {

    private static final Logger log = LoggerFactory.getLogger(QueryResourceRunner.class);

    private final JdbcTemplate jdbc;
    private final Dialect dialect;
    private final String queryLocationPattern;

    public QueryResourceRunner(JdbcTemplate jdbc, Dialect dialect, String queryLocationPattern) {
        this.jdbc = jdbc;
        this.dialect = dialect;
        this.queryLocationPattern = queryLocationPattern;
    }

    public List<Resource> listQueries() {
        try {
            Resource[] resources = new PathMatchingResourcePatternResolver()
                    .getResources(queryLocationPattern);
            List<Resource> sorted = new ArrayList<>(Arrays.asList(resources));
            sorted.sort(Comparator.comparing(Resource::getFilename,
                    Comparator.nullsLast(Comparator.naturalOrder())));
            return sorted;
        } catch (IOException e) {
            throw new RuntimeException("Cannot list " + queryLocationPattern, e);
        }
    }

    /** query 名(拡張子を除く)が一致するものだけ、null なら全部実行 */
    public void runAll(String onlyQuery, int warmup, int iterations, boolean explain) {
        QueryBenchmark benchmark = new QueryBenchmark(jdbc);
        ExplainService explainService = new ExplainService(jdbc, dialect);
        List<BenchmarkResult> results = new ArrayList<>();

        List<Resource> queries = listQueries();

        // --query に存在しない名前を渡すと、以前は何も実行せずに静かに終わっていた
        // ("SUMMARY (POSTGRES, 0 queries)" だけが INFO で出て目立たない)。
        // モジュールごとにクエリ名が異なるので(tpch=q03, tpcds=q03_brand_by_year)タイプミスが多い箇所であり、
        // 実行されてもいないものを実行したと勘違いさせる。そこでここで弾いて一覧を見せる。
        if (onlyQuery != null) {
            boolean known = queries.stream().anyMatch(r -> onlyQuery.equalsIgnoreCase(baseName(r)));
            if (!known) {
                String available = queries.stream().map(this::baseName).sorted()
                        .collect(java.util.stream.Collectors.joining(", "));
                throw new IllegalArgumentException(
                        "そのようなクエリはない: '" + onlyQuery + "'\n  使用可能: "
                        + (available.isEmpty() ? "(なし)" : available));
            }
        }

        for (Resource r : queries) {
            String name = baseName(r);
            if (onlyQuery != null && !onlyQuery.equalsIgnoreCase(name)) continue;
            String sql = read(r);
            log.info("==== {} ====", name);
            if (explain) {
                log.info("--- EXPLAIN ANALYZE ---\n{}", explainService.analyze(sql));
            }
            BenchmarkResult result = benchmark.run(name, sql, warmup, iterations);
            log.info(result.summaryLine());
            results.add(result);
        }

        log.info("========== SUMMARY ({}, {} queries) ==========", dialect, results.size());
        results.forEach(r -> log.info(r.summaryLine()));
    }

    private String baseName(Resource r) {
        String f = r.getFilename() == null ? "query" : r.getFilename();
        int dot = f.lastIndexOf('.');
        return dot > 0 ? f.substring(0, dot) : f;
    }

    private String read(Resource r) {
        try {
            return r.getContentAsString(StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw new RuntimeException("Cannot read " + r, e);
        }
    }
}
