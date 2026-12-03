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
 * JFR jdk.VirtualThreadPinned 를 측정 창 동안만 기록해 센다 (JDK 21·25 공통 수단).
 *
 * <p>임계값을 0 으로 둔다 — 기본 20 ms 면 pg_sleep(10 ms) 동안의 pin 을 전부 놓친다.
 * JDK 25 에는 -Djdk.tracePinnedThreads 가 없으므로 JFR 만 두 버전에서 같은 잣대다.
 *
 * <p>처음에는 RecordingStream 으로 실시간 집계했는데, 같은 run 을 JFR 파일로 받아 비교해 보니
 * 2,720건 중 41건만 들어왔다(비동기 전달 누락). 그래서 창에 맞춰 Recording 을 start/stop 하고
 * 파일로 덤프한 뒤 다시 읽는다 — stop 이 스레드별 버퍼까지 flush 하므로 누락이 없다.
 * 파일은 남겨 둔다: {@code jfr print --events jdk.VirtualThreadPinned <file>}.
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

    /** 가장 안쪽의 JDK 바깥 프레임 = 어느 코드가 pin 상태로 블로킹했나 (앱 / 드라이버 / 풀). */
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

    /** "site:count|site:count" 상위 3개. */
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
