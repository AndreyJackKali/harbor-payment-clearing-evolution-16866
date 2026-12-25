# PayClear v1 → v2 跨模块功能演进任务（支付清结算 · Ultra Long Horizon）

> **Task ID**: `payclear-cross-module-evolution-07854`  
> **Domain**: 支付清结算（Payment Clearing & Settlement）  
> **Type**: 跨模块功能演进（Cross-Module Feature Evolution）  
> **Difficulty**: Hard（真实多模块耦合，预计资深工程师 8–12 小时）

---

## 1. 背景与现状（Workspace Baseline）

工作目录 `/app` 包含一个已上线的 **PayClear v1** 支付清结算基础系统（纯 Python 3.12 + SQLite）：

- `payclear/models.py` — v1 基础数据模型与异常定义
- `payclear/db.py` — v1 单币种 SQLite 表结构（`accounts`, `journal_entries`, `ledger_lines`, `payments`, `payouts`）
- `payclear/ledger.py` — v1 单币种 USD 简单记账服务（无多币种、无幂等负载冲突校验、无防篡改审计哈希链）
- `payclear/clearing.py` — v1 单笔毛额直清（1-to-1 `settle_gross`，无切日窗口、无多级分润/准备金瀑布、无轧差清分、无部分失败断点续清）
- `payclear/cli.py` — v1 CLI（`balance`, `capture`, `settle-gross`）
- `data/legacy_prod.db` — 预置的 v1 生产脱敏快照数据库（5 个商户、18 笔历史 USD 收单、10 笔已毛额结算、8 笔未结算）
- `tests_legacy/test_legacy_v1.py` — **12 条既有 v1 回归测试（全部通过；演进后必须继续 100% 通过）**

**核心记账符号约定（延续 v1，严禁破坏）：**
- 任一账户在某币种下的余额定义为：`balance = SUM(CREDIT) - SUM(DEBIT)`。
- 商户应付（`MERCHANT:{id}:PAYABLE`）、滚动保证金（`MERCHANT:{id}:RESERVE`）、手续费收入账户贷记为正；外部收单（`EXTERNAL:ACQUIRER:{ccy}`）、外部通道出款、追偿应收（`MERCHANT:{id}:CLAWBACK_RECEIVABLE`）借记为负。
- **任意时刻、任意币种下，全账本所有账户余额之和（试算平衡 `trial_balance`）必须严格等于 `0`。**
- 所有金额必须使用精确整型最小货币单位（minor units，如 USD 分、JPY 元），**严禁使用浮点数进行金额计算**。

---

## 2. 跨模块演进目标（Milestones M1–M6）

你需要在 `/app/payclear` 中**原地演进**系统至 **v2**，完整实现以下 6 个深度耦合的里程碑，且保持全部 v1 接口与 12 条回归测试 100% 向后兼容：

### M1：多币种双分录账本、幂等负载冲突检测与防篡改审计链（`models.py`, `db.py`, `ledger.py`）
1. 在 `payclear/models.py` 中新增：
   - `CURRENCY_MINOR_UNITS = {"USD": 2, "EUR": 2, "GBP": 2, "JPY": 0, "CNY": 2, "HKD": 2}`
   - 异常体系（均继承 `PayClearError`）：`LedgerImbalanceError`、`IdempotencyConflictError`、`ExpiredQuoteError`、`OverRefundError`、`InvalidStateTransitionError`、`AuditIntegrityError`
   - `round_half_even(value: Decimal) -> int`（采用 `ROUND_HALF_EVEN` 银行家舍入）
2. 在 `payclear/db.py` 中实现：
   - `migrate_db(conn) -> dict`：幂等原地升级 v1 SQLite 至 v2（记录 `schema_migrations` 版本 `2`），补全多币种、幂等键、审计链及 M2–M5 所需全部数据表与字段；**100% 保留既有 v1 账户、支付、分录及余额**（旧分录默认 `currency='USD'`），首次迁移写入一条 `MIGRATION_V1_TO_V2` 审计事件，重复调用不重复写入、不报错。
   - `init_v2_db(db_path) -> sqlite3.Connection`：初始化并迁移至 v2。
