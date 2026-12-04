package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.admin.OffsetSpec;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.common.TopicPartition;
import org.springframework.stereotype.Component;

import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;

/**
 * Q123 · Q156 — 順序保証のためにキーを決めると、負荷が一方に偏る。
 *
 * <p>{@code KAFKA-01} が「同じキーは同じパーティション」を確認したなら、ここではその代償を測る。
 * 大口顧客 1社がトラフィックの大半を占めると、その顧客のパーティションだけが滞留し、残りは遊ぶ。
 * 解決策である<b>ソルト付与</b>は負荷を分散させるが<b>その顧客内の順序を失う</b> — タダではない。
 */
@Component
public class HotPartitionCase extends VerificationCase {

    private static final String SKEWED = "verify-hot-skewed";
    private static final String SALTED = "verify-hot-salted";
    private static final int PARTITIONS = 4;
    private static final int MESSAGES = 400;
    private static final int SALT_BUCKETS = 4;

    private final Brokers brokers;

    public HotPartitionCase(Brokers brokers) {
        this.brokers = brokers;
    }

    @Override
    public String id() {
        return "KAFKA-06";
    }

    @Override
    public String category() {
        return "kafka";
    }

    @Override
    public String question() {
        return "パーティションキーを顧客 ID にしたら、特定の顧客のせいで 1つのパーティションだけが滞留します。どうしますか？";
    }

    @Override
    public String claim() {
        return "キーが偏ると 1つのパーティションにだけメッセージが溜まり、コンシューマーを増やしてもそのパーティションは 1台が処理する。キーにソルトを付ければ均等に分散されるが、同じ顧客のメッセージが複数のパーティションに散らばり順序保証を失う — 順序と分散のどちらかを選ぶ問題である";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        if (!brokers.available()) {
            KafkaAvailability.markUnavailable(evidence, brokers);
            return;
        }
        brokers.recreateTopic(SKEWED, PARTITIONS);
        brokers.recreateTopic(SALTED, PARTITIONS);

        // トラフィックの 90% が大口顧客 1社から来る
        try (KafkaProducer<String, String> producer = brokers.producer(Map.of())) {
            for (int i = 0; i < MESSAGES; i++) {
                String customer = (i % 10 == 0) ? "small-" + i : "big-customer";
                producer.send(new ProducerRecord<>(SKEWED, customer, "event-" + i));
                producer.send(new ProducerRecord<>(SALTED, salted(customer), "event-" + i));
            }
            producer.flush();
        }

        Map<Integer, Long> skewed = endOffsets(SKEWED);
        Map<Integer, Long> salted = endOffsets(SALTED);

        long skewedMax = skewed.values().stream().mapToLong(Long::longValue).max().orElse(0);
        long skewedMin = skewed.values().stream().mapToLong(Long::longValue).min().orElse(0);
        long saltedMax = salted.values().stream().mapToLong(Long::longValue).max().orElse(0);
        long saltedMin = salted.values().stream().mapToLong(Long::longValue).min().orElse(0);
        int saltedPartitionsForBigCustomer = partitionsUsedByBigCustomer();

        evidence.fact("パーティション数 / メッセージ数", PARTITIONS + " / " + MESSAGES);
        evidence.fact("トラフィック構成", "90% が big-customer 1社");
        evidence.fact("[キー=顧客ID] パーティション別メッセージ数", skewed.toString());
        evidence.fact("[キー=顧客ID] 最多パーティション / 最少パーティション", skewedMax + " / " + skewedMin);
        evidence.fact("[キー=顧客ID+ソルト] パーティション別メッセージ数", salted.toString());
        evidence.fact("[キー=顧客ID+ソルト] 最多パーティション / 最少パーティション", saltedMax + " / " + saltedMin);
        evidence.fact("ソルト適用時に big-customer が散らばったパーティション数", saltedPartitionsForBigCustomer);

        evidence.expect("キーが偏ると 1つのパーティションが圧倒的に多く受け取る", skewedMax > MESSAGES * 0.8);
        evidence.expect("残りのパーティションは遊んでいるかほぼ空である", skewedMin < MESSAGES * 0.1);
        evidence.expect("ソルトを付けるとパーティション間の偏りが大きく減る",
                (saltedMax - saltedMin) < (skewedMax - skewedMin));
        evidence.expect("その代わり同じ顧客のメッセージが複数のパーティションに散らばり順序保証を失う",
                saltedPartitionsForBigCustomer > 1);

        brokers.deleteTopic(SKEWED);
        brokers.deleteTopic(SALTED);

        evidence.note("コンシューマーを増やしてもホットパーティションは解決しない — 1つのパーティションはグループ内で 1つのコンシューマーしか読まないからである(KAFKA-05)。パーティションの偏りはスケールアウトでは解けない種類のボトルネックである。");
        evidence.note("ソルトを付ける前に「順序は本当に顧客単位で必要か」をまず問う。「顧客+注文」のようにより細かい単位でも要件を満たせるなら、順序を守りながら自然に分散される。");
        evidence.note("それでも大口顧客 1社がパーティションの処理能力を超えるなら、その顧客だけ専用トピックに分離する選択肢がある — バルクヘッド(RES-09)のメッセージング版である。");
        evidence.note("この問題は DB-05 の UUID PK の話と根が同じである。「キーの分布が物理配置を決め、それが性能を左右する」という原理が、インデックスではページ分割として、Kafka ではホットパーティションとして現れる。");
    }

    private String salted(String customer) {
        return customer + "#" + ThreadLocalRandom.current().nextInt(SALT_BUCKETS);
    }

    /** ソルトのバケットが実際に互いに異なるパーティションに配置されるか確認する。 */
    private int partitionsUsedByBigCustomer() throws Exception {
        try (Admin admin = brokers.admin()) {
            var description = admin.describeTopics(List.of(SALTED)).allTopicNames().get(15, TimeUnit.SECONDS);
            int partitionCount = description.get(SALTED).partitions().size();
            java.util.Set<Integer> used = new java.util.HashSet<>();
            for (int bucket = 0; bucket < SALT_BUCKETS; bucket++) {
                String key = "big-customer#" + bucket;
                used.add(Math.abs(murmurLike(key)) % partitionCount);
            }
            return used.size();
        }
    }

    /** パーティショナーをそのまま模倣せず、「異なるキーが散らばる」ことだけを見る。 */
    private int murmurLike(String key) {
        return org.apache.kafka.common.utils.Utils.murmur2(key.getBytes());
    }

    private Map<Integer, Long> endOffsets(String topic) throws Exception {
        try (Admin admin = brokers.admin()) {
            var description = admin.describeTopics(List.of(topic)).allTopicNames().get(15, TimeUnit.SECONDS);
            Map<TopicPartition, OffsetSpec> request = new HashMap<>();
            description.get(topic).partitions()
                    .forEach(p -> request.put(new TopicPartition(topic, p.partition()), OffsetSpec.latest()));

            var offsets = admin.listOffsets(request).all().get(15, TimeUnit.SECONDS);
            Map<Integer, Long> result = new LinkedHashMap<>();
            offsets.forEach((partition, info) -> result.put(partition.partition(), info.offset()));
            return new java.util.TreeMap<>(result);
        }
    }
}
