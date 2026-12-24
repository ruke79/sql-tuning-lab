# 02. クラス図 — 預金 + 内国為替

1つの巨大な図ではなく、実際の勘定系のコンポーネント境界に沿って4つに分割します。
コンポーネント間はIDのみで参照し(直接のオブジェクト参照は行わない)、元帳の更新は必ず`Transaction` → `JournalEntry`を経由します。

```mermaid
flowchart LR
  CIF[① CIF] --> DEP[② 預金]
  DEP --> TX[③ 取引・会計]
  EXC[④ 内国為替] --> TX
  EXC --> DEP
  COM[共通: BusinessDate, Branch, Bank, FeeSchedule] -.-> DEP & EXC & TX
```

## ① CIF(顧客)

```mermaid
classDiagram
  class Customer {
    +string cifNo
    +CustomerType type  個人/法人/個人事業主
    +string nameKanji
    +string nameKana  全角カナ
    +string nameKanaHalf  全銀用 半角カナ
    +date birthDate
    +string corporateNumber  法人番号
    +TaxCategory taxCategory  総合/分離/非課税（マル優）
    +RiskRating amlRisk
    +bool antisocialChecked
    +datetime createdAt
  }
  class Address {
    +string postalCode
    +string addressKanji
    +string addressKana
    +date validFrom
    +date validTo
  }
  class KycVerification {
    +KycMethod method  対面/eKYC/郵送
    +string documentType
    +string documentNoHash
    +string purpose  取引目的
    +string occupation
    +date verifiedAt
    +string verifiedBy
  }
  class BeneficialOwner {
    +string name
    +decimal ownershipRatio
  }
  class NayoseGroup {
    +string nayoseId
    +string matchKey  カナ氏名+生年月日+住所 正規化
  }
  class Restriction["CustomerRestriction"] {
    +RestrictionType type  反社/制裁/死亡/成年後見
    +date effectiveFrom
  }

  Customer "1" *-- "1..*" Address : 履歴管理
  Customer "1" *-- "0..*" KycVerification
  Customer "1" o-- "0..*" BeneficialOwner : 法人のみ
  NayoseGroup "1" o-- "1..*" Customer
  Customer "1" *-- "0..*" Restriction
```

**実務上のポイント**
- 住所・氏名は**上書きせず履歴(validFrom/validTo)**で管理する。過去時点の取引時確認の内容を監査で再現する必要があるため。
- `NayoseGroup`は預金保険の対象算定用。同一人物が支店ごとに異なるCIFを持つのが日本の銀行の歴史的な現実であり、名寄せはこれを事後的に束ねる構造である。

## ② 預金

```mermaid
classDiagram
  class Account {
    +string accountId
    +string branchCode  店番 3桁
    +AccountSubject subject  普通/当座/貯蓄/定期
    +string accountNo  7桁
    +string cifNo
    +string productCode
    +AccountStatus status
    +decimal balance
    +decimal holdAmount  拘束額 合計
    +date openedAt
    +date closedAt
    +date lastActivityAt  休眠判定用
    +int version  楽観的ロック
    +availableBalance() decimal
  }
  class DepositProduct {
    +string productCode
    +AccountSubject subject
    +bool interestBearing
    +string settlementMonths  利息決算月
    +decimal minBalanceForInterest
  }
  class InterestRateHistory {
    +string productCode
    +decimal annualRate
    +date effectiveFrom
  }
  class TimeDeposit {
    +decimal principal
    +date depositDate  預入日
    +date maturityDate  満期日
    +MaturityRule rule  自動継続/元利継続/解約
    +decimal contractRate
  }
  class AccountRestriction {
    +RestrictionType type  喪失/差押/取引停止/相続
    +bool blockDebit
    +bool blockCredit
    +decimal holdAmount
    +string reference  文書番号
    +date setAt
    +date releasedAt
    +string setBy
    +string approvedBy
  }
  class InterestAccumulation {
    +string accountId
    +date periodFrom
    +decimal accumulatedProduct  積数
    +date lastAccruedDate
  }
  class Passbook {
    +string passbookNo
    +int lastPrintedPage
    +int lastPrintedLine
    +long lastPrintedTxSeq
  }
  class CashCard {
    +string cardNo
    +CardStatus status
    +decimal dailyAtmLimit
    +int pinErrorCount
  }
  class RegisteredSeal {
    +string imageRef
    +date registeredAt
  }

  Account "*" --> "1" DepositProduct
  DepositProduct "1" *-- "1..*" InterestRateHistory
  Account <|-- TimeDeposit
  Account "1" *-- "0..*" AccountRestriction
  Account "1" *-- "0..*" InterestAccumulation
  Account "1" *-- "0..1" Passbook
  Account "1" *-- "0..*" CashCard
  Account "1" *-- "0..1" RegisteredSeal

  class AccountStatus {
    <<enumeration>>
    ACTIVE
    DORMANT
    TRANSFERRED_TO_DIC  休眠移管
    CLOSED
  }
```

