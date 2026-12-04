package io.webboy.verify.core;

/**
 * 面接の質問 1つ = 検証ケース 1つ。
 *
 * <p>このクラスを継承した Spring Bean を登録すると、自動的にレジストリに登録される。
 * 他のプロジェクトに移植する際も {@code verify-core} の依存関係を追加するだけでそのまま動作する。
 */
public abstract class VerificationCase {

    /** ケース識別子。例: {@code SPRING-01} */
    public abstract String id();

    /** 分類。例: {@code spring}, {@code jpa}, {@code concurrency} */
    public abstract String category();

    /** 面接で受けた質問の原文 */
    public abstract String question();

    /** 自分の回答が主張する命題 (これが検証対象である) */
    public abstract String claim();

    /** タイミング/JIT/GC 依存なら true。INCONCLUSIVE が出ても失敗とはみなさない。 */
    public boolean nondeterministic() {
        return false;
    }

    protected abstract void verify(Evidence evidence) throws Exception;

    public final VerificationResult execute() {
        Evidence evidence = new Evidence();
        long start = System.nanoTime();
        Verdict verdict;
        String error = null;
        try {
            verify(evidence);
            verdict = evidence.verdict();
        } catch (Throwable t) {
            verdict = Verdict.ERROR;
            error = t.getClass().getName() + ": " + t.getMessage();
        }
        long elapsed = (System.nanoTime() - start) / 1_000_000L;
        return new VerificationResult(id(), category(), question(), claim(), verdict,
                nondeterministic(), elapsed, evidence.facts(), evidence.expectations(),
                evidence.notes(), error);
    }
}
