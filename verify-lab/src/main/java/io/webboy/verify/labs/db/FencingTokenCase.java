package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/**
 * Q124 — 分散ロックだけでは足りない理由、そしてフェンシングトークンがそれをどう埋めるか。
 *
 * <p>シナリオは Martin Kleppmann が Redlock 批判で挙げたまさにその状況だ。
 * <ol>
 *   <li>クライアント A がロックを取る (トークン 1)</li>
 *   <li>A が GC Stop-The-World やネットワーク遅延で止まる → ロックの TTL が切れる</li>
 *   <li>クライアント B が同じロックを取り (トークン 2)、書き込みを完了する</li>
 *   <li><b>A が目覚めて「自分はまだロックを持っている」と信じて書く</b> — ここでデータが壊れる</li>
 * </ol>
 *
 * <p>ロックだけでは 4 番を防げない。ストアが<b>単調増加するトークン</b>を併せて検査して初めて防げる。
 */
@Component
public class FencingTokenCase extends VerificationCase {

    private final JdbcTemplate jdbc;

    public FencingTokenCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-16";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "大規模トラフィックで分散ロックを実装するとき、ロックだけで十分ですか?";
    }

    @Override
    public String claim() {
        return "分散ロックは時間(TTL)に依存するので、ロックを取ったクライアントが止まっている間に TTL が切れると、2 つのクライアントが同時に「自分がロックを持っている」と信じる瞬間が生まれる。ロックだけでは遅れて目覚めた側の書き込みを防げず、単調増加するフェンシングトークンをストアが検査して初めて防げる";
    }

    @Override
    protected void verify(Evidence evidence) {
        String withoutFencing = runScenario(false);
        String withFencing = runScenario(true);

        evidence.fact("シナリオ", "A がロック取得(トークン1) → A 停止 → TTL 切れ → B がロック取得(トークン2) → B 書き込み → A が目覚めて書き込みを試行");
        evidence.fact("[フェンシングトークンなし] 最終的に保存された値", withoutFencing);
        evidence.fact("[フェンシングトークンあり] 最終的に保存された値", withFencing);

        evidence.expectEquals("ロックだけだと、遅れて目覚めた A が B の結果を上書きする",
                "written-by-A", withoutFencing);
        evidence.expectEquals("フェンシングトークンがあれば古いトークンの書き込みが拒否され、B の結果が生き残る",
                "written-by-B", withFencing);

        jdbc.execute("DROP TABLE IF EXISTS fencing_demo");

        evidence.note("要点は「ロックを持っていると信じること」と「実際に書く資格があること」が違うという点だ。ロックは調整(coordination)であり、フェンシングトークンはストア側の最終防御だ — DB-12 のユニーク制約と同じ性格だ。");
        evidence.note("トークンは必ず単調増加でなければならない。PostgreSQL ならシーケンス、ZooKeeper なら zxid、etcd なら revision がその役割を担う。Redis の INCR も使えるが、その Redis がフェイルオーバーすると値が巻き戻りうる点も併せて見る必要がある。");
        evidence.note("Redlock が「間違っている」のではなく、二重実行の被害が大きい処理(決済・在庫確定)にはロックだけでは足りないという意味だ。キャッシュ再生成のように二重実行が無害なら、ロックだけで足りる。");
        evidence.note("GC 停止は理論上の話ではない — CON-02 で見るように JVM はいつでも数百 ms 止まりうるし、その時間がロックの TTL を超えればこのシナリオがそのまま再現する。");
    }

    /**
     * @param useFencing ストアがトークンを検査するか
     * @return 最終的に保存された値
     */
    private String runScenario(boolean useFencing) {
        jdbc.execute("DROP TABLE IF EXISTS fencing_demo");
        jdbc.execute("CREATE TABLE fencing_demo (id int PRIMARY KEY, value text, fence bigint NOT NULL DEFAULT 0)");
        jdbc.update("INSERT INTO fencing_demo VALUES (1, 'initial', 0)");

        long tokenA = 1;   // A がロックを取ったときに発行されたトークン
        long tokenB = 2;   // TTL 切れの後 B が取ったときに発行されたトークン (必ずより大きい)

        // B が先に書く (A は止まっている状態)
        write(1, "written-by-B", tokenB, useFencing);

        // A が遅れて目覚め、自分のトークンで書く
        write(1, "written-by-A", tokenA, useFencing);

        return jdbc.queryForObject("SELECT value FROM fencing_demo WHERE id = 1", String.class);
    }

    private void write(int id, String value, long token, boolean useFencing) {
        if (useFencing) {
            // ストアは「より新しいトークンだけ」を受け入れる — 遅れて来た A の書き込みは 0 件になり黙って拒否される
            jdbc.update("UPDATE fencing_demo SET value = ?, fence = ? WHERE id = ? AND fence < ?",
                    value, token, id, token);
        } else {
            jdbc.update("UPDATE fencing_demo SET value = ? WHERE id = ?", value, id);
        }
    }
}
