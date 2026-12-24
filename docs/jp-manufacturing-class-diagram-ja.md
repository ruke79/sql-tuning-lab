# 02. クラス図 — 製造業コアシステム

コンポーネント境界に沿って6つに分けます。BOM・ルーティングは**バージョン(revision)管理**、工程実績は**工程ごとに
別行**、不良処理は**検査段階をまたぐポリモーフィック**、原価は**月次バッチのスナップショット**という4つの設計判断が
全体を貫いています。

```mermaid
flowchart LR
  MST[①マスタ] -.-> PRD[②生産] & QUA[③品質] & INV[④在庫] & PBY[⑤購買]
  PRD --> INV
  PBY --> INV
  PRD --> QUA
  QUA -.-> PRD
  PRD --> CST[⑥原価]
  PBY --> CST
  INV --> CST
```

## ① マスタ

```mermaid
classDiagram
  class Product {
    +string productCode  品番
    +string name
    +ProductType productType  完成品/半製品/原材料
  }
  class BomHeader {
    +int revision
    +date effectiveFrom
    +date effectiveTo
  }
  class BomLine {
    +decimal qtyPer  所要量/単位
  }
  class RoutingHeader {
    +int revision
  }
  class RoutingOperation {
    +int seqNo
    +decimal stdTime  標準時間
  }
  class WorkCenter {
    +string name
    +decimal capacityPerDay
  }
  class Supplier {
    +string name
    +int leadTimeDays
  }

  Product "1" *-- "1..*" BomHeader : 上位品目として
  BomHeader "1" *-- "1..*" BomLine
  BomLine "*" --> "1" Product : 下位品目を参照
  Product "1" *-- "0..*" RoutingHeader
  RoutingHeader "1" *-- "1..*" RoutingOperation
  RoutingOperation "*" --> "1" WorkCenter
```

**設計ポイント**: `BomHeader`/`RoutingHeader`はProductに対するUPDATEではなく、`revision`を持つ**別行**として
積み増す(append-only)。設計変更(ECO)が起きても、既に発行済みの作業指示は発行時点のrevisionをそのまま参照し続ける
ため、「あの時その製品が何で構成されていたか」が永久に失われない。

## ② 生産

```mermaid
classDiagram
  class SalesOrder {
    +string customerName
    +date orderDate
    +date dueDate
  }
  class SalesOrderLine {
    +decimal qty
    +OrderLineStatus status
  }
  class ProductionOrder {
    +decimal qtyPlanned
    +ProductionOrderStatus status  計画済/指示済/一部完了/完了/中止
    +date plannedStart
    +date plannedEnd
  }
  class ProductionOrderOperation {
    +decimal qtyInput
    +decimal qtyGood
    +decimal qtyDefect
    +datetime startedAt
    +datetime endedAt
  }

  SalesOrder "1" *-- "1..*" SalesOrderLine
  SalesOrderLine "1" --> "0..*" ProductionOrder : MRP展開で生成
  ProductionOrder "1" *-- "1..*" ProductionOrderOperation
  ProductionOrderOperation "*" --> "1" WorkCenter
```

**設計ポイント**: `ProductionOrderOperation`を工程ごとに別行で持つ(ヘッダーに合算しない)。これにより、どの工程が
ボトルネックか、歩留まりが低い工程はどこかを工程単位で分析できる。

## ③ 品質

```mermaid
classDiagram
  class InspectionRecord {
    +InspectionSourceType sourceType  受入/工程内/出荷
    +datetime inspectedAt
    +InspectionResult result  合格/不合格/特採
  }
  class NonConformance {
    +string defectCode
    +decimal qty
    +datetime detectedAt
    +NcStatus status  オープン/是正中/クローズ
  }
  class CorrectiveAction {
    +string actionDesc
    +CaStatus status
    +datetime completedAt
  }

  InspectionRecord "1" --> "0..*" NonConformance
  NonConformance "1" *-- "1..*" CorrectiveAction
```

