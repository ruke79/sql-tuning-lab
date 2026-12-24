# 03. プロセス — 小売・卸売 販売管理

共通ルール:

1. 伝票は**ヘッダー+明細を1つのDBトランザクション**で保存し、在庫に影響がある場合は`StockMovement`と`StockBalance`を同一トランザクション内で更新する。
2. 締まった期間の伝票は修正不可 → 赤伝/黒伝で次の期間に訂正する。
3. 外部からの受信(EDI・POS・銀行明細)は原本ファイル/電文をそのまま保管し、キーで冪等処理する。

---

## P1. 受注 → 引当 → 出荷 → 売上(卸売)

```mermaid
sequenceDiagram
  autonumber
  actor C as 得意先 / EDI
  participant SAL as 販売
  participant PR as PriceResolver
  participant STK as 在庫
  participant CR as 与信
  actor W as 倉庫担当

  C->>SAL: 発注データ (EDI 流通BMS / Web / FAX 入力)
  SAL->>PR: 単価決定 (得意先, 商品, 日付)
  PR-->>SAL: 単価 + 採用ルール
  SAL->>STK: 引当 要求 (SKU, 数量, 出荷ロケーション)
  STK->>STK: SELECT stock_balances FOR UPDATE, available 確認
  alt 全量可能
    STK-->>SAL: 引当済
  else 不足
    STK-->>SAL: 一部引当 (残 = バックオーダー)
  end
  SAL->>CR: 与信チェック (売掛残 + 未請求 + 受注残 + 今回)
  alt 限度超過
    CR-->>SAL: 与信保留 → 承認者 承認待ち
  else OK
    CR-->>SAL: OK
  end
  SAL-->>C: 受注確定 / 納期回答

  W->>SAL: 出荷指示リスト (出荷予定日基準)
  W->>STK: ピッキング → 出荷確定 (ロット, 数量)
  STK->>STK: StockMovement 出荷 (-), onHand 減少, allocated 減少
  STK->>SAL: Shipment 生成 → 納品書 出力
  SAL->>SAL: 売上計上 (出荷基準なら即座にSalesSlip生成、検収基準なら検収データ受信まで待機)
```

**ポイント**: 分納(一部出荷)時は受注明細の`shippedQty`を累積し、残りの引当はそのまま維持する。受注取消時は引当解除 → `allocated`の減少のみ行う(在庫移動は発生しない)。

---

## P2. 締め請求(インボイス対応)

```mermaid
flowchart TD
  S([締め処理実行: 締日 = 20日]) --> A[対象請求先を抽出<br/>BillingTerms.closingDay = 20]
  A --> B[期間 = 前回締日の翌日 〜 今回締日]
  B --> C[期間内のSalesSlipを収集<br/>黒伝 + 赤伝, 未請求分]
  C --> D[期間内の入金・消込結果を収集]
  D --> E[繰越額 = 前回請求額 − 今回入金額 ± 調整]
  E --> F[今回売上を税率別に合計<br/>10%対象額・8%対象額]
  F --> G[消費税 = 対象額 × 税率<br/>税率ごとに1回だけ端数処理]
  G --> H[今回請求額 = 繰越額 + 今回売上 + 消費税]
  H --> I{0円の請求?}
  I -- yes --> J[設定により発行を省略]
  I -- no --> K[Invoice + InvoiceTaxSummary を保存<br/>SalesSlip.invoiceNo を設定 → ロック]
  K --> L[請求書PDF生成<br/>登録番号・税率別合計・税額を記載]
  L --> M[送付: 郵送 / メール / Web<br/>電子帳簿保存法の要件で保存]
  M --> N([確定])
```

**端数処理の例**: 同じ請求書に10%対象の行が3つ(各333円)ある場合——行ごとに税額33.3→33円を計算して×3=99円とするのではなく、合計999円×10%=99.9→**99円**(切捨)として1回だけ処理する。行単位の端数処理を合算する方法はインボイスの適格要件違反となる。

**再締め**: 確定後に誤りが見つかった場合、請求を取消(状態のみ変更)→伝票のロック解除→修正→再締めを行う。すでに送付済みであれば、赤伝で次の締めに反映させる方が一般的。

---

## P3. 入金消込

```mermaid
sequenceDiagram
  autonumber
  participant BANK as 銀行 (入出金明細)
  participant BIL as 請求・債権
  participant ALIAS as 名義マスタ
  actor K as 経理

  BANK->>BIL: 入金明細 (振込依頼人名 半角カナ, 金額, 入金日)
  BIL->>BIL: Payment 保存 (明細キーで重複防止)
  BIL->>ALIAS: 依頼人名 → 請求先の候補
  alt 候補1件 & 未入金の請求金額と一致
    BIL->>BIL: 自動消込 (PaymentApplication)
  else 金額差が手数料として許容される範囲 (例: 振込手数料相当)
    BIL->>BIL: 消込 + feeDeducted を記録 → 支払手数料として処理
  else 複数請求の合算 / 一部入金
    BIL->>BIL: 古い請求から充当する案を提示
    K->>BIL: 確認・確定
  else マッチング不可
    BIL->>BIL: 仮受金として計上
    K->>BIL: 手動消込 + 依頼人名を名義マスタに学習登録
  end
  BIL->>BIL: 売掛残高を更新、次回締めの今回入金額に反映
```

---

## P4. 発注 → 入荷 → 仕入 → 支払

