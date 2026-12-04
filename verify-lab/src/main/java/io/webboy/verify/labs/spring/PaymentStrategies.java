package io.webboy.verify.labs.spring;

import org.springframework.stereotype.Component;

/** Q96 — 決済手段を追加するとき既存の分岐ロジックに手を入れないことを示すための実装群。 */
public final class PaymentStrategies {

    private PaymentStrategies() {
    }

    @Component("CREDIT_CARD")
    public static class CreditCard implements PaymentStrategy {
        @Override
        public String pay(long amount) {
            return "CREDIT_CARD:" + amount;
        }
    }

    @Component("PAYPAY")
    public static class PayPay implements PaymentStrategy {
        @Override
        public String pay(long amount) {
            return "PAYPAY:" + amount;
        }
    }

    /** 「後から追加された新規手段」の役。ルーターのコードはこのクラスの存在を知らない。 */
    @Component("BANK_TRANSFER")
    public static class BankTransfer implements PaymentStrategy {
        @Override
        public String pay(long amount) {
            return "BANK_TRANSFER:" + amount;
        }
    }
}
