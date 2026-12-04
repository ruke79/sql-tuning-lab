package io.webboy.verify.core.autoconfigure;

import org.springframework.boot.context.properties.ConfigurationProperties;

@ConfigurationProperties(prefix = "verify")
public class VerifyProperties {

    /** 検証ハーネス全体を有効にするか */
    private boolean enabled = true;

    /** アプリケーション起動直後に全ケースを実行してコンソールに出力するか */
    private boolean runOnStartup = false;

    /** 起動時実行の結果を Markdown で保存するパス (空なら保存しない) */
    private String reportPath = "build/reports/verification.md";

    /** REST エンドポイントの base path */
    private String basePath = "/verify";

    private final Web web = new Web();

    public static class Web {
        /** REST エンドポイントを公開するか */
        private boolean enabled = true;

        public boolean isEnabled() {
            return enabled;
        }

        public void setEnabled(boolean enabled) {
            this.enabled = enabled;
        }
    }

    public boolean isEnabled() {
        return enabled;
    }

    public void setEnabled(boolean enabled) {
        this.enabled = enabled;
    }

    public boolean isRunOnStartup() {
        return runOnStartup;
    }

    public void setRunOnStartup(boolean runOnStartup) {
        this.runOnStartup = runOnStartup;
    }

    public String getReportPath() {
        return reportPath;
    }

    public void setReportPath(String reportPath) {
        this.reportPath = reportPath;
    }

    public String getBasePath() {
        return basePath;
    }

    public void setBasePath(String basePath) {
        this.basePath = basePath;
    }

    public Web getWeb() {
        return web;
    }
}
