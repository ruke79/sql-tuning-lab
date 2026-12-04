package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.admin.ListOffsetsResult;
import org.apache.kafka.clients.admin.OffsetSpec;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.ConsumerRecords;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.common.TopicPartition;
import org.springframework.stereotype.Component;

import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.concurrent.TimeUnit;

/**
 * Q42 · Q45 — コンシューマーラグは「到着率 − 処理率」の積分である。
 *
 * <p>{@code MSA-03} はこの関係を数式で模擬する。ここでは実際のブローカーに溜めておき
 * {@code Admin} でラグを照会する — 運用でスケールのトリガーに使うまさにその指標である。
 */
@Component
public class ConsumerLagCase extends VerificationCase {

    private static final String TOPIC = "verify-lag";
    private static final String GROUP = "verify-lag-group";
    private static final int TOTAL = 500;
    private static final int FIRST_BATCH = 100;

    private final Brokers brokers;

    public ConsumerLagCase(Brokers brokers) {
        this.brokers = brokers;
    }

    @Override
    public String id() {
        return "KAFKA-02";
    }

    @Override
    public String category() {
        return "kafka";
    }

    @Override
    public String question() {
        return "トラフィック急増を Kafka で吸収すると言いましたが、何を見て対応しますか？";
    }

    @Override
    public String claim() {
        return "キューは瞬間的なピークを平準化するだけで、処理率が到着率に届かなければその分コンシューマーラグが溜まる。ラグはブローカーに問い合わせれば正確に出るのでオートスケールのトリガーに使え、処理率が追いつけば 0 に戻る";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        if (!brokers.available()) {
            KafkaAvailability.markUnavailable(evidence, brokers);
            return;
        }
        brokers.recreateTopic(TOPIC, 1);

        try (KafkaProducer<String, String> producer = brokers.producer(Map.of())) {
            for (int i = 0; i < TOTAL; i++) {
                producer.send(new ProducerRecord<>(TOPIC, "k" + (i % 5), "event-" + i));
            }
            producer.flush();
        }

        long lagAfterProduce = lag();

        int consumedFirst = consumeAndCommit(FIRST_BATCH);
        long lagAfterPartialConsume = lag();

        int consumedRest = consumeAndCommit(TOTAL);
        long lagAfterFullConsume = lag();

        evidence.fact("発行件数", TOTAL);
        evidence.fact("発行直後のラグ", lagAfterProduce);
        evidence.fact("一部(" + consumedFirst + "件)処理後のラグ", lagAfterPartialConsume);
        evidence.fact("残り(" + consumedRest + "件)処理後のラグ", lagAfterFullConsume);

        evidence.expectEquals("誰も消費しなければラグは発行件数のままである", TOTAL, lagAfterProduce);
        evidence.expectEquals("処理した分だけラグが減る",
                (long) (TOTAL - consumedFirst), lagAfterPartialConsume);
        evidence.expectEquals("処理率が追いつけばラグは 0 になる", 0L, lagAfterFullConsume);

        brokers.deleteTopic(TOPIC);

        evidence.note("ラグは「今何件滞留しているか」であって「どれだけ遅れているか」ではない。処理時間の長いコンシューマーならラグ 100件が 10分の遅延のこともあるので、スケールの閾値は件数ではなく「ラグ ÷ 処理率 = 予想遅延」で設定する方が正確である。");
        evidence.note("コンシューマーを増やしてもパーティション数を超えると遊ぶコンシューマーが出る — オートスケールの上限はパーティション数である(KAFKA-05)。");
        evidence.note("到着率が処理率を「継続的に」上回ればラグは無限に増える。キューは時間を稼ぐだけなので前段のレートリミットも併せて必要だという点は、MSA-03 の結論と同じである。");
    }

    /** ブローカーが把握しているラグ = (パーティション末尾オフセット) − (グループがコミットしたオフセット)。 */
    private long lag() throws Exception {
        TopicPartition partition = new TopicPartition(TOPIC, 0);
        try (Admin admin = brokers.admin()) {
            ListOffsetsResult endOffsets = admin.listOffsets(Map.of(partition, OffsetSpec.latest()));
            long end = endOffsets.partitionResult(partition).get(15, TimeUnit.SECONDS).offset();

            var committed = admin.listConsumerGroupOffsets(brokers.groupId(GROUP))
                    .partitionsToOffsetAndMetadata().get(15, TimeUnit.SECONDS);
            long current = committed.containsKey(partition) && committed.get(partition) != null
                    ? committed.get(partition).offset()
                    : 0L;
            return end - current;
        }
    }

    /**
     * ちょうど max 件までだけ処理してコミットする。
     *
     * <p>コミットは poll 単位でしかできないので {@code max.poll.records} を小さく固定し
     * 「数えた件数」と「コミットしたオフセット」がずれないようにする — そうしてこそラグの数字をそのまま信頼できる。
     */
    private int consumeAndCommit(int max) {
        int consumed = 0;
        Map<String, Object> overrides = Map.of(
                org.apache.kafka.clients.consumer.ConsumerConfig.MAX_POLL_RECORDS_CONFIG, 50);
        try (KafkaConsumer<String, String> consumer = brokers.consumer(GROUP, overrides)) {
            consumer.subscribe(List.of(TOPIC));
            int emptyPolls = 0;
            while (consumed < max && emptyPolls < 3) {
                ConsumerRecords<String, String> records = consumer.poll(Duration.ofSeconds(2));
                if (records.isEmpty()) {
                    emptyPolls++;
                    continue;
                }
                if (consumed + records.count() > max) {
                    break;   // 予算を超えるバッチには手を付けない(コミット単位が poll 単位なので)
                }
                emptyPolls = 0;
                for (ConsumerRecord<String, String> ignored : records) {
                    consumed++;
                }
                consumer.commitSync();
            }
        }
        return consumed;
    }
}
