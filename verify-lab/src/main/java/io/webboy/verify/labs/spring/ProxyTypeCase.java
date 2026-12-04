package io.webboy.verify.labs.spring;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.aopalliance.intercept.MethodInterceptor;
import org.springframework.aop.framework.ProxyFactory;
import org.springframework.aop.support.AopUtils;
import org.springframework.stereotype.Component;

@Component
public class ProxyTypeCase extends VerificationCase {

    public interface Greeter {
        String greet();
    }

    public static class GreeterImpl implements Greeter {
        @Override
        public String greet() {
            return "hi";
        }
    }

    @Override
    public String id() {
        return "SPRING-02";
    }

    @Override
    public String category() {
        return "spring";
    }

    @Override
    public String question() {
        return "JDK 動的プロキシと CGLIB プロキシの違いは何で、Spring Boot はどちらを使いますか？";
    }

    @Override
    public String claim() {
        return "インターフェースがあれば JDK プロキシも可能だが、Spring Boot は proxyTargetClass=true が既定なので CGLIB を使う";
    }

    @Override
    protected void verify(Evidence evidence) {
        MethodInterceptor passThrough = invocation -> invocation.proceed();

        ProxyFactory jdkFactory = new ProxyFactory(new GreeterImpl());
        jdkFactory.setInterfaces(Greeter.class);
        jdkFactory.addAdvice(passThrough);
        Object jdkProxy = jdkFactory.getProxy();

        ProxyFactory cglibFactory = new ProxyFactory(new GreeterImpl());
        cglibFactory.setProxyTargetClass(true);
        cglibFactory.addAdvice(passThrough);
        Object cglibProxy = cglibFactory.getProxy();

        evidence.fact("JDK プロキシのクラス", jdkProxy.getClass().getName());
        evidence.fact("CGLIB プロキシのクラス", cglibProxy.getClass().getName());
        evidence.fact("JDK プロキシは GreeterImpl 型か", GreeterImpl.class.isInstance(jdkProxy));
        evidence.fact("CGLIB プロキシは GreeterImpl 型か", GreeterImpl.class.isInstance(cglibProxy));

        evidence.expect("インターフェースだけを指定すると JDK 動的プロキシが生成される", AopUtils.isJdkDynamicProxy(jdkProxy));
        evidence.expect("proxyTargetClass=true なら CGLIB プロキシが生成される", AopUtils.isCglibProxy(cglibProxy));
        evidence.expect("JDK プロキシは実装クラスにキャストできない", !GreeterImpl.class.isInstance(jdkProxy));
        evidence.expect("CGLIB プロキシは実装クラスのサブクラスだ", GreeterImpl.class.isInstance(cglibProxy));

        evidence.note("Spring Boot 2.0 から spring.aop.proxy-target-class の既定値が true だ。");
        evidence.note("CGLIB は継承ベースなので、final クラス/final メソッドにはアドバイスが適用されない。");
    }
}
