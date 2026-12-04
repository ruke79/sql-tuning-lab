package io.webboy.verify.labs.db;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

/**
 * Q1 — 分析用データモデルで「購入時点の値」を守る方法。
 *
 * <p>ディメンションを上書きすると(Type 1)、過去の売上が<b>現在の価格</b>で計算されて歪む。
 * 履歴を残せば(Type 2)その時点の値で集計される。価格を上げた後、同じ過去区間を集計して比較する。
 */
@Component
public class SlowlyChangingDimensionCase extends VerificationCase {

    private final JdbcTemplate jdbc;

    public SlowlyChangingDimensionCase(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public String id() {
        return "DB-20";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "大規模 EC の購買データを分析するには、データモデルをどう設計しますか?";
    }

    @Override
    public String claim() {
        return "商品価格や顧客ランクのように時間とともに変わるディメンションを上書きすると、過去の売上が現在の値で再計算されて歪む。SCD Type 2 で履歴を残せば「購入した時点の値」で集計される";
    }

    @Override
    protected void verify(Evidence evidence) {
        setUp();

        long beforeChange = revenueType1();

        // 商品価格を 1000 → 2000 に値上げする(過去の注文は 1000 で売れた)
        jdbc.update("UPDATE dim_product_type1 SET price = 2000 WHERE product_id = 1");
        jdbc.update("UPDATE dim_product_type2 SET valid_to = DATE '2025-06-01' WHERE product_id = 1 AND valid_to IS NULL");
        jdbc.update("INSERT INTO dim_product_type2 (product_id, price, valid_from, valid_to) VALUES (1, 2000, DATE '2025-06-01', NULL)");

        long type1After = revenueType1();
        long type2After = revenueType2();
        long actualPaid = jdbc.queryForObject("SELECT sum(quantity * unit_price) FROM fact_order", Long.class);

        evidence.fact("過去の注文", "2025-01-15 に単価 1000 で 3 個(実際の支払額 3000)");
        evidence.fact("値上げ", "2025-06-01 から 2000");
        evidence.fact("値上げ前の Type 1 集計", beforeChange);
        evidence.fact("値上げ後の Type 1 集計(上書き)", type1After);
        evidence.fact("値上げ後の Type 2 集計(履歴保持)", type2After);
        evidence.fact("ファクトテーブルに刻まれた実際の支払額", actualPaid);

        evidence.expectEquals("Type 1 では過去の売上が現在の価格で再計算される", 6000L, type1After);
        evidence.expectEquals("Type 2 は購入時点の価格で集計される", 3000L, type2After);
        evidence.expectEquals("Type 2 の集計は実際の支払額と一致する", actualPaid, type2After);
        evidence.expect("価格変更の前後で Type 1 の過去集計が変わる", beforeChange != type1After);

        cleanUp();

        evidence.note("最も確実な防御は、ファクトテーブルに「当時の値」を一緒に刻んでおくことだ(unit_price)。ディメンションを結合しなくても過去が固定される — このケースで Type 2 の集計と実際の支払額が一致する理由である。");
        evidence.note("それでも SCD Type 2 が必要なのは、価格以外の属性(顧客ランク・カテゴリ・担当組織)のためだ。「当時この顧客はゴールドだったか」を問うには履歴が必要である。");
        evidence.note("Type 2 は行が増える。valid_from/valid_to の範囲結合が必須なので、(product_id, valid_from) の複合インデックスが事実上必須になる(DB-14)。");
        evidence.note("OLTP に直接分析クエリを投げないことが前提だ。CDC(DB-10)で分析系に流す構成が Q1 の回答の前半である。");
    }

    private long revenueType1() {
        return jdbc.queryForObject(
                "SELECT sum(f.quantity * d.price) FROM fact_order f "
                        + "JOIN dim_product_type1 d ON d.product_id = f.product_id", Long.class);
    }

    private long revenueType2() {
        return jdbc.queryForObject(
                "SELECT sum(f.quantity * d.price) FROM fact_order f "
                        + "JOIN dim_product_type2 d ON d.product_id = f.product_id "
                        + "AND f.ordered_at >= d.valid_from AND (d.valid_to IS NULL OR f.ordered_at < d.valid_to)",
                Long.class);
    }

    private void setUp() {
        cleanUp();
        jdbc.execute("CREATE TABLE dim_product_type1 (product_id int PRIMARY KEY, price int)");
        jdbc.execute("CREATE TABLE dim_product_type2 (id serial PRIMARY KEY, product_id int, price int, valid_from date, valid_to date)");
        jdbc.execute("CREATE TABLE fact_order (id serial PRIMARY KEY, product_id int, quantity int, unit_price int, ordered_at date)");

        jdbc.update("INSERT INTO dim_product_type1 VALUES (1, 1000)");
        jdbc.update("INSERT INTO dim_product_type2 (product_id, price, valid_from, valid_to) VALUES (1, 1000, DATE '2024-01-01', NULL)");
        jdbc.update("INSERT INTO fact_order (product_id, quantity, unit_price, ordered_at) VALUES (1, 3, 1000, DATE '2025-01-15')");
    }

    private void cleanUp() {
        jdbc.execute("DROP TABLE IF EXISTS dim_product_type1");
        jdbc.execute("DROP TABLE IF EXISTS dim_product_type2");
        jdbc.execute("DROP TABLE IF EXISTS fact_order");
    }
}