3. 在 `payclear/ledger.py` 中演进 `LedgerService`：
   - `get_balance(account_id, currency="USD") -> int`（向后兼容单参数调用）
   - `get_balances_by_currency(account_id) -> dict[str, int]`
   - `trial_balance() -> dict[str, int]`（返回账本中所有币种的净额总和，正确账本必为全 `0`）
   - `post_entry(idempotency_key, entry_type, reference_id, lines, metadata=None, now_utc=None) -> str`：
     - `lines` 每项包含 `account_id`, `currency`, `side` (`"DEBIT"`|`CREDIT`), `amount`（严格正 `int`，非 `bool`），至少 2 行。
     - **分币种零和校验**：对 `lines` 中出现的每一个币种独立校验 `SUM(DEBIT) == SUM(CREDIT)`，否则抛出 `LedgerImbalanceError`。
     - **载荷敏感幂等性**：对 `(entry_type, reference_id, 排序后的 lines)` 计算规范 SHA-256 `payload_hash`。若 `idempotency_key` 已存在且 `payload_hash` 一致，直接返回原 `entry_id`（不重复记账、不新增审计事件）；若 `payload_hash` 不一致，抛出 `IdempotencyConflictError`。
     - **不可篡改审计哈希链**：每次成功入账原子追加 `audit_events` 记录，`prev_hash` 指向前一条 `event_hash`（首条为 `"0" * 64`），`event_hash = sha256(f"{seq}|{prev_hash}|{event_type}|{entity_id}|{payload_hash}")`。
   - `verify_audit_chain() -> dict`：重算全链哈希与序号连续性，通过返回 `{"valid": True, "event_count": N, "head_hash": "..."}`，若检测到任何篡改/删除/断链则抛出 `AuditIntegrityError`。

### M2：多币种外汇锁汇与分币种清分桥接（`payclear/fx_engine.py`）
实现 `FxEngine(conn, ledger)`：
1. `create_quote(quote_id, base_ccy, quote_ccy, mid_rate, spread_bps, ttl_seconds, now_utc) -> dict`：
   - 校验币种合法、`spread_bps >= 0`、`ttl_seconds > 0`、`Decimal(mid_rate) > 0`。
   - 计算 `effective_rate = Decimal(mid_rate) * (Decimal(10000 - spread_bps) / Decimal(10000))`、`expires_at = now_utc + ttl_seconds`，状态为 `OPEN`。
2. `convert_minor(amount_minor: int, base_ccy: str, quote_ccy: str, rate_str: str) -> int`：
   - 严格 `Decimal` 运算并按币种精度差 `10**(minor[quote] - minor[base])` 缩放后执行 `ROUND_HALF_EVEN`（例如 USD→JPY 精确处理 2→0 位小数差）。
3. `execute_conversion(quote_id, source_account_id, target_account_id, amount_base_minor, idempotency_key, now_utc) -> dict`：
   - 支持按 `idempotency_key` 幂等重放（载荷冲突抛 `IdempotencyConflictError`）。
   - 校验报价存在、未过期（`now_utc <= expires_at`）且未被其他请求消费（单次有效），否则抛出 `ExpiredQuoteError`。
   - 计算 `gross_quote_minor`（按 `mid_rate`）、`net_quote_minor`（按 `effective_rate`）、`spread_fee_minor = gross_quote_minor - net_quote_minor`。
   - 通过 `LedgerService.post_entry` 写入**单笔原子多币种凭证**，确保 `base_ccy` 与 `quote_ccy` 各自独立借贷平衡：
     - `base_ccy`：DEBIT `source_account_id` (`amount_base_minor`)，CREDIT `SYSTEM:FX_CLEARING:{base_ccy}` (`amount_base_minor`)
     - `quote_ccy`：DEBIT `SYSTEM:FX_CLEARING:{quote_ccy}` (`gross_quote_minor`)，CREDIT `target_account_id` (`net_quote_minor`)，若 `spread_fee_minor > 0` 则 CREDIT `SYSTEM:FX_SPREAD_FEE:{quote_ccy}` (`spread_fee_minor`)
   - 原子将报价置为 `CONSUMED`。

