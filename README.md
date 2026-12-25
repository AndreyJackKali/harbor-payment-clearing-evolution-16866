# PayClear v1 → v2: Payment Clearing & Settlement Cross-Module Evolution (Harbor Benchmark)

> **Task ID**: `payclear-cross-module-evolution-07854`  
> **Domain**: Payment Clearing & Settlement (`支付清结算`)  
> **Task Type**: Cross-Module Feature Evolution (`跨模块功能演进` / Ultra Long Horizon)  
> **Difficulty**: Hard (`困难`)  
> **Format**: Harbor v1.0 (`task.toml`, `instruction.md`, `environment/`, `solution/`, `tests/`)  
> **License**: Apache-2.0 (explicit grant for AI model training, evaluation, and derivative modification — see [PROVENANCE_AND_LICENSE.md](PROVENANCE_AND_LICENSE.md))

---

## Overview

This self-contained Harbor benchmark environment reproduces a real industrial **payment clearing & settlement** cross-module evolution: evolving a live, single-currency USD gross-settlement engine (`PayClear v1`, 12 passing legacy regression tests + pre-seeded synthetic production SQLite database `/app/data/legacy_prod.db`) **in-place** into `PayClear v2` across 6 tightly coupled modules while maintaining 100% v1 backwards compatibility:

| Milestone | Scope & Touched Modules | Core Financial / Systems Invariants |
|---|---|---|
| **M1** | Multi-Currency Double-Entry Ledger, Payload-Checked Idempotency & SHA-256 Audit Chain (`models.py`, `db.py`, `ledger.py`) | Per-currency zero-sum conservation (`trial_balance == {ccy: 0}`), `ROUND_HALF_EVEN` integer minor units, payload-hash conflict detection (`IdempotencyConflictError`), tamper-evident SHA-256 hash chain, idempotent v1→v2 SQLite migration |
| **M2** | Multi-Currency FX Quote Lock & Clearing Bridge (`fx_engine.py`, `ledger.py`) | Exact `Decimal` minor-unit exponent scaling (e.g. USD 2dp → JPY 0dp), strict TTL expiry & single-use lock (`ExpiredQuoteError`), atomic multi-currency entry via `SYSTEM:FX_CLEARING:{ccy}` & `SYSTEM:FX_SPREAD_FEE:{ccy}` |
| **M3** | Business-Day Cut-off, Split Waterfall, Multilateral Netting & Crash-Recovery Retry (`clearing.py`, `fx_engine.py`, `ledger.py`) | 16:00:00Z UTC cut-off + weekend/holiday rollover, zero-penny-loss fee/reserve/sub-merchant split waterfall, strict withholding of post-cutoff & legacy v1 balances, per-merchant netting compression, crash-safe `PARTIAL_FAILED -> retry_clearing_batch` with zero double payout |
| **M4** | Rolling Reserve Maturity, Partial Refunds, Chargeback Lifecycle & Cross-Cycle Clawback (`disputes.py`, `clearing.py`, `ledger.py`) | Cumulative `OverRefundError`, synchronized `reserve_holds` draw (preventing phantom releases), reserve → payable → `CLAWBACK_RECEIVABLE` waterfall, automatic cross-cycle clawback offset in M3 batches, `OPEN -> WON | LOST` state machine |
| **M5** | Three-Way External Bank Statement Reconciliation & Discrepancy Adjustments (`reconciliation.py`, `clearing.py`, `fx_engine.py`, `ledger.py`) | Internal ledger ↔ settled instructions ↔ external bank CSV 3-way verification; deterministic classification of all 6 states (`MATCHED`, `FX_DRIFT`, `AMOUNT_MISMATCH`, `MISSING_IN_BANK`, `UNEXPECTED_BANK_TX`, `DUPLICATE_SETTLEMENT`) with balanced adjustment proposals & SHA-256 digest |
| **M6** | Unified Backwards-Compatible CLI & Live Legacy DB Migration (`cli.py`, `data/legacy_prod.db`) | Complete JSON CLI for all v1 + v2 operations; `/app/data/legacy_prod.db` upgraded in-place preserving all 18 historical v1 payments and exact cent balances |

---

## Repository Structure

