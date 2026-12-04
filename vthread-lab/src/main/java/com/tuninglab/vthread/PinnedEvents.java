package com.tuninglab.vthread;

import jdk.jfr.Recording;
import jdk.jfr.consumer.RecordedEvent;
import jdk.jfr.consumer.RecordedFrame;
import jdk.jfr.consumer.RecordingFile;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.HashMap;
import java.util.Map;
import java.util.stream.Collectors;

/**
 * JFR jdk.VirtualThreadPinned を測定ウィンドウの間だけ記録して数える (JDK 21・25 共通の手段)。
 *
 * <p>閾値を 0 にする — デフォルトの 20 ms では pg_sleep(10 ms) の間の pin をすべて取り逃す。
 * JDK 25 には -Djdk.tracePinnedThreads がないので、2つのバージョンで同じ物差しになるのは JFR だけである。
 *
 * <p>当初は RecordingStream でリアルタイム集計していたが、同じ run を JFR ファイルで受けて比較すると
 * 2,720件中 41件しか入っていなかった(非同期配信の取りこぼし)。そこでウィンドウに合わせて Recording を start/stop し
 * ファイルにダンプしてから読み直す — stop がスレッドごとのバッファまで flush するので取りこぼしがない。
 * ファイルは残しておく: {@code jfr print --events jdk.VirtualThreadPinned <file>}.
 */
final class PinnedEvents implements AutoCloseable {

    private static final String EVENT = "jdk.VirtualThreadPinned";

    private final Recording recording = new Recording();
    private final Path file;

    private long count;
    private long totalNanos;
    private final Map<String, Long> bySite = new HashMap<>();

    PinnedEvents(Path file) {
        this.file = file;
        recording.enable(EVENT).withThreshold(Duration.ZERO).withStackTrace();
        recording.setToDisk(true);
    }

    void start() {
        recording.start();
    }

    void stopAndCount() throws IOException {
        recording.stop();
        if (file.getParent() != null) Files.createDirectories(file.getParent());
        recording.dump(file);
        for (RecordedEvent e : RecordingFile.readAllEvents(file)) {
            if (!e.getEventType().getName().equals(EVENT)) continue;
            count++;
            totalNanos += e.getDuration().toNanos();
            bySite.merge(site(e), 1L, Long::sum);
        }
    }

    /** 最も内側の JDK 外フレーム = どのコードが pin 状態でブロックしたか (アプリ / ドライバ / プール)。 */
    private static String site(RecordedEvent e) {
        if (e.getStackTrace() == null) return "(no-stack)";
        for (RecordedFrame f : e.getStackTrace().getFrames()) {
            String type = f.getMethod().getType().getName();
            if (type.startsWith("java.") || type.startsWith("jdk.") || type.startsWith("sun.")) continue;
            return type + "." + f.getMethod().getName();
        }
        return "(jdk-only)";
    }

    long count() {
        return count;
    }

    double avgMillis() {
        return count == 0 ? 0 : totalNanos / 1e6 / count;
    }

    /** "site:count|site:count" 上位 3件。 */
    String topSites() {
        return bySite.entrySet().stream()
                .sorted((a, b) -> Long.compare(b.getValue(), a.getValue()))
                .limit(3)
                .map(en -> en.getKey() + ":" + en.getValue())
                .collect(Collectors.joining("|"));
    }

    Path file() {
        return file;
    }

    @Override
    public void close() {
        recording.close();
    }
}
