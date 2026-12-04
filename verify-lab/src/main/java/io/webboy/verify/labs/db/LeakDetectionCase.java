package io.webboy.verify.labs.db;

import ch.qos.logback.classic.Level;
import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.core.read.ListAppender;
import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

import java.sql.Connection;
import java.util.List;

/**
 * Q18 — リークを「疑う」段階から「犯人のメソッドを特定する」段階へ進めてくれる設定。
 *
 * <p>{@code DB-06} は指標の形(active・usage・pending)でリークとスロークエリを<b>区別</b>した。
 * ここではその次 — {@code leakDetectionThreshold} を有効にすると、閾値を超えて返却されないコネクションについて
 * <b>借りた時点のスタックトレース</b>が警告ログに実際に出るかを、ログを捕まえて確認する。
 */
@Component
public class LeakDetectionCase extends VerificationCase {

    /** HikariCP は 2 秒未満だとリーク検出を黙って無効化する — だから最小値を守る必要がある。 */
    private static final long THRESHOLD_MILLIS = 2_000L;

    private final String jdbcUrl;
    private final String username;
    private final String password;

    public LeakDetectionCase(
            @Value("${spring.datasource.url}") String jdbcUrl,
            @Value("${spring.datasource.username:verifylab}") String username,
            @Value("${spring.datasource.password:verifylab}") String password) {
        this.jdbcUrl = jdbcUrl;
        this.username = username;
        this.password = password;
    }

    @Override
    public String id() {
        return "DB-18";
    }

    @Override
    public String category() {
        return "db";
    }

    @Override
    public String question() {
        return "コネクションリークが疑われるとき、Spring Boot でどう検出・調査しますか?";
    }

    @Override
    public String claim() {
        return "leakDetectionThreshold を有効にすると、閾値を超えて返却されないコネクションについて「借りた時点のスタックトレース」が警告ログに残り、原因のメソッドを直接特定できる — 指標だけ見て推測する段階から抜け出せる";
    }

    @Override
    public boolean nondeterministic() {
        return true;   // 監視スレッドのタイミングに左右される
    }

    @Override
    protected void verify(Evidence evidence) throws Exception {
        Logger poolLogger = (Logger) LoggerFactory.getLogger("com.zaxxer.hikari.pool.ProxyLeakTask");
        Level originalLevel = poolLogger.getLevel();
        ListAppender<ILoggingEvent> captured = new ListAppender<>();
        captured.start();
        poolLogger.addAppender(captured);
        poolLogger.setLevel(Level.WARN);

        try {
            HikariConfig config = new HikariConfig();
            config.setJdbcUrl(jdbcUrl);
            config.setUsername(username);
            config.setPassword(password);
            config.setMaximumPoolSize(2);
            config.setLeakDetectionThreshold(THRESHOLD_MILLIS);
            config.setPoolName("leak-detection");

            try (HikariDataSource pool = new HikariDataSource(config)) {
                Connection leaked = pool.getConnection();          // わざと返却しない
                leaked.createStatement().execute("SELECT 1");
                Thread.sleep(THRESHOLD_MILLIS * 2);
                leaked.close();
            }

            List<ILoggingEvent> events = List.copyOf(captured.list);
            boolean warned = events.stream().anyMatch(e -> e.getLevel() == Level.WARN);
            boolean hasStackTrace = events.stream()
                    .anyMatch(e -> e.getThrowableProxy() != null || e.getFormattedMessage().contains("stack trace"));
            String culprit = events.stream()
                    .filter(e -> e.getThrowableProxy() != null)
                    .findFirst()
                    .map(e -> topFrames(e))
                    .orElse("(スタックなし)");

            evidence.fact("leakDetectionThreshold(ms)", THRESHOLD_MILLIS);
            evidence.fact("警告ログ件数", events.size());
            evidence.fact("最初の警告メッセージ", events.isEmpty() ? "(なし)" : events.get(0).getFormattedMessage());
            evidence.fact("警告に載ったスタックトレース(先頭部分)", culprit);

            evidence.expect("閾値を超えたコネクションについて警告が残る", warned);
            evidence.expect("警告には「どこで借りたか」のスタックトレースが一緒に載る", hasStackTrace);
            evidence.expect("スタックトレースがこのケースのコードを指す", culprit.contains("LeakDetectionCase"));
        } finally {
            poolLogger.detachAppender(captured);
            poolLogger.setLevel(originalLevel);
        }

        evidence.note("閾値を 2 秒未満にすると、HikariCP は「短すぎる」として検出を黙って切ってしまう(警告ログ 1 行だけ)。有効にしたつもりで実は効いていないというよくある罠なので、設定後に実際に警告が出るか一度は確認すべきだ。");
        evidence.note("このログは「遅いクエリ」ではなく「返却されない貸し出し」を捕まえる。閾値を超えても後で返却されれば、Hikari は誤検知だったというログを追加で残す — だから常時有効にしておけるほど軽い。");
        evidence.note("閾値は「正常処理の最大時間」より余裕をもって設定する。短すぎるとバッチや大量処理が毎回警告に引っかかり、ログが無意味になる。");
        evidence.note("DB-06 が指標で「リークかスロークエリか」を切り分け、この設定が「リークならどのコードか」を特定する。2 つは順番に使う道具である。");
        evidence.note("実務で最も多い犯人 3 種は、try-with-resources の漏れ、@Transactional 内での外部 API 呼び出し、OSIV によるビューレンダリングまでのセッション維持だ(JPA-03 参照)。");
    }

    private String topFrames(ILoggingEvent event) {
        var proxy = event.getThrowableProxy();
        StringBuilder sb = new StringBuilder();
        var frames = proxy.getStackTraceElementProxyArray();
        for (int i = 0; i < Math.min(frames.length, 12); i++) {
            String line = frames[i].getSTEAsString();
            if (line.contains("io.webboy.verify")) {
                sb.append(line).append(" | ");
            }
        }
        return sb.length() == 0 ? frames.length + "フレーム(アプリのコードなし)" : sb.toString();
    }
}
