package com.tuninglab.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.core.io.Resource;
import org.springframework.jdbc.core.JdbcTemplate;

import java.io.IOException;
import java.nio.charset.StandardCharsets;

/** クラスパスの .sql スクリプトをセミコロン単位で実行する。 */
public class SqlScriptRunner {

    private static final Logger log = LoggerFactory.getLogger(SqlScriptRunner.class);

    private final JdbcTemplate jdbc;

    public SqlScriptRunner(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    public void run(Resource resource) {
        String script;
        try {
            script = resource.getContentAsString(StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw new RuntimeException("Cannot read " + resource, e);
        }
        for (String statement : split(script)) {
            String sql = stripComments(statement).trim();
            if (sql.isEmpty()) continue;
            log.info("DDL: {}", firstLine(sql));
            jdbc.execute(sql);
        }
    }

    /**
     * セミコロンで分割するが、<b>ドル引用ブロック({@code $$ ... $$}) 内のセミコロンは飛ばす。</b>
     * 単純に {@code split(";")} すると PostgreSQL の {@code DO $$ ... END $$} が細切れになって
     * 構文エラーになる。インデックススクリプトが「すでにあればスキップする」を DO ブロックで表現しているので
     * この処理が必要である。
     */
    static java.util.List<String> split(String script) {
        java.util.List<String> out = new java.util.ArrayList<>();
        StringBuilder cur = new StringBuilder();
        boolean inDollar = false;
        for (int i = 0; i < script.length(); i++) {
            char c = script.charAt(i);
            if (c == '$' && i + 1 < script.length() && script.charAt(i + 1) == '$') {
                inDollar = !inDollar;
                cur.append("$$");
                i++;
                continue;
            }
            if (c == ';' && !inDollar) {
                out.add(cur.toString());
                cur.setLength(0);
                continue;
            }
            cur.append(c);
        }
        if (!cur.toString().isBlank()) out.add(cur.toString());
        return out;
    }

    private String stripComments(String sql) {
        return sql.lines()
                .filter(l -> !l.trim().startsWith("--"))
                .reduce((a, b) -> a + "\n" + b)
                .orElse("");
    }

    private String firstLine(String sql) {
        String line = sql.lines().findFirst().orElse(sql);
        return line.length() > 80 ? line.substring(0, 80) + "..." : line;
    }
}
