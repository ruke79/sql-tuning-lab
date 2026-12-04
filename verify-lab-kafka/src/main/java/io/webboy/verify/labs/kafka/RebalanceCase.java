package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.apache.kafka.clients.consumer.ConsumerRebalanceListener;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.common.TopicPartition;
import org.springframework.stereotype.Component;

import java.time.Duration;
import java.util.Collection;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.stream.Collectors;

/**
 * Q45 · Q110 — コンシューマーを増やせば本当にスループットが上がるのか。
 *
 * <p>パーティション 2個のトピックにコンシューマーを 1つずつ付けて<b>実際のパーティション再割り当て</b>を観測する。
 * コンシューマーがパーティション数を超えるとどうなるかも併せて見る — オートスケールの上限はここで決まる。
 */
@Component
public class RebalanceCase extends VerificationCase {

    private static final String TOPIC = "verify-rebalance";
    private static final int PARTITIONS = 2;
    private static final String GROUP = "verify-rebalance-group";

    private final Brokers brokers;

    public RebalanceCase(Brokers brokers) {
        this.brokers = brokers;
    }

    @Override
    public String id() {
        return "KAFKA-05";
    }

    @Override
    public String category() {
        return "kafka";
    }

    @Override
    public String question() {
        return "コンシューマーを増やせばその分スループットは上がりますか？オートスケールはどこまで有効ですか？";
    }

    @Override
    public String claim() {
        return "1つのパーティションはグループ内で 1つのコンシューマーにだけ割り当てられる。コンシューマーを増やすとパーティションが再分配されるが、パーティション数を超えるコンシューマーは何のパーティションも受け取れず遊ぶ — オートスケールの上限はパーティション数であり、参加・離脱のたびにリバランスで処理が一時停止する";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // リバランス完了のタイミングはブローカー次第
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        if (!brokers.available()) {
            KafkaAvailability.markUnavailable(evidence, brokers);
            return;
        }
        brokers.recreateTopic(TOPIC, PARTITIONS);

        List<String> revoked = new CopyOnWriteArrayList<>();

        try (KafkaConsumer<String, String> first = brokers.consumer(GROUP, Map.of());
             KafkaConsumer<String, String> second = brokers.consumer(GROUP, Map.of());
             KafkaConsumer<String, String> third = brokers.consumer(GROUP, Map.of())) {

            first.subscribe(List.of(TOPIC), listener(revoked, "consumer-1"));
            settle(List.of(first));
            Set<TopicPartition> aloneAssignment = Set.copyOf(first.assignment());

            // 2台目のコンシューマー参加 → リバランス。
            // リバランスはグループメンバーが「全員」poll で再参加して初めて終わるので、交互に poll する必要がある —
            // 片方だけ回すと、もう片方の割り当てが古いまま見える。
            second.subscribe(List.of(TOPIC));
            settle(List.of(first, second));
            Set<TopicPartition> firstAfterJoin = Set.copyOf(first.assignment());
            Set<TopicPartition> secondAssignment = Set.copyOf(second.assignment());

            // 3台目のコンシューマー参加 → パーティションが足りない
            third.subscribe(List.of(TOPIC));
            settle(List.of(first, second, third));
            Set<TopicPartition> thirdAssignment = Set.copyOf(third.assignment());

            evidence.fact("パーティション数", PARTITIONS);
            evidence.fact("コンシューマー 1台のときの割り当て", describe(aloneAssignment));
            evidence.fact("2台になった後の consumer-1 の割り当て", describe(firstAfterJoin));
            evidence.fact("2台になった後の consumer-2 の割り当て", describe(secondAssignment));
            evidence.fact("3台目 consumer-3 の割り当て", describe(thirdAssignment));
            evidence.fact("リバランスで回収されたパーティションの記録", revoked.isEmpty() ? "(なし)" : String.join(", ", revoked));

            evidence.expectEquals("コンシューマーが 1台なら全パーティションを単独で受け取る", PARTITIONS, aloneAssignment.size());
            evidence.expect("コンシューマーが増えるとパーティションが分割される",
                    firstAfterJoin.size() + secondAssignment.size() == PARTITIONS
                            && !secondAssignment.isEmpty());
            evidence.expectEquals("パーティション数を超えるコンシューマーは何も受け取れない", 0, thirdAssignment.size());
            evidence.expectFlaky("リバランスの過程で既存コンシューマーのパーティションが一度回収される", !revoked.isEmpty());
        }

        brokers.deleteTopic(TOPIC);

        evidence.note("パーティション数が処理並列性の上限である。コンシューマーだけを増やすオートスケールはパーティション数で止まるので、スケール計画はパーティション設計と併せて立てる必要がある(KAFKA-02 のラグ指標と対)。");
        evidence.note("リバランス中は該当パーティションの処理が止まる(stop-the-world)。デプロイでコンシューマーが順次再起動されるとその都度リバランスが起きるので、頻繁なデプロイと短い session.timeout.ms の組み合わせは処理停止を頻発させる。");
        evidence.note("Kafka 2.4+ の協調的リバランス(CooperativeStickyAssignor)を使うと、全パーティションを回収して再分配せず必要なものだけを移す — デフォルト戦略(RangeAssignor)より停止時間が短い。");
        evidence.note("パーティションを多めに取ればスケールの余地が生まれるが、パーティションごとにファイルハンドル・メモリ・リーダー選出のコストがかかり、後から減らすことはできない。");
    }

    private ConsumerRebalanceListener listener(List<String> revoked, String name) {
        return new ConsumerRebalanceListener() {
            @Override
            public void onPartitionsRevoked(Collection<TopicPartition> partitions) {
                if (!partitions.isEmpty()) {
                    revoked.add(name + ": " + describe(Set.copyOf(partitions)));
                }
            }

            @Override
            public void onPartitionsAssigned(Collection<TopicPartition> partitions) {
                // 観測のみ
            }
        };
    }

    /** グループ全員を交互に poll して、リバランスが終わり割り当てが安定するまで待つ。 */
    private void settle(List<KafkaConsumer<String, String>> consumers) {
        int stableRounds = 0;
        String previous = "";
        for (int round = 0; round < 30 && stableRounds < 3; round++) {
            StringBuilder snapshot = new StringBuilder();
            for (KafkaConsumer<String, String> consumer : consumers) {
                consumer.poll(Duration.ofMillis(300));
                snapshot.append(describe(Set.copyOf(consumer.assignment()))).append(" / ");
            }
            String current = snapshot.toString();
            stableRounds = current.equals(previous) ? stableRounds + 1 : 0;
            previous = current;
        }
    }

    private static String describe(Set<TopicPartition> partitions) {
        if (partitions.isEmpty()) {
            return "(なし — 遊んでいる)";
        }
        return partitions.stream()
                .map(p -> "p" + p.partition())
                .sorted()
                .collect(Collectors.joining(", "));
    }
}
