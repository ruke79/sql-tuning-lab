package io.webboy.verify.labs.kafka;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.apache.avro.Schema;
import org.apache.avro.SchemaCompatibility;
import org.springframework.stereotype.Component;

/**
 * Q146 (Q4・Q51 の深掘り) — 前方互換と後方互換は方向が逆である。
 *
 * <p>言葉ではよく混同される概念なので、Avro の互換性チェッカーで直接判定する。
 * <ul>
 *   <li><b>後方互換</b>: 新しいスキーマの<b>コンシューマー</b>が古いデータを読める → コンシューマーを先にデプロイ可能</li>
 *   <li><b>前方互換</b>: 古いスキーマのコンシューマーが<b>新しいデータ</b>を読める → プロデューサーを先にデプロイ可能</li>
 * </ul>
 *
 * <p>Schema Registry が行うのはまさにこの判定であり、Q4 のポイズンピル事故を未然に防ぐ仕組みである。
 */
@Component
public class SchemaCompatibilityCase extends VerificationCase {

    private static final String BASE = """
            {"type":"record","name":"Order","fields":[
              {"name":"id","type":"string"},
              {"name":"amount","type":"int"}
            ]}""";

    private static final String FIELD_ADDED_WITH_DEFAULT = """
            {"type":"record","name":"Order","fields":[
              {"name":"id","type":"string"},
              {"name":"amount","type":"int"},
              {"name":"currency","type":"string","default":"JPY"}
            ]}""";

    private static final String FIELD_ADDED_WITHOUT_DEFAULT = """
            {"type":"record","name":"Order","fields":[
              {"name":"id","type":"string"},
              {"name":"amount","type":"int"},
              {"name":"currency","type":"string"}
            ]}""";

    private static final String FIELD_REMOVED = """
            {"type":"record","name":"Order","fields":[
              {"name":"id","type":"string"}
            ]}""";

    private static final String TYPE_CHANGED = """
            {"type":"record","name":"Order","fields":[
              {"name":"id","type":"string"},
              {"name":"amount","type":"string"}
            ]}""";

    @Override
    public String id() {
        return "KAFKA-07";
    }

    @Override
    public String category() {
        return "kafka";
    }

    @Override
    public String question() {
        return "スキーマの進化にどう対応しますか？前方互換と後方互換の違いは何ですか？";
    }

    @Override
    public String claim() {
        return "デフォルト値のあるフィールド追加だけが双方向に安全である。デフォルト値のないフィールド追加は古いデータを読めず後方互換が壊れ、フィールド削除は古いコンシューマーが新しいデータを読めず前方互換が壊れ、型変更は両方とも壊れる";
    }

    @Override
    protected void verify(Evidence evidence) {
        boolean addWithDefaultBackward = readerCanRead(FIELD_ADDED_WITH_DEFAULT, BASE);
        boolean addWithDefaultForward = readerCanRead(BASE, FIELD_ADDED_WITH_DEFAULT);
        boolean addNoDefaultBackward = readerCanRead(FIELD_ADDED_WITHOUT_DEFAULT, BASE);
        boolean removeBackward = readerCanRead(FIELD_REMOVED, BASE);
        boolean removeForward = readerCanRead(BASE, FIELD_REMOVED);
        boolean typeChangeBackward = readerCanRead(TYPE_CHANGED, BASE);
        boolean typeChangeForward = readerCanRead(BASE, TYPE_CHANGED);

        evidence.fact("基準スキーマ", "Order { id: string, amount: int }");
        evidence.fact("[デフォルト値ありのフィールド追加] 後方互換(新コンシューマー ← 旧データ)", addWithDefaultBackward);
        evidence.fact("[デフォルト値ありのフィールド追加] 前方互換(旧コンシューマー ← 新データ)", addWithDefaultForward);
        evidence.fact("[デフォルト値なしのフィールド追加] 後方互換", addNoDefaultBackward);
        evidence.fact("[フィールド削除] 後方互換", removeBackward);
        evidence.fact("[フィールド削除] 前方互換", removeForward);
        evidence.fact("[型変更 int→string] 後方互換", typeChangeBackward);
        evidence.fact("[型変更 int→string] 前方互換", typeChangeForward);

        evidence.expect("デフォルト値のあるフィールド追加は後方互換である — コンシューマーを先にデプロイしても安全",
                addWithDefaultBackward);
        evidence.expect("デフォルト値のあるフィールド追加は前方互換でもある — 古いコンシューマーは新しいフィールドを無視する",
                addWithDefaultForward);
        evidence.expect("デフォルト値のないフィールド追加は後方互換が壊れる — 古いデータにそのフィールドがない",
                !addNoDefaultBackward);
        evidence.expect("フィールド削除は前方互換が壊れる — 古いコンシューマーが期待するフィールドが消えた",
                !removeForward);
        evidence.expect("型変更は双方向とも壊れる", !typeChangeBackward && !typeChangeForward);

        evidence.note("実務でどちらを強制するかは「誰を先にデプロイするか」で決まる。コンシューマーを先に上げる組織は後方互換(BACKWARD)を、プロデューサーを先に上げる組織は前方互換(FORWARD)を設定する。");
        evidence.note("Q4 のポイズンピル事故 — スキーマ変更で追加されたフィールドのデシリアライズが失敗し、同じメッセージを無限にリトライしてパーティションが止まること — は、まさにこのチェックをかけなかったときに起きる事故である(KAFKA-03 がその停止を実測する)。");
        evidence.note("許される変更が「デフォルト値のあるフィールド追加」だけだという点は、Q108 の API バージョニングで述べた「加算的変更」と同じ原則である — 契約を壊さず増やすだけにする。");
        evidence.note("この判定は Schema Registry サーバなしに Avro ライブラリだけで行ったものである。実際の運用では、レジストリが登録時点で同じルールにより拒否してくれることが核心的な価値である。");
    }

    /** reader スキーマで writer が書いたデータを読めるか。 */
    private boolean readerCanRead(String readerSchema, String writerSchema) {
        Schema reader = new Schema.Parser().parse(readerSchema);
        Schema writer = new Schema.Parser().parse(writerSchema);
        return SchemaCompatibility.checkReaderWriterCompatibility(reader, writer)
                .getType() == SchemaCompatibility.SchemaCompatibilityType.COMPATIBLE;
    }
}