**設計ポイント**: `InspectionRecord.sourceType`(受入/工程内/出荷)で検査起源をポリモーフィックに持たせる。
決裁(Approval)系のように厳密なFK整合性が要る領域ではなく、**事後の集計・トレンド分析**(どの工程・どの仕入先で
不良が多いか)が主目的なので、検査段階ごとに別テーブルを作るより1つの統合テーブルの方が分析に有利。

## ④ 在庫

```mermaid
classDiagram
  class Lot {
    +decimal qty
    +datetime createdAt
  }
  class LotGenealogy {
    +long bomLineRef
  }
  class InventoryMovement {
    +StockStage stage  原材料/仕掛品/製品/隔離
    +MovementType movementType  入荷/出庫/工程投入/工程産出/出荷/棚卸差異
    +decimal qty
    +datetime movedAt
  }

  Lot "1" *-- "0..*" InventoryMovement
  Lot "1" --> "0..*" LotGenealogy : 親ロット
  Lot "1" --> "0..*" LotGenealogy : 子ロット
```

**設計ポイント**: `LotGenealogy(parentLotId, childLotId, bomLineRef)`で「この完成品ロットがどの原材料ロットから
作られたか」を記録する。PL法対応の逆追跡は選択ではなく必須要件であり、在庫数量を1本の`現在庫`カラムで持つのではなく、
`InventoryMovement`(受払の台帳)の積み上げで表現する。

## ⑤ 購買

```mermaid
classDiagram
  class PurchaseOrder {
    +date orderDate
  }
  class PurchaseOrderLine {
    +decimal qty
    +decimal unitCost
  }
  class Receipt {
    +decimal receivedQty
    +datetime receivedAt
  }

  Supplier "1" --> "1..*" PurchaseOrder
  PurchaseOrder "1" *-- "1..*" PurchaseOrderLine
  PurchaseOrderLine "1" --> "0..*" Receipt
  Receipt "1" --> "0..*" InspectionRecord : 受入検査
```

## ⑥ 原価

```mermaid
classDiagram
  class StandardCost {
    +int fiscalYear
    +decimal materialCost
    +decimal laborCost
    +decimal overheadCost
  }
  class MonthlyClosing {
    +string yearMonth
    +datetime closedAt
  }
  class CostVariance {
    +decimal actualCost
    +decimal varianceAmount
  }

  Product "1" --> "1..*" StandardCost
  MonthlyClosing "1" *-- "*" CostVariance
  StandardCost "1" --> "*" CostVariance
```

**設計ポイント**: 実際原価をリアルタイムで計算せず、`StandardCost`(固定)で日常運用し、月末に`CostVariance`
(標準-実際の差異)をバッチで計上する。これは開示データのDisclosure、福利厚生ポイントのBenefitAllocationと同じ
「append-onlyスナップショット」パターン。

## DBテーブルマッピング(実装案)

| クラス | テーブル | 主な制約 |
|---|---|---|
| Product | `products` | `product_code` UNIQUE |
| BomHeader / BomLine | `bom_headers`, `bom_lines` | UNIQUE(`product_id`,`revision`)。有効版の判定は`effective_from`/`effective_to` |
| RoutingHeader / RoutingOperation / WorkCenter | `routing_headers`, `routing_operations`, `work_centers` | |
| SalesOrder / SalesOrderLine | `sales_orders`, `sales_order_lines` | |
| ProductionOrder / ProductionOrderOperation | `production_orders`, `production_order_operations` | `qty_good + qty_defect <= qty_input` をアプリ層で検証 |
| Lot / LotGenealogy / InventoryMovement | `lots`, `lot_genealogies`, `inventory_movements` | movementsはINSERTのみ。現在庫はビュー(SUM)で導出 |
| InspectionRecord / NonConformance / CorrectiveAction | `inspection_records`, `non_conformances`, `corrective_actions` | |
| Supplier / PurchaseOrder / PurchaseOrderLine / Receipt | `suppliers`, `purchase_orders`, `purchase_order_lines`, `receipts` | |
| StandardCost / MonthlyClosing / CostVariance | `standard_costs`, `monthly_closings`, `cost_variances` | 確定済み`monthly_closings.closed_at`の月には新規伝票を計上しない |
