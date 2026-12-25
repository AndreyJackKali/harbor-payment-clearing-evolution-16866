# Milestone Breakdown & Cross-Module Dependency Graph

## Why This Task Is Genuinely Cross-Module Coupled (Not Artificially Stretched)

Every milestone M2–M6 depends structurally on data schemas, financial conservation invariants, and state transitions introduced in earlier modules:

```text
                       +-----------------------------------------+
                       | M1: Multi-Currency Ledger, Idempotency  |
                       |     & SHA-256 Audit Hash Chain          |
                       |   (models.py, db.py, ledger.py)         |
                       +----------+--------+---------+-----------+
                                  |        |         |
                 +----------------+        |         +------------------+
                 v                         |                            v
   +---------------------------+           |           +-------------------------------+
   | M2: FX Quote Lock &       |           |           |                               |
   |     Clearing Bridge       |           |           |                               |
   |     (fx_engine.py)        |           |           |                               |
   +-------------+-------------+           |           |                               |
                 |                         v           |                               |
                 +-------------> +---------------------+-------------------+           |
                 |               | M3: Business-Day Cutoff, Split Waterfall |          |
                 |               |     Multilateral Netting & Crash Retry   |          |
                 |               |     (clearing.py)                        |          |
                 |               +-----------+--------------------+---------+          |
                 |                           |                    |                    |
                 |                           v                    v                    v
                 |     +-----------------------------+   +-------------------------------+
                 |     | M4: Reserve Draw, Refunds,  |   | M5: Three-Way Reconciliation  |
                 +---->|     Chargebacks & Clawbacks |   |     & Anomaly Adjustments     |
                       |     (disputes.py)           |   |     (reconciliation.py)       |
                       +-------------+---------------+   +---------------+---------------+
                                     |                                   |
                                     +-----------------+-----------------+
                                                       v
                                     +-----------------------------------+
                                     | M6: Unified CLI & In-Place Live   |
                                     |     Legacy DB Migration (cli.py)  |
                                     +-----------------------------------+
```

### Real Bidirectional / Transitive Coupling Highlights
1. **M2 ↔ M3 ↔ M5 (`fx_involved` propagation)**: Cross-currency capture (`M3`) consumes a locked FX quote (`M2`), records `fx_converted=1` on the payment, propagates `fx_involved=1` into the netted `settlement_instruction` (`M3`), and unlocks bounded `FX_DRIFT` tolerance during bank statement reconciliation (`M5`).
2. **M3 ↔ M4 (`reserve_holds` & `clawbacks` loop)**: `capture_payment_v2` (`M3`) creates maturing `reserve_holds`; `process_refund` and `open_chargeback` (`M4`) atomically draw from `reserve_holds` (preventing M3 from double-releasing drawn reserves!) and emit `OPEN` `clawbacks` on deficit; the next `run_clearing_batch` (`M3`) automatically offsets those `clawbacks` before calculating net outbound payouts!
3. **M1 ↔ M6 (Live Legacy DB Preservation)**: `migrate_db` (`M1`) upgrades `/app/data/legacy_prod.db` in-place while `run_clearing_batch` (`M3`) protects unsettled legacy `version=1` balances so v1 `settle_gross` and v2 netted clearing coexist safely without balance corruption.

## Checkpoints
Run all 6 milestone checkpoints in sequence with:
```bash
python milestones/run_checkpoints.py
```
Each checkpoint script (`milestones/checkpoints/check_m1.py` .. `check_m6.py`) can also be executed standalone and returns exit code `0` on pass with structured JSON telemetry.
