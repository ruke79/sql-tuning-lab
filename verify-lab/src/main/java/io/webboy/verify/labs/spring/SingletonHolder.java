package io.webboy.verify.labs.spring;

import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Component;

@Component
public class SingletonHolder {

    private final PrototypeBean injectedOnce;
    private final ObjectProvider<PrototypeBean> provider;

    public SingletonHolder(PrototypeBean injectedOnce, ObjectProvider<PrototypeBean> provider) {
        this.injectedOnce = injectedOnce;
        this.provider = provider;
    }

    /** シングルトン生成時に一度だけ注入されたインスタンス — 毎回同じ。 */
    public long injectedSerial() {
        return injectedOnce.serial();
    }

    /** 呼ぶたびに新しいプロトタイプインスタンスを得る。 */
    public long lookupSerial() {
        return provider.getObject().serial();
    }
}
