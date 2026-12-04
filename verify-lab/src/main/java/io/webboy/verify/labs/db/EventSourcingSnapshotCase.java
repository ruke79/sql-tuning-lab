package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/**
 * Q125 — イベントソーシングで「現在の状態を知る」ことのコスト。
 *
 * <p>集約の現在の状態を知るには、理論上その集約のすべてのイベントを最初から再生しなければならない。
 * イベントが積もるほど再生コストは<b>線形に</b>増え、スナップショットはその線を断ち切る。
 */
@Component
public class EventSourcingSnapshotCase extends VerificationCase {

    private static final int EVENTS = 20_000;
    private static final int SNAPSHOT_EVERY = 1_000;

    private final JdbcTemplate jdbc;

    public EventSourcingSnapshotCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-22";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "イベントソーシングと CQRS を導入するときの注意点は何ですか?";
    }

    @Override
    public String claim() {
        return "イベントソーシングは現在の状態を得るためにイベントをすべて再生しなければならないので、イベントが積もるほど取得コストが線形に増える。スナップショットを定期的に残せば、それ以降のイベントだけを再生すればよいので、コストが一定に保たれる";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // 時間測定が混ざる
    }

    @Override
    protected void verify(Evidence evidence) {
        jdbc.execute("DROP TABLE IF EXISTS es_events");
        jdbc.execute("DROP TABLE IF EXISTS es_snapshots");
        jdbc.execute("CREATE TABLE es_events (seq bigserial PRIMARY KEY, aggregate_id int, delta int)");
        jdbc.execute("CREATE TABLE es_snapshots (aggregate_id int, up_to_seq bigint, state int)");
        jdbc.update("INSERT INTO es_events (aggregate_id, delta) SELECT 1, 1 FROM generate_series(1, " + EVENTS + ")");
        jdbc.execute("CREATE INDEX idx_es_events ON es_events (aggregate_id, seq)");
        jdbc.execute("ANALYZE es_events");

        long fullReplayed = countReplayed(0);
        long fullMicros = timed(() -> replay(0));
        int fullState = replay(0);

        // スナップショット: 最後のスナップショット地点までの状態をあらかじめ計算しておく
        long snapshotSeq = jdbc.queryForObject(
                "SELECT max(seq) FROM (SELECT seq FROM es_events WHERE aggregate_id = 1 ORDER BY seq "
                        + "LIMIT " + (EVENTS - SNAPSHOT_EVERY) + ") s", Long.class);
        jdbc.update("INSERT INTO es_snapshots VALUES (1, ?, ?)", snapshotSeq, replayUpTo(snapshotSeq));

        long deltaReplayed = countReplayed(snapshotSeq);
        long snapshotMicros = timed(() -> replayFromSnapshot());
        int snapshotState = replayFromSnapshot();

        evidence.fact("イベント数 / スナップショット周期", EVENTS + " / " + SNAPSHOT_EVERY);
        evidence.fact("[全量再生] 読んだイベント数", fullReplayed);
        evidence.fact("[全量再生] 所要時間(us)", fullMicros);
        evidence.fact("[全量再生] 復元した状態", fullState);
        evidence.fact("[スナップショット + 差分] 読んだイベント数", deltaReplayed);
        evidence.fact("[スナップショット + 差分] 所要時間(us)", snapshotMicros);
        evidence.fact("[スナップショット + 差分] 復元した状態", snapshotState);

        evidence.expectEquals("2 つの方式の復元結果は同じでなければならない", fullState, snapshotState);
        evidence.expectEquals("スナップショットを使うと、スナップショット以降のイベントだけを読む", (long) SNAPSHOT_EVERY, deltaReplayed);
        evidence.expect("読むイベント数が 1 桁以上減る", deltaReplayed * 10 <= fullReplayed);
        evidence.fact("全量再生 / スナップショットの倍率",
                snapshotMicros == 0 ? "測定不可" : String.format("%.1f倍", (double) fullMicros / snapshotMicros));
        // `<=` にすると両方 0 でも通ってしまう。マイクロ秒で測り、余裕を要求する(実測で約 2.6 倍)。
        evidence.expectFlaky("再生時間が 1.5 倍以上短くなる", snapshotMicros * 3 < fullMicros * 2);

        jdbc.execute("DROP TABLE IF EXISTS es_events");
        jdbc.execute("DROP TABLE IF EXISTS es_snapshots");

        evidence.note("スナップショット周期は「再生コスト」と「スナップショットの保存・管理コスト」の折衷だ。細かすぎるとスナップショット自体が負担になり、粗すぎると再生がまた長くなる。");
        evidence.note("より大きな落とし穴はイベントスキーマの進化だ。一度保存したイベントは不変なのに、要件が変わると過去の数百万件が古い形式のまま残る — 読む側が新旧の両方を理解できるようにバージョニングしなければならない(KAFKA-07 の互換性ルールと同じ問題だ)。");
        evidence.note("CQRS と組み合わせると取得は読み取りモデルから行うので、再生コストが取得経路から外れる。その代わり読み取りモデルが結果整合になり、「書いたばかりのものが見えない」問題が生じる(DB-24)。");
        evidence.note("このパターンの複雑さは初期構築ではなく、時間が経って要件が変わるときに表れる — 導入判断ではその点を先に言うべきだ。");
    }

    private int replay(long fromSeq) {
        Integer sum = jdbc.queryForObject(
                "SELECT coalesce(sum(delta), 0) FROM es_events WHERE aggregate_id = 1 AND seq > ?",
                Integer.class, fromSeq);
        return sum == null ? 0 : sum;
    }

    private int replayUpTo(long seq) {
        Integer sum = jdbc.queryForObject(
                "SELECT coalesce(sum(delta), 0) FROM es_events WHERE aggregate_id = 1 AND seq <= ?",
                Integer.class, seq);
        return sum == null ? 0 : sum;
    }

    private int replayFromSnapshot() {
        Integer state = jdbc.queryForObject(
                "SELECT s.state + coalesce(sum(e.delta), 0) FROM es_snapshots s "
                        + "LEFT JOIN es_events e ON e.aggregate_id = s.aggregate_id AND e.seq > s.up_to_seq "
                        + "WHERE s.aggregate_id = 1 GROUP BY s.state", Integer.class);
        return state == null ? 0 : state;
    }

    private long countReplayed(long fromSeq) {
        return jdbc.queryForObject(
                "SELECT count(*) FROM es_events WHERE aggregate_id = 1 AND seq > ?", Long.class, fromSeq);
    }

    private long timed(Runnable work) {
        long began = System.nanoTime();
        work.run();
        return (System.nanoTime() - began) / 1_000L;
    }
}
