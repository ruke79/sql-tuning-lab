# 02. クラス図 — 小売・卸売 販売管理

コンポーネントの境界に沿って5つに分割します。伝票は**ヘッダー + 明細**構造であり、確定した伝票は修正せず赤伝で訂正します。
在庫数量は`StockMovement`(受払)の累積が真実であり、`StockBalance`はキャッシュです。

```mermaid
flowchart LR
  MST[① マスタ] -.-> SAL[② 販売・請求] & PUR[③ 購買] & STK[④ 在庫] & RTL[⑤ 店舗・POS]
  SAL --> STK
  PUR --> STK
  RTL --> STK
  SAL --> CLS[月次締め]
  PUR --> CLS
  STK --> CLS
```

## ① マスタ

```mermaid
classDiagram
  class Product {
    +string productCode  品番
    +string name
    +string nameKana
    +string categoryCode
    +string brandCode
    +TaxCategory taxCategory  標準10/軽減8
    +decimal listPrice  定価
    +decimal standardCost  標準原価
    +bool stockManaged
  }
  class Sku {
    +string skuCode
    +string colorCode
    +string sizeCode
    +decimal retailPrice  現売価
    +bool discontinued
  }
  class JanCode {
    +string jan  13桁/8桁
    +bool isSourceMarking  ソースマーキング or インストア
  }
  class Customer {
    +string customerCode  得意先コード
    +string name
    +string nameKana
    +RevenueRecognition recognition  出荷/納品/検収
    +decimal creditLimit  与信限度額
    +RoundingMode taxRounding
  }
  class BillingParty {
    +string billingCode  請求先
    +InvoiceFormat format  合計/明細
  }
  class BillingTerms {
    +int closingDay  締日 99=末
    +int collectionMonthOffset  翌月=1
    +int collectionDay  回収日
    +PaymentMethod method  振込/手形/でんさい
  }
  class DeliveryDestination {
    +string destCode  納品先
    +string address
  }
  class PriceRule {
    +PriceRuleType type  特別単価/掛率/標準
    +string customerCode
    +string productCode
    +decimal unitPrice
    +decimal rate  掛率
    +date validFrom
    +date validTo
    +int priority
  }
  class Supplier {
    +string supplierCode  仕入先
    +int leadTimeDays
    +string invoiceRegistrationNo  T+13桁
  }
  class Location {
    +string locationCode
    +LocationType type  倉庫/店舗/良品/不良品/仮想
  }
  class PayerNameAlias {
    +string payerNameKana  振込依頼人名
    +string billingCode
  }

  Product "1" *-- "1..*" Sku
  Sku "1" *-- "1..*" JanCode
  Customer "*" --> "1" BillingParty
  BillingParty "1" *-- "1" BillingTerms
  Customer "1" *-- "1..*" DeliveryDestination
  PriceRule "*" --> "0..1" Customer
  PriceRule "*" --> "1" Product
  PayerNameAlias "*" --> "1" BillingParty
```

**ポイント**
- 得意先(発注する側)・請求先(支払う側)・納品先(受け取る側)を分離する。チェーン小売の取引先は「本部が請求先、店舗ごとに納品先」という構成が基本になる。
- `PriceRule`は優先順位+有効期間で解釈する。どのルールが採用されたかという決定結果は受注明細に記録しておかないと、「なぜこの単価なのか」という問い合わせに答えられない。
- アパレルは`Product`(品番)の下に色×サイズの`Sku`がぶら下がる。食品・眼鏡などはSKU=商品となることが多く、1:1になる。

## ② 販売・請求

```mermaid
classDiagram
  class SalesOrder {
    +string orderNo  受注番号
    +date orderDate
    +string customerCode
    +string destCode
    +date requestedDate  希望納期
    +OrderStatus status
    +OrderChannel channel  EDI/Web/電話/FAX
    +bool creditHold
  }
  class SalesOrderLine {
    +int lineNo
    +string skuCode
    +decimal qty
    +decimal allocatedQty
    +decimal shippedQty
    +decimal unitPrice
    +string priceRuleId  採用した単価ルール
    +TaxCategory taxCategory
  }
  class Allocation {
    +string skuCode
    +string locationCode
    +decimal qty
    +AllocationStatus status  引当/出荷済/解除
  }
  class Shipment {
    +string shipmentNo  出荷番号/納品書番号
    +date shippedDate
    +string carrierTrackingNo
  }
  class ShipmentLine {
    +string skuCode
    +decimal qty
    +string lotNo  食品: 賞味期限ロット
  }
  class SalesSlip {
    +string slipNo  売上伝票番号
    +date salesDate  計上日
    +Sign sign  黒=+1 赤=-1
    +string originalSlipNo  赤伝の元伝票
    +string reasonCode  返品/値引/訂正
    +string invoiceNo  請求済なら設定
  }
  class SalesLine {
    +string skuCode
    +decimal qty
    +decimal unitPrice
    +decimal amountExTax
    +TaxCategory taxCategory
    +decimal costAmount  原価 粗利計算用
  }
  class Invoice {
    +string invoiceNo
    +string billingCode
    +date closingDate  締日
    +date dueDate  回収予定日
    +decimal previousBilled  前回請求額
    +decimal received  今回入金額
    +decimal carriedOver  繰越額
    +decimal currentSales  今回売上 税抜
    +decimal currentTax
    +decimal totalBilled  今回請求額
    +InvoiceStatus status  作成/確定/送付済
  }
  class InvoiceTaxSummary {
    +TaxCategory taxCategory
    +decimal taxableAmount
    +decimal taxAmount  税率ごとに1回端数処理
  }
  class Payment {
    +string paymentNo
    +date receivedDate
    +string payerNameKana
    +decimal amount
    +PaymentSource source  銀行明細/手入力
  }
  class PaymentApplication {
    +string invoiceNo
    +decimal appliedAmount
    +decimal feeDeducted  先方負担手数料差額
  }

  SalesOrder "1" *-- "1..*" SalesOrderLine
  SalesOrderLine "1" *-- "0..*" Allocation
  Shipment "1" *-- "1..*" ShipmentLine
  ShipmentLine "*" --> "1" SalesOrderLine
  SalesSlip "1" *-- "1..*" SalesLine
  SalesSlip "0..1" --> "0..1" Shipment : 出荷から生成
  SalesSlip "0..1" --> "0..1" SalesSlip : 赤伝 originalSlipNo
  Invoice "1" o-- "*" SalesSlip : 締め対象
  Invoice "1" *-- "1..2" InvoiceTaxSummary
  Payment "1" *-- "0..*" PaymentApplication
  PaymentApplication "*" --> "1" Invoice
```

