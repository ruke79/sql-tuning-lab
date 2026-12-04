package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/**
 * Q2 — 「いつ何度再実行しても結果が同じになる状態」を何が作るのか。
 *
 * <p>3 つを一度に比較する。
 * <ul>
 *   <li>チェックポイントがなければ、再実行は<b>最初から</b>やり直しになる</li>
 *   <li>書き込みが単純な INSERT なら、再実行が<b>二重集計</b>を生む</li>
 *   <li>チェックポイント + UPSERT なら、再実行しても結果が同じだ</li>
 * </ul>
 */
@Component
public class BatchRecoveryCase extends VerificationCase {

    private static final int TOTAL = 100;
    private static final int CHUNK = 10;
    private static final int FAIL_AT = 55;

    private final JdbcTemplate jdbc;

    public BatchRecoveryCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-21";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "バッチ処理中にエラーが起きたときのリカバリ戦略を説明してください。";
    }

    @Override
    public String claim() {
        return "チャンク単位で「どこまで成功したか」を永続化すれば失敗地点から再開でき、書き込みを UPSERT にすれば再実行しても二重集計が生じない — この 2 つがそろって初めて「何度回しても同じ結果」が成り立つ";
    }

    @Override
    protected void verify(Evidence evidence) {
        Result naive = run(false, false);
        Result checkpointOnly = run(true, false);
        Result full = run(true, true);

        evidence.fact("全件数 / チャンクサイズ / 失敗地点", TOTAL + " / " + CHUNK + " / " + FAIL_AT + "件目");
        evidence.fact("[チェックポイントなし + INSERT] 再実行が処理した件数", naive.reprocessed);
        evidence.fact("[チェックポイントなし + INSERT] 最終保存行数", naive.rows);
        evidence.fact("[チェックポイント + INSERT] 再実行が処理した件数", checkpointOnly.reprocessed);
        evidence.fact("[チェックポイント + INSERT] 最終保存行数", checkpointOnly.rows);
        evidence.fact("[チェックポイント + UPSERT] 再実行が処理した件数", full.reprocessed);
        evidence.fact("[チェックポイント + UPSERT] 最終保存行数", full.rows);

        evidence.expectEquals("チェックポイントがなければ、再実行は最初から全件をやり直す", TOTAL, naive.reprocessed);
        evidence.expect("チェックポイントがあれば、失敗したチャンクからだけやり直す", checkpointOnly.reprocessed < TOTAL);
        evidence.expect("INSERT だけで書くと再実行区間が二重に積まれる", checkpointOnly.rows > TOTAL);
        evidence.expectEquals("チェックポイント + UPSERT なら再実行してもちょうど全件だ", TOTAL, full.rows);

        jdbc.execute("DROP TABLE IF EXISTS batch_output");
        jdbc.execute("DROP TABLE IF EXISTS batch_checkpoint");

        evidence.note("Spring Batch の JobRepository がやっていることがこのチェックポイントだ。自前で作るときも「処理した最後のキー」を同じトランザクションで更新しなければならない — 別トランザクションだと、その間で落ちたときにずれる。");
        evidence.note("冪等性の根拠は UPSERT か、処理済みキーのユニーク制約だ(DB-12 と同じ原理)。再試行が前提のシステムで「一度だけ実行」をコードで保証しようとすると必ず漏れる。");
        evidence.note("データ不良のような恒久的エラーは再試行しても無駄なので、スキップしてエラーテーブル・DLQ に逃がす。ただしスキップ件数に閾値を設け、超えたらジョブ自体を失敗させないと静かな欠損は防げない。");
        evidence.note("成否と処理件数は必ずメトリクスとして出す — 「ジョブは動いたが 0 件処理だった」に誰も気づかないのが、実務で最もよくある事故だ。");
    }

    private Result run(boolean useCheckpoint, boolean useUpsert) {
        jdbc.execute("DROP TABLE IF EXISTS batch_output");
        jdbc.execute("DROP TABLE IF EXISTS batch_checkpoint");
        jdbc.execute("CREATE TABLE batch_output (item_id int " + (useUpsert ? "PRIMARY KEY" : "") + ", value text)");
        jdbc.execute("CREATE TABLE batch_checkpoint (job text PRIMARY KEY, last_done int NOT NULL)");
        jdbc.update("INSERT INTO batch_checkpoint VALUES ('demo', 0)");

        try {
            process(0, useCheckpoint, useUpsert, true);    // 1 回目の実行 — 途中で落ちる
        } catch (IllegalStateException expected) {
            // 障害発生
        }

        int resumeFrom = useCheckpoint
                ? jdbc.queryForObject("SELECT last_done FROM batch_checkpoint WHERE job = 'demo'", Integer.class)
                : 0;
        int reprocessed = process(resumeFrom, useCheckpoint, useUpsert, false);   // 再実行

        long rows = jdbc.queryForObject("SELECT count(*) FROM batch_output", Long.class);
        return new Result(reprocessed, rows);
    }

    private int process(int from, boolean useCheckpoint, boolean useUpsert, boolean failMidway) {
        int processed = 0;
        for (int start = from; start < TOTAL; start += CHUNK) {
            int end = Math.min(start + CHUNK, TOTAL);
            for (int item = start + 1; item <= end; item++) {
                if (failMidway && item == FAIL_AT) {
                    throw new IllegalStateException("バッチ途中の障害");
                }
                if (useUpsert) {
                    jdbc.update("INSERT INTO batch_output VALUES (?, ?) "
                            + "ON CONFLICT (item_id) DO UPDATE SET value = EXCLUDED.value", item, "v" + item);
                } else {
                    jdbc.update("INSERT INTO batch_output VALUES (?, ?)", item, "v" + item);
                }
                processed++;
            }
            if (useCheckpoint) {
                jdbc.update("UPDATE batch_checkpoint SET last_done = ? WHERE job = 'demo'", end);
            }
        }
        return processed;
    }

    private record Result(int reprocessed, long rows) {}
}
