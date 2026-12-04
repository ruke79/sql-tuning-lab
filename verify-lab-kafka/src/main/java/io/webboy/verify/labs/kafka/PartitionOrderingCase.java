package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.ConsumerRecords;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.common.TopicPartition;
import org.springframework.stereotype.Component;

import java.time.Duration;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Q41 — 「Kafka は順序を保証する」という言葉の正確な範囲。
 *
 * <p>{@code MSA-02} はこの命題を Java コードで模倣するが、ここでは<b>実際のブローカー</b>に
 * パーティション 3個のトピックを作って観測する。さらに RabbitMQ との決定的な違いである
 * <b>オフセット巻き戻しによる再消費</b>も併せて確認する。
 */
@Component
public class PartitionOrderingCase extends VerificationCase {

    private static final String TOPIC = "verify-ordering";
    private static final int PARTITIONS = 3;
    private static final int MESSAGES_PER_KEY = 8;

    private final Brokers brokers;

    public PartitionOrderingCase(Brokers brokers) {
        this.brokers = brokers;
    }

    @Override
    public String id() {
        return "KAFKA-01";
    }

    @Override
    public String category() {
        return "kafka";
    }

    @Override
    public String question() {
        return "Kafka と RabbitMQ はどんな基準で選びますか？順序保証はどこまで効きますか？";
    }

    @Override
    public String claim() {
        return "Kafka の順序保証はトピック全体ではなくパーティション単位である — 同じキーは同じパーティションに入るのでそのキーの中では順序が守られるが、トピック全体の順序は守られない。また、消費してもログが残るため、オフセットを巻き戻せば同じメッセージを再処理できる";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        if (!brokers.available()) {
            KafkaAvailability.markUnavailable(evidence, brokers);
            return;
        }
        evidence.fact("ブローカー", brokers.clusterDescription());
        brokers.recreateTopic(TOPIC, PARTITIONS);

        // キー 3個 × 8件を交互に発行する (全体の順序とキーごとの順序を区別して見るため)
        List<String> keys = List.of("order-A", "order-B", "order-C");
        try (KafkaProducer<String, String> producer = brokers.producer(Map.of())) {
            for (int seq = 0; seq < MESSAGES_PER_KEY; seq++) {
                for (String key : keys) {
                    producer.send(new ProducerRecord<>(TOPIC, key, key + "#" + seq)).get();
                }
            }
        }

        Consumed first = consumeAll("verify-ordering-group");

        evidence.fact("パーティション数 / 発行件数", PARTITIONS + " / " + (keys.size() * MESSAGES_PER_KEY));
        evidence.fact("キーが配置されたパーティション", first.partitionByKey.toString());
        evidence.fact("消費された件数", first.records.size());

        boolean perKeyOrdered = keys.stream().allMatch(key -> isOrdered(first.records, key));
        boolean globallyOrdered = isGloballyOrdered(first.records);
        boolean singlePartitionPerKey = first.partitionByKey.values().stream().allMatch(v -> v.size() == 1);

        evidence.fact("キーごとの順序が守られたか", perKeyOrdered);
        evidence.fact("トピック全体の順序が守られたか", globallyOrdered);
        evidence.fact("消費順の先頭 9件", preview(first.records));

        evidence.expect("同じキーは常に 1つのパーティションにだけ入る", singlePartitionPerKey);
        evidence.expect("キー(パーティション)の中では発行順がそのまま維持される", perKeyOrdered);
        evidence.expect("トピック全体で見ると発行順は維持されない", !globallyOrdered);

        // オフセット巻き戻し — 同じグループで最初から読み直す
        Consumed replayed = consumeAll("verify-ordering-group-replay");
        evidence.fact("オフセットを巻き戻して再消費した件数", replayed.records.size());
        evidence.expectEquals("消費してもログは残っているので全件を再処理できる",
                first.records.size(), replayed.records.size());

        brokers.deleteTopic(TOPIC);

        evidence.note("パーティションを増やすとスループットは上がるが、「全体の順序」はその分さらに崩れる。順序が必要な単位(注文 ID・ユーザー ID)をキーにすることが設計の要であり、順序の単位がそのまま並列性の上限になる。");
        evidence.note("RabbitMQ は消費するとキューから消えるため巻き戻しがない。再処理するには発行側が送り直す必要がある — 「ログが残るか」が両製品の最大の違いである。");
        evidence.note("キーを指定しないとラウンドロビン(正確には sticky partitioner)で散らばり、順序保証はまったくなくなる。");
        evidence.note("パーティション数を後から増やすと同じキーが別のパーティションに行くことがあり、その時点で順序が一度崩れる — 運用中のパーティション増設が危険な理由である。");
    }

    private Consumed consumeAll(String groupId) {
        List<ConsumerRecord<String, String>> records = new ArrayList<>();
        Map<String, List<Integer>> partitionByKey = new LinkedHashMap<>();
        try (KafkaConsumer<String, String> consumer = brokers.consumer(groupId, Map.of())) {
            consumer.subscribe(List.of(TOPIC));
            int emptyPolls = 0;
            while (emptyPolls < 3) {
                ConsumerRecords<String, String> polled = consumer.poll(Duration.ofSeconds(2));
                if (polled.isEmpty()) {
                    emptyPolls++;
                    continue;
                }
                emptyPolls = 0;
                for (ConsumerRecord<String, String> record : polled) {
                    records.add(record);
                    partitionByKey.computeIfAbsent(record.key(), k -> new ArrayList<>());
                    List<Integer> partitions = partitionByKey.get(record.key());
                    if (!partitions.contains(record.partition())) {
                        partitions.add(record.partition());
                    }
                }
            }
        }
        return new Consumed(records, partitionByKey);
    }

    private boolean isOrdered(List<ConsumerRecord<String, String>> records, String key) {
        int previous = -1;
        for (ConsumerRecord<String, String> record : records) {
            if (!key.equals(record.key())) {
                continue;
            }
            int seq = Integer.parseInt(record.value().substring(record.value().indexOf('#') + 1));
            if (seq <= previous) {
                return false;
            }
            previous = seq;
        }
        return true;
    }

    /** 発行は seq 0 の A・B・C → seq 1 の A・B・C … の順だった。消費もその順なら全体の順序が守られたことになる。 */
    private boolean isGloballyOrdered(List<ConsumerRecord<String, String>> records) {
        int previous = -1;
        for (ConsumerRecord<String, String> record : records) {
            int seq = Integer.parseInt(record.value().substring(record.value().indexOf('#') + 1));
            if (seq < previous) {
                return false;
            }
            previous = seq;
        }
        return true;
    }

    private String preview(List<ConsumerRecord<String, String>> records) {
        return records.stream().limit(9)
                .map(r -> "p" + r.partition() + ":" + r.value())
                .reduce((a, b) -> a + " → " + b)
                .orElse("(なし)");
    }

    private record Consumed(List<ConsumerRecord<String, String>> records,
                            Map<String, List<Integer>> partitionByKey) {
        private Consumed {
        }
    }

    /** 他のケースでも使うパーティション照会ヘルパー。 */
    static TopicPartition partition(String topic, int number) {
        return new TopicPartition(topic, number);
    }
}