### 受注の状態

```mermaid
stateDiagram-v2
  direction LR
  [*] --> 受注済
  受注済 --> 与信保留: 与信超過
  与信保留 --> 受注済: 承認
  受注済 --> 引当済: 全数引当
  受注済 --> 一部引当: 在庫不足
  一部引当 --> 引当済: 入荷後再引当
  引当済 --> 一部出荷: 分納
  一部引当 --> 一部出荷: 分納
  一部出荷 --> 出荷済: 残出荷
  引当済 --> 出荷済
  受注済 --> キャンセル
  一部引当 --> キャンセル: 引当解除
  出荷済 --> [*]
  キャンセル --> [*]
```

## ③ 購買

```mermaid
classDiagram
  class PurchaseOrder {
    +string poNo  発注番号
    +string supplierCode
    +date orderDate
    +date expectedDate  入荷予定日
    +PoOrigin origin  手動/発注点/定期/予測提案
    +PoStatus status
  }
  class PurchaseOrderLine {
    +string skuCode
    +decimal qty
    +decimal receivedQty
    +decimal unitCost
  }
  class Receipt {
    +string receiptNo  入荷番号
    +date receivedDate
    +string locationCode
  }
  class ReceiptLine {
    +string skuCode
    +decimal qty
    +decimal rejectedQty  検品不良
  }
  class PurchaseSlip {
    +string slipNo  仕入伝票
    +date purchaseDate
    +Sign sign
    +string supplierInvoiceRef  仕入先請求書番号
  }
  class SupplierInvoiceMatch {
    +date closingDate
    +decimal ourAmount
    +decimal supplierAmount
    +decimal difference
    +MatchStatus status
  }
  PurchaseOrder "1" *-- "1..*" PurchaseOrderLine
  Receipt "1" *-- "1..*" ReceiptLine
  ReceiptLine "*" --> "1" PurchaseOrderLine
  PurchaseSlip "0..1" --> "1" Receipt
  SupplierInvoiceMatch "1" o-- "*" PurchaseSlip
```

## ④ 在庫

```mermaid
classDiagram
  class StockMovement {
    +long movementId
    +date movementDate
    +string skuCode
    +string locationCode
    +decimal qty  入庫+ 出庫-
    +MovementType type  入荷/出荷/返品/移動出/移動入/棚卸差異/売上POS/廃棄
    +string sourceDocType
    +string sourceDocNo
    +decimal unitCost
  }
  class StockBalance {
    +string skuCode
    +string locationCode
    +decimal onHand  実在庫
    +decimal allocated  引当済
    +decimal incoming  入荷予定
    +available() decimal
  }
  class StockTransfer {
    +string transferNo
    +string fromLocation
    +string toLocation
    +TransferStatus status  依頼/出庫済/入庫済
  }
  class Stocktake {
    +string stocktakeNo
    +string locationCode
    +datetime snapshotAt  帳簿在庫スナップショット時刻
    +StocktakeStatus status  実施中/差異確認/確定
  }
  class StocktakeLine {
    +string skuCode
    +decimal bookQty
    +decimal countedQty
    +decimal variance
  }
  class MonthlyStock {
    +string yearMonth
    +string skuCode
    +string locationCode
    +decimal openingQty
    +decimal inQty
    +decimal outQty
    +decimal closingQty
    +decimal closingCost  評価額
    +CostMethod method  総平均/移動平均/最終仕入/売価還元
  }
  StockMovement "*" --> "1" StockBalance : 集計
  StockTransfer "1" --> "2" StockMovement : 出庫と入庫
  Stocktake "1" *-- "*" StocktakeLine
  StocktakeLine "1" --> "0..1" StockMovement : 差異計上
  MonthlyStock "*" ..> StockMovement : 月次集計
```

