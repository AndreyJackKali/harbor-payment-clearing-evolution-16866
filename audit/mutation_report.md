# Mutation Testing Report (Acceptance Criterion #3)

- **Generated (UTC)**: `2026-12-25T13:29:23Z`
- **Total Semantic Mutants**: `24` (spanning M1–M5 across all core modules)
- **Killed**: `24` / `24` (**100.00%** mutation kill score)
- **Survived**: `0`
- **Runtime**: `106.92s`

| ID | Milestone | File | Mutation Description | Status | Killed By (Sample) |
|---|---|---|---|---|---|
| MUT-01 | M1 | `payclear/models.py` | Use ROUND_HALF_UP instead of banker's rounding (ROUND_HALF_EVEN) | **KILLED** | `test_m1_models_currency_and_bankers_rounding, test_m2_fx_conversion_minor_unit_exponent_and_clearing_bridge` |
| MUT-02 | M1 | `payclear/models.py` | Set JPY minor units to 2 instead of 0 (breaks FX exponent scaling) | **KILLED** | `test_m1_models_currency_and_bankers_rounding, test_m2_fx_conversion_minor_unit_exponent_and_clearing_bridge` |
| MUT-03 | M1 | `payclear/ledger.py` | Disable per-currency zero-sum balance check (allow cross-currency imbalance) | **KILLED** | `test_m1_per_currency_zero_sum_and_imbalance_rejection` |
| MUT-04 | M1 | `payclear/ledger.py` | Disable payload_hash conflict check on reused idempotency_key | **KILLED** | `test_m1_idempotency_replay_and_payload_conflict` |
| MUT-05 | M1 | `payclear/ledger.py` | Skip audit hash recomputation inside verify_audit_chain() | **KILLED** | `test_m1_audit_hash_chain_tamper_detection` |
| MUT-06 | M1 | `payclear/db.py` | Drop idempotency check in migrate_db (re-run migration twice) | **KILLED** | `test_m1_migration_preserves_legacy_v1_balances_and_is_idempotent, test_m6_cli_end_to_end_cross_module_workflow` |
| MUT-07 | M2 | `payclear/fx_engine.py` | Drop minor-unit exponent scaling (10**(quote-base)) in FX conversion | **KILLED** | `test_m2_fx_conversion_minor_unit_exponent_and_clearing_bridge` |
| MUT-08 | M2 | `payclear/fx_engine.py` | Invert FX spread direction (add spread instead of subtracting) | **KILLED** | `test_m2_fx_conversion_minor_unit_exponent_and_clearing_bridge, test_m2_fx_expired_and_single_use_rejected` |
| MUT-09 | M2 | `payclear/fx_engine.py` | Skip FX quote TTL expiration check | **KILLED** | `test_m2_fx_expired_and_single_use_rejected` |
| MUT-10 | M2 | `payclear/fx_engine.py` | Allow consumed single-use FX quote to be reused by a different idempotency_key | **KILLED** | `test_m2_fx_expired_and_single_use_rejected` |
| MUT-11 | M3 | `payclear/clearing.py` | Treat 16:00:00Z exact cutoff as after-cutoff (off-by-one boundary) | **KILLED** | `test_m3_business_day_cutoff_and_holiday_rollover` |
| MUT-12 | M3 | `payclear/clearing.py` | Ignore configured holiday dates in _is_business_day | **KILLED** | `test_m3_business_day_cutoff_and_holiday_rollover` |
| MUT-13 | M3 | `payclear/clearing.py` | Truncate sub-merchant split share instead of round_half_even | **KILLED** | `test_m3_split_waterfall_zero_penny_loss_and_multilateral_netting` |
| MUT-14 | M3 | `payclear/clearing.py` | Fail to withhold post-cutoff future clearing_date payments during batch netting | **KILLED** | `test_m3_split_waterfall_zero_penny_loss_and_multilateral_netting` |
| MUT-15 | M3 | `payclear/clearing.py` | Skip maturing reserve_holds release in run_clearing_batch | **KILLED** | `test_m3_split_waterfall_zero_penny_loss_and_multilateral_netting` |
| MUT-16 | M3 | `payclear/clearing.py` | Skip clawback offset deduction in run_clearing_batch | **KILLED** | `test_m4_partial_refunds_over_refund_and_cross_cycle_clawback` |
| MUT-17 | M3 | `payclear/clearing.py` | Ignore simulate_fail_after crash-recovery boundary in _execute_pending_instructions | **KILLED** | `test_m3_crash_recovery_partial_batch_retry_no_double_payout` |
| MUT-18 | M4 | `payclear/disputes.py` | Disable cumulative OverRefundError guard | **KILLED** | `test_m4_partial_refunds_over_refund_and_cross_cycle_clawback` |
| MUT-19 | M4 | `payclear/disputes.py` | Do not release proportional reserve holdback during partial refund | **KILLED** | `test_m4_partial_refunds_over_refund_and_cross_cycle_clawback` |
| MUT-20 | M4 | `payclear/disputes.py` | Allow resolving an already-resolved chargeback (broken state machine) | **KILLED** | `test_m4_chargeback_won_and_lost_lifecycle` |
| MUT-21 | M4 | `payclear/disputes.py` | Skip clawback offset reversal when chargeback outcome is WON | **KILLED** | `test_m4_chargeback_won_and_lost_lifecycle` |
| MUT-22 | M5 | `payclear/reconciliation.py` | Misclassify FX_DRIFT within tolerance as AMOUNT_MISMATCH | **KILLED** | `test_m5_three_way_reconciliation_all_classifications` |
| MUT-23 | M5 | `payclear/reconciliation.py` | Ignore duplicate external settlement rows (drop DUPLICATE_SETTLEMENT detection) | **KILLED** | `test_m5_three_way_reconciliation_all_classifications` |
| MUT-24 | M5 | `payclear/reconciliation.py` | Skip MISSING_IN_BANK classification when settled instruction is absent from bank CSV | **KILLED** | `test_m5_three_way_reconciliation_all_classifications` |
