package com.tuninglab.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.JdbcTemplate;

import java.util.Collection;

/**
 * オプティマイザ統計だけを別途更新する。
 *
 * 演習設計上の重要点: index コマンドは「インデックス作成 + 統計更新(ANALYZE)」を一度に行うため、
 * インデックス前/後だけを比較すると 2つの変数が同時に変わり、原因を切り分けられない。
 * 統計の効果とインデックスの効果を分けて見るには、このコマンドで統計だけを先に更新して測定する。
 *
 * 逆に「統計なしの状態」に戻すきれいな方法はない。
 * schema → load を再実行するのが最も正確である。
 */
public final class Statistics {

    private static final Logger log = LoggerFactory.getLogger(Statistics.class);

    private Statistics() {}

    public static void analyze(JdbcTemplate jdbc, Dialect dialect, Collection<String> tables) {
        long start = System.currentTimeMillis();
        switch (dialect) {
            case POSTGRES -> {
                log.info("ANALYZE (現在の DB の全テーブル)");
                jdbc.execute("ANALYZE");
            }
            case MYSQL -> tables.forEach(t -> {
                log.info("ANALYZE TABLE {}", t);
                jdbc.execute("ANALYZE TABLE " + t);
            });
            case CLICKHOUSE ->
                log.info("ClickHouse は別途の統計更新が不要 (MergeTree パートのメタデータを使用)");
        }
        log.info("統計更新完了 ({} ms)", System.currentTimeMillis() - start);
    }

    /**
     * VACUUM ANALYZE: 統計更新 + visibility map の設定。
     *
     * visibility map が空だと Index Only Scan が不利に評価され、
     * ロード直後のテーブルは運用中のテーブルとは異なる実行計画を出す。
     * 「統計のみ」の効果と「visibility map」の効果を分けるには、analyze とこのコマンドを使い分ける。
     */
    public static void vacuumAnalyze(JdbcTemplate jdbc, Dialect dialect, Collection<String> tables) {
        long start = System.currentTimeMillis();
        switch (dialect) {
            case POSTGRES -> tables.forEach(t -> {
                log.info("VACUUM ANALYZE {}", t);
                jdbc.execute("VACUUM ANALYZE " + t);
            });
            case MYSQL -> {
                log.warn("MySQL には visibility map の概念がない。ANALYZE TABLE で代替する。");
                analyze(jdbc, dialect, tables);
                return;
            }
            case CLICKHOUSE -> {
                log.info("ClickHouse は該当なし");
                return;
            }
        }
        log.info("VACUUM ANALYZE 完了 ({} ms)", System.currentTimeMillis() - start);
    }
}
