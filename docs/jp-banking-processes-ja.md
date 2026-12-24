# 03. プロセス — 預金 + 内国為替

すべてのシーケンスに共通する骨格:

1. チャネル電文の受信 → `取引メイン`が`channelRef`で**冪等性を確認**
2. `BusinessDate`で勘定日・オンライン状態を判定
3. 業務コンポーネントを呼び出す(口座ロック → 検証 → 元帳記録)
4. `Transaction` + `TransactionLine` + `JournalEntry`を**1つのDBトランザクション**としてコミット
5. 応答 → (非同期で)情報系/AMLモニタリングへイベントを伝達

---

## P1. ATM出金(応答未着・取消電文を含む)

```mermaid
sequenceDiagram
  autonumber
  participant ATM as ATM / 提携網
  participant HUB as 取引メイン
  participant DEP as 預金
  participant TX as 取引・会計
  participant DB as DB

  ATM->>HUB: 出金電文 (端末ID, 端末通番, 口座, 金額, PIN)
  HUB->>DB: IdempotencyRecord 照会 (channelRef)
  alt 既に処理済み
    HUB-->>ATM: 前回の応答をそのまま返却
  else 新規
    HUB->>DEP: 出金(口座, 金額)
    DEP->>DB: SELECT account FOR UPDATE
    DEP->>DEP: カード状態, PIN誤り回数, AccountRestriction, 1日限度, availableBalance を検証
    alt 検証失敗
      DEP-->>HUB: エラーコード (残高不足/制限/限度超過)
      HUB-->>ATM: 拒否
    else 成功
      DEP->>TX: Transaction 生成 (txCode=ATM出金, valueDate=勘定日)
      TX->>DB: transactions, transaction_lines, journal (借 普通預金 / 貸 現金 または 提携未決済)
      DEP->>DB: balance 更新, lastActivityAt 更新
      DB-->>HUB: COMMIT
      HUB->>DB: IdempotencyRecord 保存
      HUB-->>ATM: 承認 (取引通番)
    end
  end

  Note over ATM,HUB: ATMが応答を受け取れなかった、または現金放出に失敗した場合
  ATM->>HUB: 取消電文 (元の端末通番)
  HUB->>TX: reversalOf=元取引 で赤Transaction生成
  TX->>DB: 逆仕訳, balance復元, 元取引 status=REVERSED
  HUB-->>ATM: 取消完了
```

**ポイント**: 取消電文が原取引より**先に到着**することもある(ネットワーク再送)。この場合は「取消予約」レコードを残しておき、後から届いた原取引の方を拒否する処理が必要になる。

---

## P2. 他行宛振込(仕向) — コアタイム / モアタイムの分岐

```mermaid
sequenceDiagram
  autonumber
  actor C as 顧客 (IB)
  participant HUB as 取引メイン
  participant EXC as 内国為替
  participant DEP as 預金
  participant TX as 取引・会計
  participant Z as 全銀システム
  participant BOJ as 日銀ネット

  C->>HUB: 振込依頼 (受取銀行/支店/科目/口座/カナ名/金額)
  HUB->>EXC: 受付
  EXC->>Z: 口座確認 (受取人名照会)
  Z-->>EXC: 受取人カナ名
  EXC-->>C: 受取人名を表示 → 顧客に確認
  C->>HUB: 確定 (追加認証: OTPなど)
  EXC->>EXC: 経路判定 (金額 ≥ 1億円 → 日銀RTGS, それ以外 → 全銀)
  EXC->>EXC: 時間判定 (コアタイムか? / 受取銀行がモアタイム参加かつ限度内か?)

  alt 即時処理可能
    EXC->>DEP: 出金 (金額 + 手数料)
    DEP->>TX: 借 普通預金 / 貸 未決済為替借 + 受入為替手数料
    EXC->>EXC: OutwardRemittance status=送信待
    EXC->>Z: 振込電文送信
    Z-->>EXC: 受領確認
    EXC->>EXC: status=送信済
    Z-->>C: (受取銀行で即座に入金 — P3)
  else 翌営業日処理 (予約)
    EXC->>EXC: status=予約, designatedDate=翌営業日
    EXC-->>C: 予約受付
    Note over EXC: 翌営業日の朝、バッチ/オンライン開始時に出金から再実行<br/>(残高不足であればその時点で失敗を通知)
  end

  Note over Z,BOJ: 決済は別途 (P5)
```

