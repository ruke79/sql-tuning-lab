package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.UUID;

/** Q106·Q107 — UUID v4 を PK に使う代償と UUIDv7 という代替案。 */
@Component
public class IdStrategyCase extends VerificationCase {

    private static final int ROWS = 20_000;
    private static final SecureRandom RANDOM = new SecureRandom();

    /** RFC 9562 6.2節の単調カウンタの状態 — {@link #uuidV7()} が synchronized で保護する。 */
    private static long lastMillis = -1;
    private static long counter = 0;

    private final JdbcTemplate jdbc;

    public IdStrategyCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-05";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "UUID を RDB の PK に使うとどんな欠点があり、代替案は何ですか？";
    }

    @Override
    public String claim() {
        return "UUID v4 は完全ランダムなのでインデックスの挿入位置を予測できず、ページ分割が頻発する。UUIDv7 は先頭部分がタイムスタンプなので時系列順に並び、この問題を避けられる";
    }

    @Override
    public boolean nondeterministic() {
        return true;
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        Insertion sequential = insertBenchmark("id_seq", i -> String.format("%020d", i));
        Insertion uuidV4 = insertBenchmark("id_uuid_v4", i -> UUID.randomUUID().toString());
        Insertion uuidV7Naive = insertBenchmark("id_uuid_v7_naive", i -> uuidV7Naive());
        Insertion uuidV7 = insertBenchmark("id_uuid_v7", i -> uuidV7());

        // 20000個を生成する間にタイムスタンプが何回変わるか — v7 の整列性が実際にどこまで確保されるかの根拠
        Set<Long> millisBuckets = new HashSet<>();
        for (int i = 0; i < ROWS; i++) {
            millisBuckets.add(System.currentTimeMillis());
        }

        List<String> generated = new ArrayList<>();
        for (int i = 0; i < 5; i++) {
            generated.add(uuidV7());
            Thread.sleep(3);
        }
        List<String> sorted = new ArrayList<>(generated);
        sorted.sort(Comparator.naturalOrder());
        boolean v7Sortable = generated.equals(sorted);

        List<String> v4Generated = new ArrayList<>();
        for (int i = 0; i < 20; i++) {
            v4Generated.add(UUID.randomUUID().toString());
        }
        List<String> v4Sorted = new ArrayList<>(v4Generated);
        v4Sorted.sort(Comparator.naturalOrder());
        boolean v4Sortable = v4Generated.equals(v4Sorted);

        double bloat = (double) uuidV4.indexBytes() / uuidV7.indexBytes();
        double naiveBloat = (double) uuidV7Naive.indexBytes() / uuidV7.indexBytes();

        evidence.fact("挿入行数", ROWS);
        evidence.fact("連番 ID 挿入時間(ms)", sequential.millis());
        evidence.fact("UUID v4 挿入時間(ms)", uuidV4.millis());
        evidence.fact("UUIDv7 挿入時間(ms)", uuidV7.millis());
        evidence.fact(ROWS + "個を生成する間に変わったミリ秒の数", millisBuckets.size());
        evidence.fact("1ミリ秒あたりの生成個数", ROWS / Math.max(1, millisBuckets.size()));
        evidence.fact("UUID v4 PK インデックスサイズ(bytes)", uuidV4.indexBytes());
        evidence.fact("UUIDv7(タイムスタンプのみ) PK インデックスサイズ(bytes)", uuidV7Naive.indexBytes());
        evidence.fact("UUIDv7(単調カウンタ) PK インデックスサイズ(bytes)", uuidV7.indexBytes());
        evidence.fact("v4 ÷ v7(カウンタ) インデックスサイズ倍率", String.format("%.2f倍", bloat));
        evidence.fact("v7(タイムスタンプのみ) ÷ v7(カウンタ) 倍率", String.format("%.2f倍", naiveBloat));
        evidence.fact("UUIDv7 生成順 == 辞書順ソート", v7Sortable);
        evidence.fact("UUID v4 生成順 == 辞書順ソート", v4Sortable);
        evidence.fact("UUIDv7 サンプル", generated.get(0));

        evidence.expect("UUIDv7 は生成順どおりに並ぶ", v7Sortable);
        evidence.expect("UUID v4 は生成順とソート順が無関係である", !v4Sortable);
        // 挿入「時間」は 20000行規模ではキャッシュ・WAL のノイズに埋もれて順序が逆転する(実際に INCONCLUSIVE になった)。
        // 主張のメカニズムは速度ではなくページ分割なので、その結果であるインデックスの膨張を直接測る。
        // キー長(どちらも36文字)と行数が同じなので、差は挿入位置のランダム性からのみ生じる。
        evidence.expect("ランダム UUID はページ分割のせいで時系列 UUID よりインデックスが大きく膨らむ",
                bloat > 1.1);
        // こちらの倍率は「20000個が何個のミリ秒に集中したか」に左右され、実行ごとに 1.1~1.4 の間で動き、
        // マシンが忙しければそれ以下にも下がる。これは原稿の主張ではなくこのラボがおまけで見つけた観察なので、
        // 見えなかったときは REFUTED(原稿が誤り)ではなく INCONCLUSIVE(今回は見えなかった)として残すのが正しい。
        evidence.expectFlaky("タイムスタンプのみの UUIDv7 はミリ秒内がランダムなのでカウンタ版よりインデックスが膨らむ",
                naiveBloat > 1.05);

        evidence.note("挿入時間ではこの差を安定して捉えられない — 上の時間の観測値は実行ごとに順序が逆転する。データがすべてメモリに収まる規模では、ページ分割のコストが WAL・チェックポイントのノイズに埋もれるためだ。そこで「遅くなる」ではなく「インデックスが膨らむ」を判定根拠にした。実務でも UUID PK の最初の症状は遅延ではなく、インデックス容量の増加とキャッシュヒット率の低下として現れる。");
        evidence.note("このラボが実測中に見つけた落とし穴: 'UUIDv7 = 先頭がタイムスタンプ = 時系列順' という説明だけでは不十分だ。上の観測値のように " + ROWS + "個を " + millisBuckets.size() + "個のミリ秒の中で生成してしまうと、同じタイムスタンプを持つ数千個が互いにランダムになり、v7 なのに v4 に近いほどインデックスが膨らむ。だから RFC 9562 はミリ秒内で増加する単調カウンタ(6.2節)も併せて規定している — ライブラリを選ぶときは「カウンタを実装しているか」を確認すべきだ。");
        evidence.note("正直な注記: PostgreSQL はヒープテーブル + 別個の B-tree インデックスという構造なので、PK の順序がそのまま物理的な格納順になる "
                + "InnoDB のクラスタインデックスとは異なる。ここで測っているのは「PK インデックスにランダム挿入するときのコスト」であり、"
                + "InnoDB 特有のページ分割コストは MySQL で別途測る必要がある。");
        evidence.note("実務での折衷案は「内部 PK は BIGINT の自動採番、外部公開 ID は別の UUID カラム」という2層構成だ。");
        evidence.note("連番 ID を外部に公開すると総ユーザー数・注文量が推測されるという情報漏えいの側面も併せて考慮する。");
    }

    /**
     * @param millis     挿入にかかった時間
     * @param indexBytes 挿入完了後に PK インデックスが占めたバイト数 — ページ分割の痕跡がここに残る
     */
    private record Insertion(long millis, long indexBytes) {}

    private Insertion insertBenchmark(String table, java.util.function.IntFunction<String> idGenerator) {
        jdbc.execute("DROP TABLE IF EXISTS " + table);
        jdbc.execute("CREATE TABLE " + table + " (id VARCHAR(40) PRIMARY KEY, payload VARCHAR(60))");

        List<Object[]> batch = new ArrayList<>(ROWS);
        for (int i = 0; i < ROWS; i++) {
            batch.add(new Object[]{idGenerator.apply(i), "payload"});
        }

        long began = System.nanoTime();
        jdbc.batchUpdate("INSERT INTO " + table + " VALUES (?, ?)", batch);
        long elapsed = (System.nanoTime() - began) / 1_000_000L;

        Long indexBytes = jdbc.queryForObject(
                "SELECT pg_relation_size(?::regclass)", Long.class, table + "_pkey");

        jdbc.execute("DROP TABLE IF EXISTS " + table);
        return new Insertion(elapsed, indexBytes == null ? 0 : indexBytes);
    }

    /**
     * タイムスタンプだけを使う素朴な UUIDv7: 上位48ビット = Unix ミリ秒、残りはすべてランダム。
     *
     * <p>1秒に数千個を生成すると同じミリ秒を共有する値が数千個になり、その中では互いにランダムなので
     * 整列性は事実上失われる。比較対象としてだけ残しておく。
     */
    static String uuidV7Naive() {
        byte[] value = new byte[16];
        long millis = System.currentTimeMillis();
        writeTimestamp(value, millis);
        byte[] random = new byte[10];
        RANDOM.nextBytes(random);
        System.arraycopy(random, 0, value, 6, 10);
        value[6] = (byte) ((value[6] & 0x0F) | 0x70);          // version 7
        value[8] = (byte) ((value[8] & 0x3F) | (byte) 0x80);   // variant 10
        return format(value);
    }

    /**
     * RFC 9562 6.2節の単調カウンタを入れた UUIDv7。
     *
     * <p>同じミリ秒内では28ビットのカウンタが増加するので、辞書順 = 生成順が保たれる。
     * ミリ秒が変わるとカウンタを 0 に戻す — タイムスタンプがすでに大きくなっているので順序は崩れない。
     */
    static synchronized String uuidV7() {
        long millis = System.currentTimeMillis();
        if (millis == lastMillis) {
            counter++;
        } else {
            lastMillis = millis;
            counter = 0;
        }
        long c = counter & 0x0FFF_FFFFL;   // 28ビット

        byte[] value = new byte[16];
        writeTimestamp(value, millis);
        byte[] random = new byte[6];
        RANDOM.nextBytes(random);

        value[6] = (byte) (0x70 | ((c >>> 24) & 0x0F));            // version 7 + カウンタ c27..c24
        value[7] = (byte) ((c >>> 16) & 0xFF);                     // c23..c16
        value[8] = (byte) (0x80 | ((c >>> 10) & 0x3F));            // variant 10 + c15..c10
        value[9] = (byte) ((c >>> 2) & 0xFF);                      // c9..c2
        value[10] = (byte) (((c & 0x03) << 6) | (random[0] & 0x3F)); // c1..c0 + ランダム
        System.arraycopy(random, 1, value, 11, 5);
        return format(value);
    }

    private static void writeTimestamp(byte[] value, long millis) {
        for (int i = 0; i < 6; i++) {
            value[i] = (byte) (millis >>> (8 * (5 - i)));
        }
    }

    private static String format(byte[] value) {
        StringBuilder sb = new StringBuilder(36);
        for (int i = 0; i < 16; i++) {
            if (i == 4 || i == 6 || i == 8 || i == 10) {
                sb.append('-');
            }
            sb.append(String.format("%02x", value[i]));
        }
        return sb.toString();
    }
}
