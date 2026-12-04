package io.webboy.verify.labs.spring;

import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionSynchronizationManager;

@Service
public class SelfInvocationService {

    private final ObjectProvider<SelfInvocationService> self;

    public SelfInvocationService(ObjectProvider<SelfInvocationService> self) {
        this.self = self;
    }

    /** アンチパターン: this で呼ぶとプロキシを経由せず @Transactional が無視される。 */
    public String callInnerDirectly() {
        return innerTransactional();
    }

    /** 回避策: プロキシ Bean を取り直して呼ぶ。 */
    public String callInnerThroughProxy() {
        return self.getObject().innerTransactional();
    }

    @Transactional
    public String innerTransactional() {
        return TransactionSynchronizationManager.isActualTransactionActive() ? "ACTIVE" : "NONE";
    }
}
