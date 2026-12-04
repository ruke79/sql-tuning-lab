package io.webboy.verify.labs.concurrency;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

@Component
public class ThreadLocalLeakCase extends VerificationCase {

    @Override
    public String id() {
        return "CON-04";
    }

    @Override
    public String category() {
        return "concurrency";
    }

    @Override
    public String question() {
        return "スレッドプール環境で ThreadLocal を使うときの注意点は何ですか？";
    }

    @Override
    public String claim() {
        return "プールのスレッドは再利用されるので、remove() しないと前のリクエストの値が次の処理にそのまま見える";
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        ThreadLocal<String> context = new ThreadLocal<>();
        ExecutorService pool = Executors.newSingleThreadExecutor();
        try {
            String firstThread = pool.submit(() -> {
                context.set("request-1-user");
                return Thread.currentThread().getName();
            }).get(5, TimeUnit.SECONDS);

            String leaked = pool.submit(context::get).get(5, TimeUnit.SECONDS);
            String secondThread = pool.submit(() -> Thread.currentThread().getName()).get(5, TimeUnit.SECONDS);

            pool.submit(() -> {
                try {
                    context.set("request-3-user");
                } finally {
                    context.remove();
                }
            }).get(5, TimeUnit.SECONDS);

            String afterRemove = pool.submit(context::get).get(5, TimeUnit.SECONDS);

            evidence.fact("処理 1 のスレッド", firstThread);
            evidence.fact("処理 2 のスレッド", secondThread);
            evidence.fact("処理 2 が見た ThreadLocal 値", String.valueOf(leaked));
            evidence.fact("remove() 後に次の処理が見た値", String.valueOf(afterRemove));

            evidence.expectEquals("同じスレッドが再利用される", firstThread, secondThread);
            evidence.expectEquals("前の処理の値がそのまま見える(リーク)", "request-1-user", leaked);
            evidence.expect("try/finally で remove() すれば値は残らない", afterRemove == null);

            evidence.note("Web サーバ(Tomcat)のリクエスト処理スレッドも同じ構造だ — ユーザー A のコンテキストがユーザー B に見えるセキュリティ事故につながる。");
            evidence.note("ThreadLocalMap の key は WeakReference だが value は強参照なので、スレッドが生きている間は値が回収されない。");
        } finally {
            pool.shutdownNow();
        }
    }
}
