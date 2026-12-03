package com.tuninglab.vthread;

import java.util.concurrent.atomic.LongAdder;

/** 워커들이 공유하는 실행 상태: 워밍업/측정/정지 플래그와 오류 카운터. */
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