**実務上のポイント**
- `balance`はキャッシュであり、真実は`TransactionLine`の累積である。日締め時に`Σ明細 = balance`を検証する。
- `availableBalance = balance − holdAmount + overdraftLimit`。制限は`AccountRestriction`レコードの**重複**として表現し、口座の`status`には混ぜない(解除時に他の制限が消えてしまうバグを防ぐため)。
- 定期預金は実際には**1口座の中に複数件(明細別の定期)**が入る構造が多い(1通帳に複数の定期)。必要に応じて`TimeDeposit`を`Account`配下の独立エンティティ(`TimeDepositItem`)として分離する。

## ③ 取引・会計(元帳の核心)

```mermaid
classDiagram
  class BusinessDate {
    +date businessDate  現在の勘定日
    +date nextBusinessDate
    +OnlineState state  ONLINE/MORETIME/CLOSING/BATCH
  }
  class Transaction {
    +long txSeqNo  取引通番 （勘定日内で一意）
    +date businessDate  勘定日
    +date valueDate  起算日
    +datetime systemAt
    +string txCode  取引コード
    +Channel channel  窓口/ATM/IB/API/全銀/BATCH
    +string channelRef  端末ID+端末通番 （冪等キー）
    +string operatorId
    +string approverId
    +TxStatus status  NORMAL/REVERSED
    +long reversalOf  取消元 取引通番
  }
  class TransactionLine {
    +string accountId
    +DebitCredit dc  入金/出金
    +decimal amount
    +decimal balanceAfter
    +string description  摘要 （半角カナ）
    +bool passbookPrinted
  }
  class JournalEntry {
    +long journalId
    +long txSeqNo
    +date businessDate
    +string branchCode
  }
  class JournalLine {
    +string glCode  勘定科目
    +DebitCredit dc  借方/貸方
    +decimal amount
  }
  class GlAccount {
    +string glCode
    +string name  普通預金/現金/未決済為替貸/未決済為替借/別段預金/仮受金/受入手数料/預り源泉税
    +GlType type  資産/負債/収益/費用
  }
  class DailyLedger {
    +date businessDate
    +string branchCode
    +string glCode
    +decimal debitTotal
    +decimal creditTotal
    +decimal closingBalance
  }
  class IdempotencyRecord {
    +string channelRef
    +long txSeqNo
    +string responseHash
  }

  Transaction "1" *-- "1..*" TransactionLine
  Transaction "1" --> "1" JournalEntry
  JournalEntry "1" *-- "2..*" JournalLine
  JournalLine "*" --> "1" GlAccount
  DailyLedger "*" --> "1" GlAccount
  Transaction "0..1" --> "0..1" Transaction : reversalOf
  IdempotencyRecord "1" --> "1" Transaction
```

**不変条件(invariants)**
1. `JournalEntry`ごとに`Σ借方 = Σ貸方`。
2. `Transaction`はUPDATEしない。取消は`reversalOf`を持つ新しい`Transaction`として生成する。原取引は`status=REVERSED`のフラグのみ更新する(これが唯一のUPDATE)。
3. 同じ`channelRef`で2回届いた場合、2回目は`IdempotencyRecord`の結果をそのまま返す。
4. `businessDate`は`BusinessDate`の現在値でのみ起票可能(過去の勘定日への起票は禁止 → 遡及は`valueDate`で表現する)。

**代表的な仕訳例**

| 取引 | 借方 | 貸方 |
|---|---|---|
| 現金入金 | 現金 | 普通預金 |
| 他行宛振込(仕向) | 普通預金(依頼人) | 未決済為替借 / 受入為替手数料 |
| 被仕向入金 | 未決済為替貸 | 普通預金(受取人) |
| 為替決済(ネット支払側) | 未決済為替借 | 日銀預け金 |
| 被仕向 不能の一時受入 | 未決済為替貸 | 別段預金 |
| 利息決算 | 支払利息 | 普通預金 / 預り源泉税 |

## ④ 内国為替