**ポイント**
- 予約扱いの振込には、受付時に出金する銀行と、実行日に出金する銀行がある。実行日出金の方が一般的で、この場合は残高不足による失敗を顧客へ事後通知する必要がある。
- モアタイム処理分の勘定日: 平日夜間・休日の取引は**翌営業日の勘定日**として会計処理され、顧客明細の取引日時は実際の日時を表示する銀行が多い → `Transaction.systemAt`と`businessDate`を分離している理由。

---

## P3. 被仕向入金 + 不能・返却

```mermaid
sequenceDiagram
  autonumber
  participant Z as 全銀システム
  participant EXC as 内国為替
  participant DEP as 預金
  participant TX as 取引・会計
  actor OP as 為替担当 / 役席

  Z->>EXC: 振込電文受信
  EXC->>EXC: ZenginMessage 保存 (重複受信チェック: 電文番号)
  EXC->>DEP: 口座照会 (店番, 科目, 口座番号)
  EXC->>EXC: カナ名義を正規化後に照合
  alt 入金可能
    EXC->>DEP: 入金
    DEP->>TX: 借 未決済為替貸 / 貸 普通預金
    EXC->>EXC: InwardRemittance status=入金済
    EXC-->>Z: 受領確認
  else 口座なし/解約済み/名義不一致/取引停止
    EXC->>TX: 借 未決済為替貸 / 貸 別段預金 (一時受入)
    EXC->>EXC: status=不能保留, unableReason を記録
    EXC-->>Z: 受領確認
    OP->>EXC: 調査 (電話確認, 名義の類似性判断)
    alt 入金処理で解決 (例: 名義表記の違い)
      OP->>EXC: 入金指示 (役席承認)
      EXC->>TX: 借 別段預金 / 貸 普通預金
    else 返却
      OP->>EXC: 返却指示 (役席承認)
      EXC->>TX: 借 別段預金 / 貸 未決済為替借
      EXC->>Z: 返却電文 (雑為替) 送信
    end
  end
```

---

## P4. 組戻し(送金人側から開始)

```mermaid
sequenceDiagram
  autonumber
  actor C as 依頼人
  participant A as 仕向銀行
  participant Z as 全銀システム
  participant B as 被仕向銀行
  actor R as 受取人

  C->>A: 組戻し依頼 (原振込の受付番号, 理由)
  A->>A: 組戻し手数料徴収, RecallRequest 生成
  A->>Z: 組戻し依頼電文
  Z->>B: 組戻し依頼
  alt まだ入金前 (不能保留など)
    B->>B: 別段預金から返還
    B->>Z: 返却電文
  else すでに入金済み
    B->>R: 返還同意の確認 (連絡)
    alt 同意
      R->>B: 同意
      B->>B: 受取人口座から出金 (受取人の同意書に基づく)
      B->>Z: 返却電文
    else 拒否 / 連絡不可
      B->>Z: 組戻し不能 回答
    end
  end
  Z->>A: 返却 または 不能
  A->>C: 返金 (口座入金) または 不能通知
```

---

## P5. 為替決済(時点ネット / 大口RTGS)

```mermaid
sequenceDiagram
  autonumber
  participant BANK as 自行 内国為替
  participant TX as 取引・会計
  participant Z as 全銀システム
  participant BOJ as 日銀ネット

  loop 送受信 (1日を通じて)
    BANK->>Z: 仕向電文 (1億円未満)
    Z->>BANK: 被仕向電文
  end
  Z->>Z: 銀行ごとの受払差額を算出 (multilateral netting)
  Z->>BOJ: 時点ネット決済指示
  BOJ-->>Z: 当座預金振替完了
  Z->>BANK: 決済結果通知 (ネット金額)
  BANK->>TX: 借 未決済為替借 / 貸 日銀預け金 (支払側) または その逆
  BANK->>BANK: SettlementBatch reconciled 判定

  Note over BANK,BOJ: 1億円以上の大口は件別に日銀ネットRTGSで決済<br/>(BANK → BOJ 直接指示, 決済完了後に被仕向銀行へ通知)
```

**照合**: `Σ当日仕向 − Σ当日被仕向 (± 返却)`が全銀のネット通知額と一致しなければならない。一致しない場合、未送信・二重受信の電文を探すのが為替担当の日常業務である。

---

## P6. 取引取消(赤黒訂正) — 窓口

