package io.webboy.verify.labs.jvm;

import io.webboy.verify.core.Evidence;
import io.webboy.verify.core.VerificationCase;
import org.springframework.stereotype.Component;

import java.lang.management.ManagementFactory;
import java.util.List;

/**
 * Q174 — コンテナに JVM を載せるときのメモリ設定。
 *
 * <p>Java 10+ の {@code UseContainerSupport} は cgroup が定めたコンテナのメモリ上限を読み、
 * ヒープ上限を<b>その割合</b>で決める。この値を知らずにコンテナのメモリだけ減らすと、
 * 「なぜヒープがこれだけしか取られないのか」、あるいは逆に OOMKilled が起きる。
 */
@Component
public class ContainerMemoryCase extends VerificationCase {

    @Override
    public String id() {
        return "JVM-07";
    }

    @Override
    public String category() {
        return "jvm";
    }

    @Override
    public String question() {
        return "コンテナ環境で JVM のメモリを設定するときの注意点は何ですか?";
    }

    @Override
    public String claim() {
        return "JVM はコンテナのメモリ上限を認識し(UseContainerSupport)、ヒープをその割合(MaxRAMPercentage)で決める。ヒープ外のメタスペース・スレッドスタック・ダイレクトバッファが別途使われるため、ヒープ上限をコンテナ上限に近づけると JVM は正常なのにコンテナが OOMKilled される";
    }

    @Override
    protected void verify(Evidence evidence) {
        List<String> jvmArgs = ManagementFactory.getRuntimeMXBean().getInputArguments();
        long maxHeapBytes = Runtime.getRuntime().maxMemory();
        long nonHeapUsed = ManagementFactory.getMemoryMXBean().getNonHeapMemoryUsage().getUsed();
        int threads = ManagementFactory.getThreadMXBean().getThreadCount();
        boolean containerSupportOff = jvmArgs.stream().anyMatch(a -> a.contains("-XX:-UseContainerSupport"));
        boolean explicitHeap = jvmArgs.stream().anyMatch(a -> a.startsWith("-Xmx") || a.contains("MaxRAMPercentage"));

        long stackReserveBytes = (long) threads * 1024 * 1024;   // スレッドあたりデフォルト 1MB と仮定
        long overheadBytes = nonHeapUsed + stackReserveBytes;

        evidence.fact("JVM 引数", jvmArgs.isEmpty() ? "(なし — デフォルト値)" : String.join(" ", jvmArgs));
        evidence.fact("ヒープ上限 Runtime.maxMemory (MB)", maxHeapBytes / 1024 / 1024);
        evidence.fact("ヒープ外の使用量 (メタスペース・コードキャッシュ等, MB)", nonHeapUsed / 1024 / 1024);
        evidence.fact("スレッド数 / スタック予約の推定 (MB)", threads + " / " + stackReserveBytes / 1024 / 1024);
        evidence.fact("ヒープ外の総推定オーバーヘッド (MB)", overheadBytes / 1024 / 1024);
        evidence.fact("UseContainerSupport を無効にしているか", containerSupportOff);
        evidence.fact("ヒープ上限を明示しているか", explicitHeap);

        evidence.expect("ヒープ外で使うメモリは 0 ではない — コンテナ上限はヒープより大きくなければならない", overheadBytes > 0);
        evidence.expect("UseContainerSupport はデフォルトで有効である(Java 10+)", !containerSupportOff);
        evidence.expect("ヒープ上限を実際に読み取れる", maxHeapBytes > 0);

        evidence.note("コンテナのメモリ上限 = ヒープ + メタスペース + コードキャッシュ + スレッドスタック + ダイレクトバッファ + JVM 自体。-Xmx を上限と同じにすると、ヒープが埋まる前にコンテナが先に死ぬ(OOMKilled、終了コード 137)。");
        evidence.note("-Xmx を固定値で埋め込むと、コンテナサイズを変えても追従しない。-XX:MaxRAMPercentage で割合を指定すれば、同じイメージが複数のサイズでそのまま動く。");
        evidence.note("JVM の OutOfMemoryError とコンテナの OOMKilled は別の事象だ。前者はヒープダンプが残るが(JVM-04・Q66)、後者はプロセスが即死して何も残らない — ログがなければ後者を疑う。");
        evidence.note("スレッドが多いアプリケーション(リクエストごとのスレッドモデル)はスタックだけで数百 MB を使う。スレッド数を減らすか仮想スレッドに移るのは、メモリの観点でも有効だ。");
    }
}