### M3：工作日切日窗口、多级分润/准备金瀑布、多边轧差清分与断点续清（`payclear/clearing.py`）
1. 工作日切日工具函数：
   - `effective_clearing_date(captured_at_iso: str, cutoff_hour_utc: int = 16, holidays: set[str] | None = None) -> str`（返回 `YYYY-MM-DD`）：
     - 若时间在 UTC `cutoff_hour_utc:00:00` 之后（严格 `>`），或当天为周末/节假日，则顺延至下一个有效工作日。
   - `add_business_days(start_date_iso: str, n_days: int, holidays: set[str] | None = None) -> str`（跳过周六、周日及 `holidays`）。
2. `ClearingService.capture_payment_v2(...) -> dict`：
   - 参数：`payment_id, merchant_id, amount_minor, currency, captured_at_utc, idempotency_key, platform_fee_bps=200, rail_fee_bps=50, reserve_bps=1000, reserve_hold_days=3, settlement_ccy=None, fx_quote_id=None, splits=None, cutoff_hour_utc=16, holidays=None`。
   - 严格执行整数分账瀑布（均用 `round_half_even`）：
     1. `platform_fee = round_half_even(amount_minor * platform_fee_bps / 10000)`
     2. `rail_fee = round_half_even(amount_minor * rail_fee_bps / 10000)`
     3. `reserve_hold = round_half_even(amount_minor * reserve_bps / 10000)` → 记入 `MERCHANT:{merchant_id}:RESERVE` 并创建 `reserve_holds`（到期日 `add_business_days(clearing_date, reserve_hold_days, holidays)`）。
     4. `distributable = amount_minor - platform_fee - rail_fee - reserve_hold`（若 `< 0` 抛 `PayClearError`）。
     5. 若传入子商户分润 `splits=[{"merchant_id": ..., "bps": ...}]`（总 bps `<= 10000`），按 `round_half_even` 分配各子商户份额，精确余数归主商户 `merchant_id`（**零分钱损耗**）。
   - 若 `settlement_ccy` 非空且 `settlement_ccy != currency`，调用 `FxEngine.execute_conversion` 将主商户份额由 `currency` 兑换为 `settlement_ccy`，标记 `fx_converted = 1`。
   - 记录 `version = 2`、`clearing_date`、`settlement_ccy`。
3. `ClearingService.run_clearing_batch(batch_id, batch_date, currency, now_utc, holidays=None, simulate_fail_after=None) -> dict`：
   - 步骤 1（**到期保证金释放**）：释放所有 `currency` 匹配、`status='HELD'` 且 `mature_date <= batch_date` 的 `reserve_holds`（`DEBIT MERCHANT:{m}:RESERVE`, `CREDIT MERCHANT:{m}:PAYABLE`），标记 `RELEASED`。
   - 步骤 2（**多边轧差与跨期追偿抵扣**）：收集所有 `version=2`、`status='CAPTURED'`、`settlement_ccy == currency`、`clearing_date <= batch_date` 的收单，以及该币种下所有 `OPEN` `clawbacks` 与有到期释放/应付余额的商户：
     - 优先用商户 `PAYABLE` 正余额抵扣其未清 `clawbacks`（`DEBIT MERCHANT:{m}:PAYABLE`, `CREDIT MERCHANT:{m}:CLAWBACK_RECEIVABLE`），更新/结清 `clawbacks`。
     - 若抵扣后 `PAYABLE` 仍 `> 0`，为该商户生成**唯一一条轧差出款指令** `STL-{batch_id}-{merchant_id}-{currency}`（合并多笔收单、分润、保证金释放与追偿抵扣，标注 `fx_involved`、`gross_inflow_minor`、`gross_outflow_minor`、`item_count`）。
     - 若净应付 `<= 0`，不生成出款指令，剩余追偿继续滚存下一清分周期。
   - 步骤 3（**可恢复出款执行**）：按 `merchant_id` 确定性顺序执行 `PENDING` 出款指令（`DEBIT MERCHANT:{m}:PAYABLE`, `CREDIT EXTERNAL:BANK:{currency}`, `idempotency_key=f"settle:{instruction_ref}"`）。若指定 `simulate_fail_after = K`，在完成 K 条后中断并置批次为 `PARTIAL_FAILED`（已结算的 K 条保持 `SETTLED`，其余保持 `PENDING`）。全部完成后置批次与关联收单为 `SETTLED`。
