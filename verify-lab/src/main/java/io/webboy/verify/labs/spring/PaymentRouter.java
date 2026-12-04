package io.webboy.verify.labs.spring;

import org.springframework.stereotype.Service;

import java.util.Map;
import java.util.Set;

/**
 * 分岐文が一行もないルーター。
 * Spring が {@code Map<Bean名, PaymentStrategy>} として全実装を注入してくれる。
 */
@Service
public class PaymentRouter {

    private final Map<String, PaymentStrategy> strategies;

    public PaymentRouter(Map<String, PaymentStrategy> strategies) {
        this.strategies = strategies;
    }

    public String pay(String type, long amount) {
        PaymentStrategy strategy = strategies.get(type);
        if (strategy == null) {
            throw new IllegalArgumentException("未対応の決済手段: " + type);
        }
        return strategy.pay(amount);
    }

    public Set<String> supportedTypes() {
        return strategies.keySet();
    }
}