```mermaid
classDiagram
  class Bank {
    +string bankCode  金融機関コード 4桁
    +string nameKana
    +bool moreTimeParticipant
    +decimal moreTimeLimit
  }
  class BankBranch {
    +string bankCode
    +string branchCode
    +string nameKana
  }
  class OutwardRemittance {
    +string remittanceId
    +long debitTxSeqNo  依頼人出金 取引通番
    +string payerAccountId
    +string payerNameKana
    +string payeeBankCode
    +string payeeBranchCode
    +AccountSubject payeeSubject
    +string payeeAccountNo
    +string payeeNameKana
    +decimal amount
    +decimal fee
    +date designatedDate  指定日
    +RemittanceRoute route  自行/全銀ネット/日銀RTGS
    +OutwardStatus status
  }
  class InwardRemittance {
    +string zenginRef  全銀 電文番号
    +string remitterBankCode
    +string payeeBranchCode
    +string payeeAccountNo
    +string payeeNameKana
    +decimal amount
    +InwardStatus status
    +string unableReason  不能事由
    +long creditTxSeqNo
  }
  class RecallRequest {
    +string recallId
    +string originalRef
    +RecallDirection direction  依頼/受付
    +RecallStatus status  依頼中/受取人照会中/返金済/不能
  }
  class ZenginMessage {
    +string messageId
    +MessageType type  振込/返却/組戻し依頼/組戻し回答
    +Direction direction  送信/受信
    +date exchangeDate  取扱日
    +string rawPayload
    +MessageStatus status  未送信/送信済/受領確認/エラー
  }
  class SettlementBatch {
    +date settlementDate
    +string slot  時点ネット 回次 / RTGS
    +decimal payableTotal
    +decimal receivableTotal
    +decimal netAmount
    +bool reconciled
  }
  class BulkTransferFile {
    +string fileId
    +BulkType type  総合振込/給与振込/口座振替
    +string uploadedByCif
    +int recordCount
    +decimal totalAmount
    +FileStatus status
  }
  class BulkTransferRecord {
    +int seq
    +string payeeBankCode
    +string payeeAccountNo
    +decimal amount
    +RecordResult result
  }

  Bank "1" *-- "*" BankBranch
  OutwardRemittance "*" --> "1" BankBranch : 受取先
  OutwardRemittance "1" --> "0..1" ZenginMessage
  InwardRemittance "1" --> "1" ZenginMessage
  OutwardRemittance "1" --> "0..*" RecallRequest
  ZenginMessage "*" --> "0..1" SettlementBatch
  BulkTransferFile "1" *-- "1..*" BulkTransferRecord
  BulkTransferRecord "1" --> "0..1" OutwardRemittance
```

### 状態遷移

```mermaid
stateDiagram-v2
  direction LR
  [*] --> 受付
  受付 --> 予約: 指定日が未来 / 時間外かつ非モアタイム
  予約 --> 出金済: 指定日起動
  受付 --> 出金済: 依頼人口座の出金成功
  受付 --> 拒否: 残高不足・制限・AML
  出金済 --> 自行振替済: 自行宛
  出金済 --> 送信待: 他行宛
  送信待 --> 送信済: 全銀送信
  送信済 --> 決済済: 時点ネット/RTGS決済
  送信済 --> 返却受: 被仕向側 不能
  返却受 --> 返金済: 依頼人口座へ返金
  決済済 --> 組戻し中: 依頼人の要求
  組戻し中 --> 返金済: 受取人同意
  組戻し中 --> 決済済: 受取人拒否
  自行振替済 --> [*]
  決済済 --> [*]
  返金済 --> [*]
  拒否 --> [*]
```

## Laravelテーブルへのマッピング(実装案)

| クラス | テーブル | 主な制約 |
|---|---|---|
| Customer / Address / KycVerification | `customers`, `customer_addresses`, `kyc_verifications` | `cif_no`はUNIQUE、住所は期間付きの履歴として持つ |
| NayoseGroup | `nayose_groups`, `customers.nayose_id` | |
| Account | `accounts` | UNIQUE(`branch_code`,`subject`,`account_no`)、`version`カラムで楽観的ロックまたは`lockForUpdate()` |
| AccountRestriction | `account_restrictions` | `released_at IS NULL`のものだけが有効 |
| BusinessDate | `business_dates`(1行) | 日締め時にのみ更新 |
| Transaction / TransactionLine | `transactions`, `transaction_lines` | UNIQUE(`business_date`,`tx_seq_no`)、UNIQUE(`channel_ref`) |
| JournalEntry / JournalLine | `journal_entries`, `journal_lines` | 保存前に貸借一致を検証 |
| DailyLedger | `daily_ledgers` | バッチで生成、PK(`business_date`,`branch_code`,`gl_code`) |
| InterestAccumulation | `interest_accumulations` | |
| OutwardRemittance / InwardRemittance | `outward_remittances`, `inward_remittances` | 状態遷移はサービスクラスでのみ行う |
| ZenginMessage / SettlementBatch | `zengin_messages`, `settlement_batches` | 全銀はシミュレータ(別のArtisanコマンド/キュー)で代替する |
| BulkTransferFile | `bulk_transfer_files`, `bulk_transfer_records` | 120バイト固定長パーサー |

- 金額は`decimal(15,0)`(円は小数なし)、利息計算の中間値(積数)は`decimal(20,0)`以上とする。
- すべての元帳更新は`DB::transaction()`の1つの中で`Transaction`・`TransactionLine`・`JournalEntry`・`accounts.balance`を合わせて記録する。
- `取引通番`の採番は勘定日ごとのシーケンステーブル(`SELECT ... FOR UPDATE`)またはDBシーケンスを用いる。
