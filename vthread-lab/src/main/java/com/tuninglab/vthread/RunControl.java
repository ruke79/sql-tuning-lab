package com.tuninglab.vthread;

import java.util.concurrent.atomic.LongAdder;

/** ワーカー間で共有する実行状態: ウォームアップ/測定/停止フラグとエラーカウンター。 */
final class RunControl {

    private volatile boolean measuring;
    private volatile boolean stopped;

    final LongAdder timeouts = new LongAdder();
    final LongAdder otherErrors = new LongAdder();
    volatile String lastError;

    boolean measuring() {
        return measuring;
    }

    boolean stopped() {
        return stopped;
    }

    void startMeasuring() {
        timeouts.reset();
        otherErrors.reset();
        measuring = true;
    }

    void stopMeasuring() {
        measuring = false;
    }

    void stop() {
        stopped = true;
    }
}