```mermaid
sequenceDiagram
  autonumber
  participant SYS as 自動発注 / 需要予測
  actor B as バイヤー
  participant PUR as 購買
  participant V as 仕入先
  actor W as 倉庫担当
  participant STK as 在庫
  actor K as 経理

  SYS->>B: 発注提案 (発注点・安全在庫・リードタイム・予測)
  B->>PUR: 発注確定 (数量調整)
  PUR->>STK: incoming 増加 (入荷予定)
  PUR->>V: 発注データ (EDI / FAX / メール)
  V->>W: 納品 (納品書)
  W->>PUR: 入荷検品 (数量・不良)
  PUR->>STK: StockMovement 入荷 (+), incoming 減少
  PUR->>PUR: PurchaseSlip (仕入計上)
  STK->>STK: バックオーダーの受注へ自動再引当
  V->>K: 仕入先請求書 (締め単位)
  K->>PUR: 請求照合 (自社の仕入合計 vs 仕入先請求)
  alt 差異あり
    K->>V: 差異確認 → 赤伝/黒伝で訂正
  end
  K->>K: 支払予定 → 総合振込データ生成 (全銀フォーマット)
```

---

## P5. POS売上 → レジ締め → 本部集計(小売)

```mermaid
sequenceDiagram
  autonumber
  participant POS as POSレジ
  participant ST as 店舗サーバ / クラウドPOS
  participant RTL as 本部 店舗管理
  participant STK as 在庫
  actor M as 店長

  loop 営業中
    POS->>ST: 取引 (レシート番号, JAN, 売価, 割引, 決済手段)
  end
  M->>POS: レジ締め (金種別現金カウント)
  POS->>ST: 精算データ (予想現金 vs 実際の現金, 決済手段別合計)
  ST->>RTL: 日次取引データ送信
  RTL->>RTL: 冪等受信 (store, register, 営業日, レシート番号)
  RTL->>RTL: 売上日報、決済代行会社データとの突合 (カード・QR決済)
  RTL->>STK: StockMovement 売上POS (-) を集計単位で計上
  Note over RTL,STK: JAN → SKU変換に失敗した分 (未登録JAN, 部門打ち) は<br/>別リストとして扱い、在庫は部門単位でのみ差し引く
```

---

## P6. 売変(売価変更)

```mermaid
sequenceDiagram
  autonumber
  actor M as 本部 MD
  actor A as 承認者
  participant RTL as 店舗管理
  participant STK as 在庫
  participant POS as POS 売価マスタ
  actor S as 店舗スタッフ

  M->>RTL: 売変申請 (SKU, 対象店舗, 新売価, 恒久/期間)
  RTL->>RTL: 予想売変額 = (旧売価 − 新売価) × 現在庫, 粗利への影響を計算
  A->>RTL: 承認
  RTL->>POS: 売価マスタ配信 (effectiveFromの時点で切替)
  RTL->>S: 価格表交換の指示リスト
  Note over RTL,STK: effectiveFrom の時点
  RTL->>STK: 店舗×SKU の在庫数量をスナップショット
  RTL->>RTL: MarkdownLine.stockQtyAtEffective を確定, 売変額を確定
  S->>RTL: 実施完了報告 (交換枚数)
  alt 期間売変が終了
    RTL->>POS: 旧売価へ復帰配信
    RTL->>RTL: 値下取消額を計上 (売価還元法用)
  end
```

**なぜ別システムが必要になるのか**: アパレルではシーズン末の大規模な売変がSKU×店舗単位で発生し、売変額がそのまま在庫評価(P8)と利益に影響する。これは「価格変更の履歴」ではなく、**数量スナップショットが付随する会計イベント**として扱う必要がある。

---

## P7. 棚卸

```mermaid
flowchart TD
  A([棚卸計画: ロケーション・日時]) --> B[帳簿在庫をスナップショット<br/>snapshotAt を記録]
  B --> C[実地棚卸: ハンディでJANスキャン<br/>区画ごとにカウント]
  C --> D{営業中の実地棚卸か?}
  D -- yes --> E[snapshotAt 以降の販売・入荷を<br/>区画カウント時刻基準で補正]
  D -- no --> F
  E --> F[差異リスト: book vs counted]
  F --> G{差異が許容範囲を超過?}
  G -- yes --> H[再カウント指示] --> C
  G -- no --> I[確定]
  I --> J[StockMovement 棚卸差異として計上<br/>ロス率レポート]
  J --> K([完了])
```

---

## P8. 月次締め・在庫評価

```mermaid
flowchart TD
  S([月次締め開始]) --> A[未処理チェック: 未計上の出荷, 未検品の入荷,<br/>未受信のPOS, 店間移動中]
  A --> B{未処理 0件?}
  B -- no --> X[リスト出力 → 担当者が処理後に再実行]
  B -- yes --> C[売掛・買掛残高を確定]
  C --> D[MonthlyStock 集計: 期首 + 入 − 出 = 期末]
  D --> E{評価方法}
  E -- 総平均/移動平均 --> F[原価単価 × 期末数量]
  E -- 売価還元法 --> G[原価率を計算後 期末売価 × 原価率]
  F & G --> H[粗利 = 売上 − 売上原価]
  H --> I[会計連携仕訳を出力<br/>売上・仕入・在庫・売掛・買掛]
  I --> J[closing_periods を閉じる → 該当月の伝票をロック]
  J --> Z([完了])
```

**売価還元法の原価率(原価法基準)**

```
原価率 = (期首繰越原価 + 当期受入原価)
         ÷ (期首繰越売価 + 当期受入原価 + 原始値入額 + 値上額 − 値上取消額 − 値下額 + 値下取消額)
期末棚卸原価 = 期末売価 × 原価率
```

- 分母の`値下額`はP6の売変から来る。これを計上し忘れると原価率が低く算出され、在庫が過小評価されてしまう。
- 部門別に原価率を算出するのが一般的なため、`RetailInventoryValuation`は部門単位で持たせる。
