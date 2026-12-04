package io.webboy.verify.labs.kafka;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;

/**
 * Kafka 実機検証モジュール。
 *
 * <p>{@code verify-labs} の MSA ケースはブローカーを Java コードで模倣する。このモジュールは同じ命題を
 * <b>実際のブローカー</b>にかけて確認する。ブローカーがなければ各ケースが自ら INCONCLUSIVE を残す。
 */
@SpringBootApplication
public class KafkaLabApplication {

    public static void main(String[] args) {
        SpringApplication.run(KafkaLabApplication.class, args);
    }
}
