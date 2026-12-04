package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.ConsumerRecords;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.springframework.stereotype.Component;

import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/**
 * Q43 — 失敗したメッセージを同じパーティションでリトライすると、後ろが全部詰まる。
 *
 * <p>{@code MSA-04} はこの現象をインメモリキューで模擬する。ここでは実際のパーティション 1つに
 * 毒入りメッセージを入れ、2つの戦略の結果を比較する。
 */
@Component
public class HeadOfLineBlockingCase extends VerificationCase {

    private static final String MAIN = "verify-hol-main";
    private static final String RETRY = "verify-hol-retry";
    private static final int MESSAGES = 5;
    private static final int POISON_INDEX = 1;
    private static final int RETRY_ATTEMPTS = 3;
    private static final long RETRY_BACKOFF_MILLIS = 300L;

    private final Brokers brokers;

    public HeadOfLineBlockingCase(Brokers brokers) {
        this.brokers = brokers;
    }

    @Override
    public String id() {
        return "KAFKA-03";
    }

    @Override
    public String category() {
        return "kafka";
    }

    @Override
    public String question() {
        return "Kafka コンシューマーで処理に失敗したメッセージはどう再処理しますか？";
    }

    @Override
    public String claim() {
        return "同じパーティションでリトライを繰り返すと、その後ろのメッセージが全部待たされる(head-of-line blocking)。リトライ専用トピックに移せば後ろのメッセージは詰まらないが、そのメッセージだけは元の順序を失う — 順序と可用性のどちらかを選ぶ問題である";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // ブローカー往復時間が混ざるので、時間比較は環境依存
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        if (!brokers.available()) {
            KafkaAvailability.markUnavailable(evidence, brokers);
            return;
        }

        Outcome inPartition = run(false);
        Outcome retryTopic = run(true);

        evidence.fact("メッセージ数 / 毒入りメッセージの位置", MESSAGES + " / index " + POISON_INDEX);
        evidence.fact("リトライ回数 × バックオフ", RETRY_ATTEMPTS + " × " + RETRY_BACKOFF_MILLIS + "ms");
        evidence.fact("[パーティション内リトライ] 処理順序", String.join(" → ", inPartition.processedOrder));
        evidence.fact("[パーティション内リトライ] 最後のメッセージまでにかかった時間(ms)", inPartition.lastMessageMillis);
        evidence.fact("[リトライトピック] 処理順序", String.join(" → ", retryTopic.processedOrder));
        evidence.fact("[リトライトピック] 最後のメッセージまでにかかった時間(ms)", retryTopic.lastMessageMillis);

        evidence.expect("どちらの戦略も最終的には全件を処理する",
                inPartition.processedOrder.size() == MESSAGES && retryTopic.processedOrder.size() == MESSAGES);
        evidence.expect("パーティション内リトライでは、後ろのメッセージが毒入りメッセージのリトライが終わるまで待たされる",
                inPartition.lastMessageMillis >= RETRY_ATTEMPTS * RETRY_BACKOFF_MILLIS);
        evidence.expect("リトライトピック戦略では毒入りメッセージが最後尾に回され、順序が崩れる",
                retryTopic.processedOrder.indexOf("msg-" + POISON_INDEX) > POISON_INDEX);
        evidence.expectFlaky("リトライトピック側の方が後ろのメッセージを速く処理する",
                retryTopic.lastMessageMillis < inPartition.lastMessageMillis);

        brokers.deleteTopic(MAIN);
        brokers.deleteTopic(RETRY);

        evidence.note("パーティション内リトライは順序を守る代わりに可用性を捨て、リトライトピックは可用性を守る代わりにそのメッセージの順序を捨てる。「どちらが正しいか」ではなく「このドメインで順序が本当に必要か」をまず問うべき理由である。");
        evidence.note("リトライが無限だとパーティションは永遠に止まる。試行回数の上限と DLQ は選択ではなく必須である。");
        evidence.note("コンシューマーが max.poll.interval.ms 以内に poll() へ戻れないと、ブローカーは死んだとみなしてリバランスを始める — リトライ待ちを poll ループ内の sleep で済ませるとこの上限に引っかかる。");
        evidence.note("リトライトピックは通常、遅延段階ごとに複数(5s・1m・10m)置き、最後に DLQ へ送る。順序が必要なメッセージはそもそもこの経路に入れてはならない。");
    }

    private Outcome run(boolean useRetryTopic) throws Exception {
        brokers.recreateTopic(MAIN, 1);
        if (useRetryTopic) {
            brokers.recreateTopic(RETRY, 1);
        }

        try (KafkaProducer<String, String> producer = brokers.producer(Map.of())) {
            for (int i = 0; i < MESSAGES; i++) {
                producer.send(new ProducerRecord<>(MAIN, "key", "msg-" + i)).get();
            }
        }

        List<String> processed = new ArrayList<>();
        long began = System.nanoTime();
        long lastMessageMillis = -1;

        String group = "verify-hol-" + (useRetryTopic ? "retry" : "inline");
        try (KafkaConsumer<String, String> consumer = brokers.consumer(group, Map.of());
             KafkaProducer<String, String> forwarder = brokers.producer(Map.of())) {
            consumer.subscribe(List.of(MAIN));

            int emptyPolls = 0;
            while (processed.size() < (useRetryTopic ? MESSAGES - 1 : MESSAGES) && emptyPolls < 5) {
                ConsumerRecords<String, String> records = consumer.poll(Duration.ofSeconds(2));
                if (records.isEmpty()) {
                    emptyPolls++;
                    continue;
                }
                emptyPolls = 0;
                for (ConsumerRecord<String, String> record : records) {
                    boolean poison = record.value().equals("msg-" + POISON_INDEX);
                    if (poison && useRetryTopic) {
                        // 戦略 B: 即座にリトライトピックへ渡し、パーティションは流し続ける
                        forwarder.send(new ProducerRecord<>(RETRY, record.key(), record.value())).get();
                        continue;
                    }
                    if (poison) {
                        // 戦略 A: 同じパーティションで抱えたままリトライする — 後ろのメッセージはその間待機
                        for (int attempt = 0; attempt < RETRY_ATTEMPTS; attempt++) {
                            Thread.sleep(RETRY_BACKOFF_MILLIS);
                        }
                    }
                    processed.add(record.value());
                    if (record.value().equals("msg-" + (MESSAGES - 1))) {
                        lastMessageMillis = (System.nanoTime() - began) / 1_000_000L;
                    }
                }
                consumer.commitSync();
            }
        }

        if (useRetryTopic) {
            // リトライトピックのコンシューマーはバックオフ後に別途処理する — そのため順序が最後尾に回される
            Thread.sleep(RETRY_ATTEMPTS * RETRY_BACKOFF_MILLIS);
            try (KafkaConsumer<String, String> retryConsumer = brokers.consumer("verify-hol-retry-consumer", Map.of())) {
                retryConsumer.subscribe(List.of(RETRY));
                int emptyPolls = 0;
                while (processed.size() < MESSAGES && emptyPolls < 5) {
                    ConsumerRecords<String, String> records = retryConsumer.poll(Duration.ofSeconds(2));
                    if (records.isEmpty()) {
                        emptyPolls++;
                        continue;
                    }
                    emptyPolls = 0;
                    for (ConsumerRecord<String, String> record : records) {
                        processed.add(record.value());
                    }
                    retryConsumer.commitSync();
                }
            }
        }

        return new Outcome(processed, lastMessageMillis);
    }

    private record Outcome(List<String> processedOrder, long lastMessageMillis) {}
}
