# 03. プロセス — 製造業コアシステム

共通ルール:

1. 伝票(作業指示・入荷・検査)はヘッダー+明細を**1つのDBトランザクション**で保存し、在庫に影響する場合は
   `InventoryMovement`も同じトランザクションで記録する。
2. BOM・ルーティングは改定(ECO)のたびに新しいrevisionを追加する(append-only)。既発行の作業指示は
   発行時点のrevisionを固定して参照し続ける。
3. 月次締め後の期間は新規計上せず、訂正は翌月以降に反映する。

---

## P1. 受注 → MRP展開 → 作業指示 → 工程実績 → 検査 → 入庫

```mermaid
sequenceDiagram
  autonumber
  actor S as 営業
  participant SAL as 受注
  participant MRP as MRP/生産管理
  participant PRD as 生産(作業指示)
  actor OP as 作業者
  participant QUA as 品質
  participant INV as 在庫

  S->>SAL: 受注登録 (品目, 数量, 希望納期)
  SAL->>MRP: MRP展開要求
  MRP->>MRP: BOM再帰展開 (有効revision) + 有効在庫確認
  MRP->>PRD: 不足分の作業指示を発行 (BOM/ルーティングのrevisionを固定)
  loop 工程ごと (ルーティング順)
    OP->>PRD: 工程実績入力 (投入/良品/不良/時間)
    alt 不良あり
      PRD->>QUA: 工程内検査依頼
      QUA->>QUA: NonConformance生成
      QUA->>INV: 不良ロットを隔離区分へ移動
    end
  end
  PRD->>QUA: 出荷検査依頼
  alt 合格
    QUA->>INV: 製品ロット入庫 (InventoryMovement)
    INV->>INV: LotGenealogy確定 (使用した原材料ロットとの紐付け)
  else 不合格
    QUA->>QUA: NonConformance生成 → 是正処置(CAPA)
  end
```

**ポイント**: 各工程の実績入力時に前工程の良品数量を超える投入はできない(ルーティング順の直列検証)。不良が発生した
時点でその工程の`ProductionOrderOperation`に記録を残し、完成品ロットの`LotGenealogy`は出荷検査合格後に確定する。

---

## P2. 発注 → 入荷 → 受入検査

```mermaid
sequenceDiagram
  autonumber
  participant MRP as MRP/生産管理
  actor B as 購買担当
  participant PBY as 購買
  actor V as 仕入先
  participant QUA as 品質
  participant INV as 在庫

  MRP->>B: 発注提案 (不足部材, 必要納期)
  B->>PBY: 発注確定 (数量調整)
  PBY->>V: 発注データ送信
  V->>PBY: 納品
  PBY->>QUA: 受入検査依頼
  alt 合格
    QUA->>INV: 原材料ロット入庫 (InventoryMovement, stage=原材料)
  else 不合格
    QUA->>QUA: NonConformance生成
    PBY->>V: 返品・交換依頼
  end
```

---

## P3. 月次締め・標準-実際原価差異計算

```mermaid
flowchart TD
  S([月次締め開始]) --> A[未処理チェック: 未検収入荷, 未完了作業指示,<br/>未処理在庫移動]
  A --> B{未処理0件?}
  B -- no --> X[リスト出力 → 担当者処理後に再実行]
  B -- yes --> C[当月の工程実績・購買実績を品目別に集計<br/>材料費・労務費・経費]
  C --> D[StandardCostと比較 → CostVariance計上]
  D --> E[在庫評価確定 (原材料/仕掛品/製品)]
  E --> F[会計連携仕訳出力]
  F --> G[MonthlyClosing確定 → 当月の伝票ロック]
  G --> Z([完了])
```

**ポイント**: `CostVariance`は月次バッチが生成する**スナップショット**であり、締め済み月の値を後から書き換えない。
誤りが見つかった場合は翌月の差異として反映する — これは開示データのDisclosureバージョン管理、福利厚生ポイントの
BenefitAllocationと同じ「過去の記録は書き換えず、新しい記録を積み増す」原則の3つ目の再登場である。
