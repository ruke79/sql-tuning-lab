package com.tuninglab.vthread;

import java.util.Arrays;

/**
 * クリティカルセクションの形。ロックオブジェクトは作業(worker)ごとに別々に持つので<b>競合はない</b> —
 * ここで測りたいのはロック競合ではなく「ブロッキング中にキャリアを占有するか(pinning)」だけである。
 */
public enum Mode {
    /** ロックなし (基準)。 */
    NONE("none"),
    /** synchronized 内でコネクション取得 + クエリ (H1)。 */
    SYNC_IO("sync-io"),
    /** 同じ区間を ReentrantLock で (H2)。 */
    LOCK_IO("lock-io"),
    /** synchronized 内ではコネクション取得のみ、クエリはロックの外 (H3)。 */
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
                        "--mode は none | sync-io | lock-io | sync-acquire のいずれか: " + label));
    }
}
