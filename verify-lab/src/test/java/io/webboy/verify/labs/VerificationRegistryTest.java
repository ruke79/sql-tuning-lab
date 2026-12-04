package io.webboy.verify.labs;

import io.webboy.verify.core.VerificationCase;
import io.webboy.verify.core.VerificationRegistry;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;

import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;

@SpringBootTest
class VerificationRegistryTest {

    @Autowired
    private VerificationRegistry registry;

    @Test
    void ケースのメタデータがすべて埋まっている() {
        List<VerificationCase> cases = registry.all();
        assertThat(cases).isNotEmpty();
        for (VerificationCase c : cases) {
            assertThat(c.id()).as("id").isNotBlank();
            assertThat(c.category()).as(c.id() + " category").isNotBlank();
            assertThat(c.question()).as(c.id() + " question").isNotBlank();
            assertThat(c.claim()).as(c.id() + " claim").isNotBlank();
        }
    }

    @Test
    void ケースが丸ごと消えていない() {
        // ケースごとの実行に変えたことで「全件が回るか」を確認していた箇所がなくなった。
        // 登録が丸ごと抜けるとテストが黙って 0 件を回して緑になるので、下限をここで守る。
        assertThat(registry.size()).as("登録されたケース数").isGreaterThanOrEqualTo(51);
    }

    @Test
    void 分類が想定範囲内にある() {
        // sql-tuning-lab には元の 11 分類のうち 5 つを移植した
        // (spring 7 · jpa 7 · concurrency 5 · jvm 7 · db 25 = 51 件)
        assertThat(registry.categories())
                .containsExactlyInAnyOrder("concurrency", "db", "jpa", "jvm", "spring");
    }
}