- `available = onHand − allocated`(+ `incoming`を含めるかどうかは納期回答のポリシーによる)。
- 店間移動は**出庫と入庫が異なる日**になることがある → その間は`移動中`という仮想ロケーションに置く(在庫がどこにも見えなくなる問題を防ぐ)。

## ⑤ 店舗・POS

```mermaid
classDiagram
  class Store {
    +string storeCode
    +string locationCode
  }
  class PosTransaction {
    +string storeCode
    +string registerNo
    +date businessDate
    +long receiptNo  レシート番号
    +PosTxType type  売上/返品/取消/訂正
    +decimal totalInclTax
  }
  class PosLine {
    +string jan
    +decimal qty
    +decimal unitPrice  実売価
    +decimal discount
    +TaxCategory taxCategory
  }
  class PosTender {
    +TenderType type  現金/クレジット/QR/電子マネー/商品券/ポイント
    +decimal amount
  }
  class RegisterClosing {
    +string storeCode
    +string registerNo
    +date businessDate
    +decimal expectedCash
    +decimal countedCash
    +decimal overShort  過不足
  }
  class Markdown {
    +string markdownNo  売変番号
    +MarkdownType type  恒久/期間/見切り
    +datetime effectiveFrom
    +datetime effectiveTo
    +MarkdownStatus status  申請/承認/配信済/実施完了
  }
  class MarkdownLine {
    +string skuCode
    +string storeCode
    +decimal oldPrice
    +decimal newPrice
    +decimal stockQtyAtEffective  実施時在庫
    +markdownAmount() decimal
  }
  class RetailInventoryValuation {
    +string yearMonth
    +string departmentCode
    +decimal openingCost
    +decimal openingRetail
    +decimal purchasesCost
    +decimal purchasesRetail
    +decimal markups
    +decimal markdowns  値下額 売変
    +decimal costRatio  原価率
    +decimal closingRetail
    +decimal closingCost
  }
  Store "1" *-- "*" PosTransaction
  PosTransaction "1" *-- "1..*" PosLine
  PosTransaction "1" *-- "1..*" PosTender
  Store "1" *-- "*" RegisterClosing
  Markdown "1" *-- "1..*" MarkdownLine
  RetailInventoryValuation ..> MarkdownLine : 値下額集計
```

## Laravelテーブルへのマッピング(実装案)

| クラス | テーブル | 主な制約 |
|---|---|---|
| Product / Sku / JanCode | `products`, `skus`, `jan_codes` | `jan`はUNIQUE |
| Customer / BillingParty / BillingTerms / DeliveryDestination | `customers`, `billing_parties`, `delivery_destinations` | 締日・回収条件は billing_parties のカラムとして持つ |
| PriceRule | `price_rules` | (customer, product, valid_from)にインデックス、解釈は`PriceResolver`サービス1箇所のみで行う |
| SalesOrder / Line / Allocation | `sales_orders`, `sales_order_lines`, `allocations` | 引当は`stock_balances`行のロック内で行う |
| Shipment / SalesSlip / SalesLine | `shipments`, `shipment_lines`, `sales_slips`, `sales_lines` | `invoice_no`が設定されたらUPDATE禁止(モデルイベントまたはDBトリガー) |
| Invoice / InvoiceTaxSummary | `invoices`, `invoice_tax_summaries` | UNIQUE(`billing_code`,`closing_date`) |
| Payment / PaymentApplication / PayerNameAlias | `payments`, `payment_applications`, `payer_name_aliases` | Σapplied ≤ amount |
| PurchaseOrderなど | `purchase_orders`, `purchase_order_lines`, `receipts`, `receipt_lines`, `purchase_slips` | |
| StockMovement / StockBalance | `stock_movements`, `stock_balances` | movementsはINSERTのみ、balancesは同一トランザクション内で増減 |
| Stocktake / StockTransfer | `stocktakes`, `stocktake_lines`, `stock_transfers` | |
| MonthlyStock / 締め | `monthly_stocks`, `closing_periods` | 確定済み期間(`closing_periods.closed_at`)の日付への伝票計上を禁止 |
| POS / Markdown / 売価還元 | `pos_transactions`, `pos_lines`, `pos_tenders`, `register_closings`, `markdowns`, `markdown_lines`, `retail_inventory_valuations` | POS受信は(store, register, business_date, receipt_no)のUNIQUEで冪等化する |

- 金額は円の整数`decimal(15,0)`、単価は小数点を扱う業種(食品の計量など)があるため`decimal(15,4)`、原価率は`decimal(9,6)`とする。
- 税額は行単位では保存しないか参考値として留め、**請求書・レシート単位で税率ごとに再計算する**のがインボイス制度のルールに合う。
- 顧客ごとのカスタマイズは、単価決定・与信計算式・締めの範囲・売上計上基準・帳票レイアウト——この5つをインターフェース(ストラテジーパターン)として切り出しておくと、導入先ごとの追加開発がコアに影響しない。
