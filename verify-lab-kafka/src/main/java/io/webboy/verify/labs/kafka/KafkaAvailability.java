package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.Evidence;

/**
 * ブローカーがないときの共通処理。
 *
 * <p>「ブローカーがない」ことと「命題が誤っている」ことはまったく違う。ブローカーがなければ
 * REFUTED ではなく INCONCLUSIVE として残し、検証できなかったという事実そのものをレポートに残す。
 */
final class KafkaAvailability {

    private KafkaAvailability() {
    }

    static void markUnavailable(Evidence evidence, Brokers brokers) {
        evidence.fact("bootstrap.servers", brokers.bootstrapServers());
        evidence.expectFlaky("ブローカーに接続できなければ検証できない — 現在は接続できない", false);
        evidence.note("`docker compose up -d` で kafka サービスを起動すれば検証される。"
                + "別のブローカーを使うには verify.kafka.bootstrap-servers または KAFKA_BOOTSTRAP_SERVERS で指定する。");
    }
}