```mermaid
sequenceDiagram
  autonumber
  actor T as 窓口担当
  actor A as 役席
  participant HUB as 取引メイン
  participant TX as 取引・会計
  participant DEP as 預金

  T->>HUB: 取消入力 (元取引通番, 理由コード)
  HUB->>TX: 原取引照会
  TX-->>HUB: 原取引 (businessDate, status)
  alt 原取引が当日の勘定日 & NORMAL
    HUB-->>T: 検印待ち
    A->>HUB: 承認 (operator ≠ approver を検証)
    HUB->>DEP: 口座ロック, 赤取引で残高復元が可能か確認
    HUB->>TX: 赤Transaction (reversalOf=原取引, 金額の符号を反転)
    TX->>TX: 逆仕訳, 原取引 status=REVERSED
  else 前日以前の取引
    HUB-->>T: 当日取消は不可 → 訂正取引 (当日の勘定日 + 起算日を遡及) を案内
  end
```

---

## P7. 日締め / 夜間バッチ

```mermaid
flowchart TD
  S([オンライン終了指示]) --> A[BusinessDate.state = CLOSING<br/>新規オンライン取引は次の勘定日として受付<br/>またはモアタイムモードへ切替]
  A --> B[未完了電文の待機・タイムアウト処理]
  B --> C[為替照合: 仕向/被仕向 vs 全銀決済通知]
  C --> D[口座ごとの検証: Σ明細 = balance]
  D --> E[積数加算: 口座ごとの最終残高 × 1日]
  E --> F{利息決算日?}
  F -- yes --> G[利息計算 → 源泉税 → 入金<br/>Transaction を大量生成]
  F -- no --> H
  G --> H[定期預金の満期処理: 自動継続 / 解約入金]
  H --> I[DailyLedger 集計: 支店×勘定科目]
  I --> J{全店 貸借一致?}
  J -- no --> X[バッチ中断・障害対応<br/>勘定日の前進を禁止]
  J -- yes --> K[GeneralLedger に反映]
  K --> L[帳票・情報系連携ファイルを出力<br/>AML検知用データ]
  L --> M[月次/年次処理<br/>休眠判定・名寄せデータ]
  M --> N[BusinessDate 前進<br/>state = ONLINE]
  N --> Z([オンライン開始])
```

**ポイント**
- バッチの各ステップは**再実行可能(restartable)**でなければならない: ステップごとのチェックポイントテーブルを持ち、失敗した地点から再開できるようにする。
- 24時間オンライン(モアタイム)化以降は「オンラインを止めてバッチを回す」ことができないため、実際のシステムは**勘定日切替時刻以降の取引を次の勘定日として起票**しつつ、直前の勘定日のデータに対してのみバッチを回す(オンラインとバッチの並行実行)。このため`businessDate`はすべての元帳テーブルのパーティションキーの役割を果たす。
- 公開されている大規模障害の事例(例: 大量バッチ処理中のテーブル・インデックス容量超過によってオンライン取引まで連鎖的に停止した事例、中継システム更新後の手数料テーブル異常で為替が大量に遅延した事例)の多くは**バッチとオンラインの競合、そして容量・パラメータテーブル**で発生している。設計時にはバッチ処理量の上限とパラメータ変更時の検証を別のユースケースとして扱うのがよい。

---

## P8. 総合振込ファイル(全銀フォーマット)

```mermaid
flowchart LR
  U[法人顧客がアップロード<br/>120バイト固定長] --> P[パース]
  P --> V{レコード構造を検証}
  V -- 1:ヘッダー --> H[依頼人コード・振込指定日・出金口座]
  V -- 2:データ --> D[受取銀行/支店/科目/口座/カナ名/金額]
  V -- 8:トレーラー --> T[合計件数・金額の一致確認]
  V -- 9:エンド --> E[終了]
  H & D & T --> C{件数・金額一致?}
  C -- no --> R[ファイル全体を拒否]
  C -- yes --> W["指定日前営業日まで保管<br/>承認ワークフロー"]
  W --> X[指定日: 出金1件 = 合計 + 手数料]
  X --> Y[レコードごとにOutwardRemittanceを生成<br/>自行宛は即座に振替 / 他行宛は全銀送信]
  Y --> Q[結果ファイル返却: レコードごとの成功・不能]
```

- レコード区分: `1`ヘッダー / `2`データ / `8`トレーラー / `9`エンド、それぞれ120バイト、文字は半角カナ・英数字(JIS/EBCDICの変種があるため文字コードはパラメータ化する)。
- 依頼人からの出金は**合計で1件**、受取側はレコード数分のOutwardRemittanceとなる → 会計上の出金と為替の生成を分離しておくことで、一部不能の場合でも部分返金が可能になる。
