package com.tuninglab.vthread;

import java.util.Arrays;

/**
 * 임계 구역의 모양. 락 객체는 작업(worker)마다 따로 두므로 <b>경합은 없다</b> —
 * 여기서 재려는 것은 락 경합이 아니라 "블로킹 중 캐리어를 점유하는가(pinning)" 뿐이다.
 */
public enum Mode {
    /** 락 없음 (기준). */
    NONE("none"),
    /** synchronized 안에서 커넥션 획득 + 쿼리 (H1). */
    SYNC_IO("sync-io"),
    /** 같은 구간을 ReentrantLock 으로 (H2). */
    LOCK_IO("lock-io"),
    /** synchronized 안에서 커넥션 획득만, 쿼리는 락 밖 (H3). */
    SYNC_ACQUIRE("sync-acquire");

    private final String label;

    Mode(String label) {
        this.label = label;
    }

    public String label() {
        return label;
    }

    public static Mode of(String label) {
        return Arrays.stream(values())
                .filter(m -> m.label.equals(label))
                .findFirst()
                .orElseThrow(() -> new IllegalArgumentException(
                        "--mode 는 none | sync-io | lock-io | sync-acquire 중 하나: " + label));
    }
}
