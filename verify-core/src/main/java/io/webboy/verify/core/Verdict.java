package io.webboy.verify.core;

/**
 * 検証の判定。
 *
 * <ul>
 *   <li>{@link #CONFIRMED}   : 回答の命題が実行で再現された</li>
 *   <li>{@link #REFUTED}     : 命題が実行結果と食い違う (回答を直す必要がある)</li>
 *   <li>{@link #INCONCLUSIVE}: 環境/タイミング依存のため、今回の実行では結論を出せない</li>
 *   <li>{@link #ERROR}       : 検証コード自体が例外で終了</li>
 * </ul>
 */
public enum Verdict {
    CONFIRMED,
    REFUTED,
    INCONCLUSIVE,
    ERROR
}
