package com.tuninglab.common;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Comparator;
import java.util.List;
import java.util.regex.Pattern;
import java.util.stream.Stream;

/**
 * 公式生成器が並列モードで作った分割ファイルまで探す。
 *
 *   dsdgen -parallel 4 -child 1  →  store_sales_1_4.dat
 *   dbgen  -C 4 -S 1             →  lineitem.tbl.1
 *
 * 単一ファイル(store_sales.dat / lineitem.tbl)も当然マッチする。
 * "customer" で照会するときに customer_address.dat が混ざらないよう、正規表現で正確に区別する。
 */
public final class DataFiles {

    private DataFiles() {}

    /** TPC-DS: {table}.dat または {table}_{child}_{parallel}.dat */
    public static List<Path> findDat(Path dir, String table) {
        return find(dir, Pattern.compile(Pattern.quote(table) + "(_\\d+_\\d+)?\\.dat"));
    }

    /** TPC-H: {table}.tbl または {table}.tbl.{child} */
    public static List<Path> findTbl(Path dir, String table) {
        return find(dir, Pattern.compile(Pattern.quote(table) + "\\.tbl(\\.\\d+)?"));
    }

    private static List<Path> find(Path dir, Pattern pattern) {
        if (!Files.isDirectory(dir)) {
            return List.of();
        }
        try (Stream<Path> files = Files.list(dir)) {
            return files.filter(Files::isRegularFile)
                    .filter(p -> pattern.matcher(p.getFileName().toString()).matches())
                    .sorted(Comparator.comparing(p -> p.getFileName().toString()))
                    .toList();
        } catch (IOException e) {
            throw new UncheckedIOException("Cannot list " + dir, e);
        }
    }
}