4. `ClearingService.retry_clearing_batch(batch_id, now_utc) -> dict`：
   - 仅对 `PARTIAL_FAILED` 批次继续结算剩余 `PENDING` 指令，**严禁重复出款已 `SETTLED` 指令**；对已 `SETTLED` 批次幂等返回；其他非法状态抛出 `InvalidStateTransitionError`。

### M4：滚动保证金联动、部分/全额退款、拒付生命周期与跨期追偿（`payclear/disputes.py`）
实现 `DisputeEngine(conn, ledger)`：
1. `process_refund(refund_id, payment_id, amount_minor, idempotency_key, refund_platform_fee=False, now_utc=None) -> dict`：
   - 支持多次部分退款，累计退款额超过原支付额时抛出 `OverRefundError`；支持 `idempotency_key` 幂等重放与载荷冲突检测。
   - 按退款比例计算可释放的未到期保证金（受限于该笔剩余 `HELD` 保证金），可选按比例退还平台费。
   - 商户应承担部分按严格扣款顺序筹资：① 该笔按比例释放的 `RESERVE`（同步扣减 `reserve_holds.remaining_amount_minor`）→ ② 商户当前可用 `PAYABLE` → ③ 不足部分记入 `MERCHANT:{m}:CLAWBACK_RECEIVABLE` 并写入 `OPEN` `clawbacks` 记录（在下一轮 M3 清分中自动轧差抵扣！）。
   - 贷记 `EXTERNAL:ACQUIRER:{currency}` (`amount_minor`)，单笔分录严格平衡。
2. `open_chargeback(dispute_id, payment_id, amount_minor, reason_code, dispute_fee_minor, idempotency_key, now_utc=None) -> dict`：
   - 校验金额合法，总商户扣减 `amount_minor + dispute_fee_minor` 按顺序从 ① 商户可用 `RESERVE`（同步扣减 `reserve_holds`）→ ② `PAYABLE` → ③ `CLAWBACK_RECEIVABLE` + `OPEN` `clawbacks` 筹资，贷记 `SYSTEM:DISPUTE_HOLD:{currency}`（本金）与 `SYSTEM:DISPUTE_FEE:{currency}`（争议费，若 `> 0`），写入 `disputes` (`status='OPEN'`)。
3. `resolve_chargeback(dispute_id, outcome, idempotency_key, refund_dispute_fee=False, now_utc=None) -> dict`：
   - 仅允许从 `OPEN` 转为 `WON` 或 `LOST`（否则抛 `InvalidStateTransitionError`，同幂等键重放除外）。
   - `WON`：借记 `SYSTEM:DISPUTE_HOLD:{currency}`（及可选 `SYSTEM:DISPUTE_FEE:{currency}`），优先冲抵该拒付产生的未清 `clawbacks`（贷记 `CLAWBACK_RECEIVABLE`），余款退回 `MERCHANT:{m}:PAYABLE`。
   - `LOST`：借记 `SYSTEM:DISPUTE_HOLD:{currency}`，贷记 `EXTERNAL:SCHEME_LOSS:{currency}`。