```text
.
├── task.toml                       # Harbor v1.0 configuration (separate no-network verifier)
├── instruction.md                  # Full bilingual agent specification (zero solution leakage)
├── LICENSE                         # Apache-2.0
├── PROVENANCE_AND_LICENSE.md       # Originality, dependency audit, AI training/eval grant
├── environment/
│   ├── Dockerfile                  # Deterministic python:3.12-slim sandbox
│   ├── requirements.txt            # pytest==8.3.4 (zero third-party runtime deps)
│   └── app/                        # Pre-evolution v1 baseline + seed_legacy.py + 12 v1 tests
├── solution/
│   └── solve.sh                    # Oracle reference evolution script (v1 -> v2 + live migration)
├── tests/
│   ├── test.sh                     # Harbor verifier entrypoint -> /logs/verifier/reward.txt
│   └── test_outputs.py             # 15 deep cross-module v2 tests (+ 12 v1 legacy = 27 total)
├── milestones/
│   ├── milestones.json             # Structured M1..M6 metadata & invariants
│   ├── dependency_graph.mmd        # Mermaid DAG
│   ├── DEPENDENCY_GRAPH.md         # Cross-module coupling analysis + ASCII DAG
│   ├── run_checkpoints.py          # Automated M1..M6 checkpoint runner with telemetry
│   └── checkpoints/check_m1..m6.py # Standalone milestone verifiers
└── audit/
    ├── run_mutation_tests.py       # Automated 24-mutant semantic mutation harness
    ├── mutation_report.json        # Measured mutation testing results
    ├── mutation_report.md          # Human-readable mutation kill table
    ├── anti_cheat_check.py         # Automated 7-check leakage & anti-gaming auditor
    ├── anti_cheat_audit.json       # Machine-readable audit results
    ├── anti_cheat_audit.md         # Anti-cheat audit report
    ├── checkpoints_oracle_output.json
    ├── model_trial_log.json        # Blind pre-delivery model trial telemetry (timestamps/wait/tokens)
    └── model_trial_report.md       # Blind pre-delivery model trial analysis
```

---

## Verified Quality Gates (All Measured Locally in `--network none` Docker)

| Acceptance Gate | Measured Result | Artifact / Evidence |
|---|---|---|
| **NOP / Empty Submission** | **FAIL (`reward = 0`)** — `12/12` v1 legacy pass, `15/15` v2 tests fail | `tests/test.sh`, `tests/test_outputs.py` |
| **Oracle Reference Solution (`solution/solve.sh`)** | **PASS (`reward = 1`)** — `27/27` tests pass (`12` v1 + `15` v2), deterministic `audit_head_hash = 21036362...` | `solution/solve.sh` |
| **Mutation Testing (24 Semantic Mutants, M1–M5)** | **24/24 KILLED (100.00%)** | `audit/run_mutation_tests.py`, `audit/mutation_report.json`, `audit/mutation_report.md` |
| **Milestone Checkpoints (M1–M6)** | **6/6 PASSED** (~400–460ms each) | `milestones/milestones.json`, `milestones/dependency_graph.mmd`, `milestones/run_checkpoints.py`, `audit/checkpoints_oracle_output.json` |
| **Pre-Delivery Blind Model Trial (`gemini-4-neon-xhigh`, 147s)** | **17/27 tests, 2/6 milestones (M1/M2 PASS, M3–M6 unreached → `reward = 0`)**; spec Contract Appendix refined from trial friction | `audit/model_trial_log.json`, `audit/model_trial_report.md` |
| **Anti-Cheat & Leakage Audit** | **7/7 PASS (`AC-01`..`AC-07`)** — zero solution/grader leakage, zero PII/secrets, stub reward `0`, deterministic | `audit/anti_cheat_check.py`, `audit/anti_cheat_audit.json`, `audit/anti_cheat_audit.md` |
| **Provenance & AI Training/Eval License** | **Apache-2.0**, 100% synthetic original reconstruction, explicit AI training/eval/derivative grant | `LICENSE`, `PROVENANCE_AND_LICENSE.md` |

---

## Quick Reproducibility Verification (Docker, Offline `--network none`)

```bash
# 1. Build reproducible baseline container
docker build -t harbor-payclear-16866:test environment/

# 2. Verify empty / nop submission FAILS (12 legacy pass, 15 v2 fail -> reward = 0)
docker run --rm --network none -v "$(pwd)/tests:/tests:ro" harbor-payclear-16866:test \
  bash -lc 'bash /tests/test.sh && cat /logs/verifier/reward.txt'

# 3. Verify oracle reference solution PASSES (27/27 pass -> reward = 1)
docker run --rm --network none \
  -v "$(pwd)/solution:/solution:ro" -v "$(pwd)/tests:/tests:ro" harbor-payclear-16866:test \
  bash -lc 'bash /solution/solve.sh && bash /tests/test.sh && cat /logs/verifier/reward.txt'

# 4. Run all M1..M6 milestone checkpoints
docker run --rm --network none \
  -v "$(pwd)/solution:/solution:ro" -v "$(pwd)/milestones:/milestones:ro" harbor-payclear-16866:test \
  bash -lc 'bash /solution/solve.sh >/dev/null && python3 /milestones/run_checkpoints.py'

# 5. Run 24-mutant semantic mutation test suite
docker run --rm --network none \
  -v "$(pwd)/solution:/solution:ro" -v "$(pwd)/tests:/tests:ro" -v "$(pwd)/audit:/audit" harbor-payclear-16866:test \
  bash -lc 'bash /solution/solve.sh >/dev/null && python3 /audit/run_mutation_tests.py /app /tests /audit/mutation_report.json /audit/mutation_report.md'
```
