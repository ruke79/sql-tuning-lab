package io.webboy.verify.labs.jpa;

import org.hibernate.resource.jdbc.spi.StatementInspector;

import java.util.ArrayList;
import java.util.List;

/**
 * Hibernate が実際に発行した SQL 文字列を捕まえておくインスペクタ。
 * JPA-06 で「コレクション fetch join + ページング」の SQL に limit 句がないことを証明するのに使う。
 *
 * <p>start() を呼んだスレッドでのみ収集するので、普段はコストを一切残さない。
 */
public class CapturingStatementInspector implements StatementInspector {

    private static final ThreadLocal<List<String>> BUFFER = new ThreadLocal<>();

    public static void start() {
        BUFFER.set(new ArrayList<>());
    }

    public static List<String> stop() {
        List<String> captured = BUFFER.get();
        BUFFER.remove();
        return captured == null ? List.of() : List.copyOf(captured);
    }

    @Override
    public String inspect(String sql) {
        List<String> buffer = BUFFER.get();
        if (buffer != null) {
            buffer.add(sql);
        }
        return sql;
    }
}