### M5：三方对账引擎与差异分类调账建议（`payclear/reconciliation.py`）
实现 `ReconciliationEngine(conn, ledger)`：
1. `parse_statement_csv(csv_path) -> list[dict]`：解析银行/通道对账单 CSV（字段：`external_tx_id,instruction_ref,merchant_id,currency,amount_minor,value_date,status`）。
2. `reconcile_batch(run_id, batch_id, external_rows, fx_tolerance_minor=2, now_utc=None) -> dict`：
   - 核对三方数据：① 清分批次账本出款总额、② `settlement_instructions`（`SETTLED`）、③ `external_rows`。
   - 确定性分类全部记录：
     - `MATCHED`（指令号、币种、金额完全一致且唯一）
     - `FX_DRIFT`（指令涉及 FX 兑换 `fx_involved=1`，币种一致且 `0 < |actual - expected| <= fx_tolerance_minor`）
     - `AMOUNT_MISMATCH`（指令号存在但金额差异超容差或非 FX 偏差或币种不一致）
     - `MISSING_IN_BANK`（内部已结算指令在银行对账单缺失）
     - `UNEXPECTED_BANK_TX`（银行对账单中出现未知指令号）
     - `DUPLICATE_SETTLEMENT`（同一指令号在银行对账单中重复出现 `>= 2` 次，第 2 次及以后标记为重复结算）
   - 为每一条非 `MATCHED` 差异生成结构化双分录调账建议（`adjustment_proposals`），落库 `reconciliation_runs` / `reconciliation_items`，写入 `RECONCILIATION_COMPLETED` 审计事件，并输出确定性 SHA-256 `reconciliation_digest`。

### M6：统一向后兼容 CLI 与存量数据库原地迁移（`payclear/cli.py` + `/app/data/legacy_prod.db`）
1. 演进 `payclear/cli.py`：保留 v1 子命令（`balance`, `capture`, `settle-gross`），新增 JSON 输出子命令：
   - `migrate --db <path>`
   - `balance --db <path> --account <acc> [--currency USD]`
   - `fx-quote --db <path> --quote-id <id> --base <ccy> --quote <ccy> --mid-rate <dec> --spread-bps <int> --ttl <sec> --now <iso>`
   - `capture-v2 --db <path> --payment-id <id> --merchant <m> --amount <int> --currency <ccy> --captured-at <iso> --idempotency-key <k> [--platform-fee-bps ...] [--rail-fee-bps ...] [--reserve-bps ...] [--reserve-hold-days ...] [--settlement-ccy ...] [--fx-quote-id ...] [--splits-json ...]`
   - `clear-batch --db <path> --batch-id <id> --batch-date <YYYY-MM-DD> --currency <ccy> --now <iso> [--simulate-fail-after <int>]`
   - `retry-batch --db <path> --batch-id <id> --now <iso>`
   - `refund --db <path> --refund-id <id> --payment-id <id> --amount <int> --idempotency-key <k> [--refund-platform-fee] --now <iso>`
   - `dispute-open --db <path> --dispute-id <id> --payment-id <id> --amount <int> --reason <str> --fee <int> --idempotency-key <k> --now <iso>`
   - `dispute-resolve --db <path> --dispute-id <id> --outcome <WON|LOST> --idempotency-key <k> [--refund-fee] --now <iso>`
   - `reconcile --db <path> --run-id <id> --batch-id <id> --statement-csv <path> [--fx-tolerance <int>] --now <iso>`
   - `verify-audit --db <path>`
2. 对 `/app/data/legacy_prod.db` 执行原地迁移，确保所有 18 笔历史交易、10 笔历史出款及全部账户 USD 余额**零偏差保留**且审计链校验通过。

---

## 3. 核心返回结构与边界约定（Contract Appendix）

为消除字段命名歧义，各模块返回字典需包含以下规范键名（允许附带额外诊断字段）：

