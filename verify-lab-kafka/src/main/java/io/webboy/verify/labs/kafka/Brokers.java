package io.webboy.verify.labs.kafka;

import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.admin.AdminClientConfig;
import org.apache.kafka.clients.admin.NewTopic;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.apache.kafka.common.serialization.StringDeserializer;
import org.apache.kafka.common.serialization.StringSerializer;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import java.util.UUID;
import java.util.concurrent.TimeUnit;

/**
 * ケース間で共有するブローカー接続ツール。
 *
 * <p>ブローカーの可用性確認、トピックの作成・削除、デフォルト設定のプロデューサー・コンシューマー生成だけを担当する。
 * <b>検証対象となる設定</b>(冪等性、トランザクション、分離レベルなど)はここでは決めず
 * 各ケースが直接指定する — そうしてこそ何を検証しているかがケースの中で全部見える。
 */
@Component
public class Brokers {

    /** この JVM 実行を他の実行と区別するサフィックス — {@link #groupId(String)} 参照。 */
    private static final String RUN_SUFFIX = "-" + UUID.randomUUID().toString().substring(0, 8);

    private final String bootstrapServers;

    public Brokers(@Value("${verify.kafka.bootstrap-servers:localhost:${KAFKA_PORT:9092}}") String bootstrapServers) {
        this.bootstrapServers = bootstrapServers;
    }

    public String bootstrapServers() {
        return bootstrapServers;
    }

    /** ブローカーが生きているか短く確認する。いなければケースが INCONCLUSIVE を残して終える。 */
    public boolean available() {
        Map<String, Object> config = new HashMap<>();
        config.put(AdminClientConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrapServers);
        config.put(AdminClientConfig.REQUEST_TIMEOUT_MS_CONFIG, 3_000);
        config.put(AdminClientConfig.DEFAULT_API_TIMEOUT_MS_CONFIG, 5_000);
        try (Admin admin = Admin.create(config)) {
            admin.describeCluster().nodes().get(5, TimeUnit.SECONDS);
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    public String clusterDescription() {
        try (Admin admin = admin()) {
            var cluster = admin.describeCluster();
            return "nodeCount=" + cluster.nodes().get(5, TimeUnit.SECONDS).size()
                    + ", clusterId=" + cluster.clusterId().get(5, TimeUnit.SECONDS);
        } catch (Exception e) {
            return "(確認失敗: " + e.getClass().getSimpleName() + ")";
        }
    }

    public Admin admin() {
        Map<String, Object> config = new HashMap<>();
        config.put(AdminClientConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrapServers);
        // default.api.timeout.ms は request.timeout.ms より小さくできない — 両方を一緒に指定する
        config.put(AdminClientConfig.REQUEST_TIMEOUT_MS_CONFIG, 10_000);
        config.put(AdminClientConfig.DEFAULT_API_TIMEOUT_MS_CONFIG, 20_000);
        return Admin.create(config);
    }

    /** 以前の実行が残したトピックを消して新しく作る — ケースは常に同じ状態から出発しなければならない。 */
    public void recreateTopic(String topic, int partitions) throws Exception {
        try (Admin admin = admin()) {
            if (admin.listTopics().names().get(15, TimeUnit.SECONDS).contains(topic)) {
                admin.deleteTopics(List.of(topic)).all().get(30, TimeUnit.SECONDS);
                waitUntilGone(admin, topic);
            }
            admin.createTopics(List.of(new NewTopic(topic, partitions, (short) 1))).all().get(30, TimeUnit.SECONDS);
        }
    }

    public void deleteTopic(String topic) {
        try (Admin admin = admin()) {
            admin.deleteTopics(List.of(topic)).all().get(30, TimeUnit.SECONDS);
        } catch (Exception ignored) {
            // 後片付けの失敗は検証結果に影響しない
        }
    }

    private void waitUntilGone(Admin admin, String topic) throws Exception {
        for (int i = 0; i < 40; i++) {
            if (!admin.listTopics().names().get(10, TimeUnit.SECONDS).contains(topic)) {
                return;
            }
            Thread.sleep(250);
        }
    }

    public KafkaProducer<String, String> producer(Map<String, Object> overrides) {
        Properties props = new Properties();
        props.put(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrapServers);
        props.put(ProducerConfig.KEY_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        props.put(ProducerConfig.VALUE_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        props.putAll(overrides);
        return new KafkaProducer<>(props);
    }

    /**
     * ケースが使うグループ名に、この JVM 実行固有のサフィックスを付ける。
     *
     * <p>付けないと<b>同じブローカーを使う別の実行のコンシューマーと同じグループに混ざる。</b>
     * 実際にそうなって {@code KAFKA-05} が一度 REFUTED と誤判定されたことがある —
     * 先の実行がまだ生きている状態で次の実行が始まり、「コンシューマー 1台のときは全パーティションを
     * 単独で受け取る」段階で他人のコンシューマーがパーティションを 1つ持っていき、期待 2 / 実際 1 になった。
     * 回答が誤っていたのではなく観測環境が汚染されたのであるから、そもそも混ざらないようにする。
     *
     * <p>AdminClient で同じグループを照会するケース({@code KAFKA-02})は、このメソッドで実際の名前を得る必要がある。
     */
    public String groupId(String base) {
        return base + RUN_SUFFIX;
    }

    public KafkaConsumer<String, String> consumer(String groupId, Map<String, Object> overrides) {
        Properties props = new Properties();
        props.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrapServers);
        props.put(ConsumerConfig.GROUP_ID_CONFIG, groupId(groupId));
        props.put(ConsumerConfig.KEY_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        props.put(ConsumerConfig.VALUE_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        props.put(ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "earliest");
        props.put(ConsumerConfig.ENABLE_AUTO_COMMIT_CONFIG, "false");
        props.putAll(overrides);
        return new KafkaConsumer<>(props);
    }
}
