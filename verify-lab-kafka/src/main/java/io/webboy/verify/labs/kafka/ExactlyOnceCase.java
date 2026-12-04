package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.ConsumerRecords;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.springframework.stereotype.Component;

import java.time.Duration;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Q100 — 「Exactly-Once」が実際に何を保証するのか。
 *
 * <p>2つのことをブローカーに直接問い合わせて確認する。
 * <ul>
 *   <li>{@code enable.idempotence} は Kafka 3.0 から<b>デフォルト true</b> である — プロデューサーのリトライによる
 *       重複保存はデフォルト設定ですでに防がれている({@code docs/04} の補強提案項目)</li>
 *   <li>トランザクションを abort すると {@code read_committed} コンシューマーはそのメッセージを<b>見られない</b> —
 *       ただし {@code read_uncommitted}(デフォルト値!) のコンシューマーにはそのまま見える</li>
 * </ul>
 */
@Component
public class ExactlyOnceCase extends VerificationCase {

    private static final String TOPIC = "verify-eos";

    private final Brokers brokers;

    public ExactlyOnceCase(Brokers brokers) {
        this.brokers = brokers;
    }

    @Override
    public String id() {
        return "KAFKA-04";
    }

    @Override
    public String category() {
        return "kafka";
    }

    @Override
    public String question() {
        return "Kafka の Exactly-Once は何を保証しますか？アプリケーションは他に何をすべきですか？";
    }

    @Override
    public String claim() {
        return "プロデューサーの冪等性は Kafka 3.0 からデフォルトで有効であり、トランザクションは abort されたメッセージを read_committed コンシューマーから隠す。ただしコンシューマーのデフォルト分離レベルは read_uncommitted なので、設定しなければ取り消されたメッセージまで読む — Exactly-Once は有効にして初めて得られ、外部システムへの副作用まではカバーしない";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        if (!brokers.available()) {
            KafkaAvailability.markUnavailable(evidence, brokers);
            return;
        }
        brokers.recreateTopic(TOPIC, 1);

        boolean idempotenceDefault = defaultIdempotence();
        evidence.fact("enable.idempotence のデフォルト値", idempotenceDefault);
        evidence.fact("acks のデフォルト値", defaultString(ProducerConfig.ACKS_CONFIG));
        evidence.fact("isolation.level のデフォルト値(コンシューマー)", defaultConsumerIsolation());

        // コミットしたトランザクション 1件 + 取り消したトランザクション 1件
        Map<String, Object> tx = new HashMap<>();
        tx.put(ProducerConfig.TRANSACTIONAL_ID_CONFIG, "verify-eos-tx");
        tx.put(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG, true);
        try (KafkaProducer<String, String> producer = brokers.producer(tx)) {
            producer.initTransactions();

            producer.beginTransaction();
            producer.send(new ProducerRecord<>(TOPIC, "k", "committed-1"));
            producer.commitTransaction();

            producer.beginTransaction();
            producer.send(new ProducerRecord<>(TOPIC, "k", "aborted-1"));
            producer.send(new ProducerRecord<>(TOPIC, "k", "aborted-2"));
            // flush() でブローカーまで送ってから abort して初めて「ログには残り、マーカーで取り消された」状態になる。
            // flush せずに abort すると、まだバッファにあったバッチがそのまま捨てられ、ログに何も残らない。
            producer.flush();
            producer.abortTransaction();
        }

        List<String> readCommitted = consume("read_committed");
        List<String> readUncommitted = consume("read_uncommitted");

        evidence.fact("read_committed コンシューマーが見たメッセージ", readCommitted.toString());
        evidence.fact("read_uncommitted コンシューマーが見たメッセージ", readUncommitted.toString());

        evidence.expect("Kafka 3.0+ のプロデューサー冪等性はデフォルトで有効である", idempotenceDefault);
        evidence.expect("read_committed コンシューマーはコミットされたメッセージだけを見る",
                readCommitted.contains("committed-1") && !readCommitted.contains("aborted-1"));
        evidence.expect("デフォルト値の read_uncommitted では取り消されたメッセージまで見える",
                readUncommitted.contains("aborted-1"));

        brokers.deleteTopic(TOPIC);

        evidence.note("プロデューサーの冪等性が防ぐのは「ブローカーへのリトライによる重複保存」だけである。アプリケーションが同じメッセージを 2回 send すれば、それは互いに別のメッセージなのでそのまま 2件になる — 業務レベルの重複は冪等キーで防ぐ必要がある(DB-12)。");
        evidence.note("Exactly-Once は Kafka 内で閉じた read-process-write にのみ成立する。処理中に外部 API を呼んだり別の DB に書いたりすると、その副作用はトランザクションの外なので依然として重複しうる。");
        evidence.note("このケースを作る際にはまった罠: flush() せずに abortTransaction() を呼ぶと、まだ送信されていないバッチがそのまま破棄され、ログに何も残らない。「取り消されたメッセージがログに残る」ことを観測するには、ブローカーに到達させてから abort する必要がある。");
        evidence.note("コンシューマーの isolation.level のデフォルト値が read_uncommitted である点が実務の罠である。プロデューサーだけをトランザクションに切り替えてコンシューマー設定を忘れると、「取り消したメッセージが処理される」状態になる。");
        evidence.note("トランザクションはタダではない — トランザクションコーディネーターとの往復とコミットマーカーのためにスループットが落ちる。本当に必要なパイプラインでだけ有効にする。");
    }

    private boolean defaultIdempotence() {
        return Boolean.parseBoolean(defaultString(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG));
    }

    /** プロデューサーのデフォルト設定値を、ブローカーではなくクライアントの設定定義からそのまま読む。 */
    private String defaultString(String key) {
        Map<String, Object> minimal = new HashMap<>();
        minimal.put(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, brokers.bootstrapServers());
        minimal.put(ProducerConfig.KEY_SERIALIZER_CLASS_CONFIG,
                "org.apache.kafka.common.serialization.StringSerializer");
        minimal.put(ProducerConfig.VALUE_SERIALIZER_CLASS_CONFIG,
                "org.apache.kafka.common.serialization.StringSerializer");
        return String.valueOf(new ProducerConfig(minimal).values().get(key));
    }

    private String defaultConsumerIsolation() {
        Map<String, Object> minimal = new HashMap<>();
        minimal.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, brokers.bootstrapServers());
        minimal.put(ConsumerConfig.KEY_DESERIALIZER_CLASS_CONFIG,
                "org.apache.kafka.common.serialization.StringDeserializer");
        minimal.put(ConsumerConfig.VALUE_DESERIALIZER_CLASS_CONFIG,
                "org.apache.kafka.common.serialization.StringDeserializer");
        return String.valueOf(new ConsumerConfig(minimal).values().get(ConsumerConfig.ISOLATION_LEVEL_CONFIG));
    }

    private List<String> consume(String isolationLevel) {
        List<String> values = new java.util.ArrayList<>();
        Map<String, Object> overrides = Map.of(ConsumerConfig.ISOLATION_LEVEL_CONFIG, isolationLevel);
        try (KafkaConsumer<String, String> consumer = brokers.consumer("verify-eos-" + isolationLevel, overrides)) {
            consumer.subscribe(List.of(TOPIC));
            int emptyPolls = 0;
            while (emptyPolls < 3) {
                ConsumerRecords<String, String> records = consumer.poll(Duration.ofSeconds(2));
                if (records.isEmpty()) {
                    emptyPolls++;
                    continue;
                }
                emptyPolls = 0;
                for (ConsumerRecord<String, String> record : records) {
                    values.add(record.value());
                }
            }
        }
        return values;
    }
}