- **`db.migrate_db(conn)`**：`{"migrated": bool, "schema_version": 2, "applied_at": str, "legacy_payments_preserved": int}`。
- **`LedgerService.verify_audit_chain()`**：`{"valid": True, "event_count": int, "head_hash": str}`（空链时 `head_hash = "0"*64`；若任何记录 `seq` 不连续、`prev_hash` 断链或重算 `event_hash` 不匹配（含末条 head 事件）须抛出 `AuditIntegrityError`）。注意 `LedgerService` 需同时兼容未迁移的 v1 库与迁移后的 v2 库。
- **`FxEngine.create_quote(...)`**：`{"quote_id", "base_ccy", "quote_ccy", "mid_rate", "spread_bps", "effective_rate", "created_at", "expires_at", "status"}`。
- **`FxEngine.execute_conversion(...)`**：`{"quote_id", "entry_id", "base_ccy", "quote_ccy", "amount_base_minor", "gross_quote_minor", "net_quote_minor", "spread_fee_minor"}`。
- **`ClearingService.capture_payment_v2(...)`**：`{"payment_id", "merchant_id", "currency", "settlement_ccy", "amount_minor", "platform_fee_minor", "rail_fee_minor", "reserve_hold_minor", "net_merchant_minor", "clearing_date", "fx_converted": bool, "splits": [{"merchant_id", "bps", "amount_minor"}], "status"}`。跨币种收单仅对主商户份额执行锁汇转换；保证金与子商户分润按原收单币种计算。
- **`ClearingService.run_clearing_batch(...)` / `retry_clearing_batch(...)`**：`{"batch_id", "batch_date", "currency", "status", "gross_inflow_minor", "gross_outflow_minor", "net_payout_minor", "item_count", "instruction_count", "instructions": [{"instruction_ref", "merchant_id", "currency", "amount_minor", "gross_inflow_minor", "gross_outflow_minor", "item_count", "fx_involved": bool, "status", "entry_id"}]}`。切日后次日才生效的 v2 付款（`clearing_date > batch_date`）及存量 v1 未结算付款余额必须在当期轧差批次中严格保留、不得提前出款。
- **`DisputeEngine.process_refund(...)`**：按原收单币种入账，返回 `{"refund_id", "payment_id", "merchant_id", "currency", "amount_minor", "fee_refund_minor", "reserve_release_minor", "clawback_created_minor", "entry_id"}`。
- **`DisputeEngine.open_chargeback(...)` / `resolve_chargeback(...)`**：分别返回 `{"dispute_id", "payment_id", "merchant_id", "currency", "amount_minor", "dispute_fee_minor", "from_reserve_minor", "from_payable_minor", "clawback_created_minor", "status", "entry_id"}` 与 `{"dispute_id", "status", "outcome", "entry_id"}`。
- **`ReconciliationEngine.reconcile_batch(...)`**：返回 `{"run_id", "batch_id", "currency", "internal_ledger_consistent": bool, "three_way_balanced": bool, "counts": {"MATCHED", "FX_DRIFT", "AMOUNT_MISMATCH", "MISSING_IN_BANK", "UNEXPECTED_BANK_TX", "DUPLICATE_SETTLEMENT"}, "matched_count": int, "discrepancy_count": int, "items": [...], "adjustment_proposals": [{"instruction_ref", "classification", "lines": [...]}], "reconciliation_digest": "<64-hex-sha256>"}`；每条调账建议的 `lines` 必须自身满足借贷平衡。

---

## 4. 验收标准与约束

- 严禁修改 `/app/tests_legacy/test_legacy_v1.py` 或破坏 v1 兼容性。
- 严禁依赖外部网络或未安装的第三方库（仅使用 Python 3.12 标准库及环境预装包）。
- 全部金额计算必须精确到整数最小货币单位，所有币种试算平衡必须恒为 `0`。
- 完成演进后，请确认 `pytest -q /app/tests_legacy` 全部通过且 `/app/data/legacy_prod.db` 已成功迁移并通过 `verify-audit`。
