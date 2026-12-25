"""Harbor Verifier Suite for PayClear v1 -> v2 Cross-Module Feature Evolution (M1..M6)."""

from __future__ import annotations

import csv
import json
import sqlite3
import subprocess
import sys
from decimal import Decimal
from pathlib import Path

import pytest


def _v2_conn(tmp_path: Path, name: str = "test_v2.db"):
    from payclear.db import init_v2_db

    return init_v2_db(tmp_path / name, now_utc="2026-12-20T00:00:00Z")


# ==============================================================================
# M1: Multi-Currency Double-Entry Ledger, Idempotency Conflict & Audit Hash Chain
# ==============================================================================


def test_m1_models_currency_and_bankers_rounding():
    from payclear.models import CURRENCY_MINOR_UNITS, round_half_even

    assert CURRENCY_MINOR_UNITS["USD"] == 2
    assert CURRENCY_MINOR_UNITS["JPY"] == 0
    assert CURRENCY_MINOR_UNITS["EUR"] == 2
    assert CURRENCY_MINOR_UNITS["CNY"] == 2
    # Banker's rounding (ROUND_HALF_EVEN): 2.5 -> 2, 3.5 -> 4
    assert round_half_even(Decimal("2.5")) == 2
    assert round_half_even(Decimal("3.5")) == 4
    assert round_half_even(Decimal("4.5")) == 4
    assert round_half_even(Decimal("5.5")) == 6


def test_m1_per_currency_zero_sum_and_imbalance_rejection(tmp_path):
    from payclear.ledger import LedgerService
    from payclear.models import LedgerImbalanceError

    conn = _v2_conn(tmp_path)
    try:
        ledger = LedgerService(conn)
        # Valid multi-currency balanced entry
        eid = ledger.post_entry(
            "k-bal-1",
            "TEST_MULTI",
            "R1",
            [
                {"account_id": "A", "currency": "USD", "side": "DEBIT", "amount": 1000},
                {"account_id": "B", "currency": "USD", "side": "CREDIT", "amount": 1000},
                {"account_id": "C", "currency": "JPY", "side": "DEBIT", "amount": 15000},
                {"account_id": "D", "currency": "JPY", "side": "CREDIT", "amount": 15000},
            ],
            now_utc="2026-12-20T01:00:00Z",
        )
        assert eid
        assert ledger.trial_balance() == {"JPY": 0, "USD": 0}
        assert ledger.get_balances_by_currency("B") == {"USD": 1000}

        # Reject cross-currency imbalance even if raw integer totals match!
        with pytest.raises(LedgerImbalanceError):
            ledger.post_entry(
                "k-bad-ccy",
                "BAD",
                "R2",
                [
                    {"account_id": "A", "currency": "USD", "side": "DEBIT", "amount": 500},
                    {"account_id": "B", "currency": "EUR", "side": "CREDIT", "amount": 500},
                ],
            )
        # Reject single-line, zero, negative, float, bool
        with pytest.raises(LedgerImbalanceError):
            ledger.post_entry("k-bad-1", "BAD", "R3", [{"account_id": "A", "currency": "USD", "side": "DEBIT", "amount": 100}])
        with pytest.raises(LedgerImbalanceError):
            ledger.post_entry(
                "k-bad-float",
                "BAD",
                "R4",
                [
                    {"account_id": "A", "currency": "USD", "side": "DEBIT", "amount": 10.5},
                    {"account_id": "B", "currency": "USD", "side": "CREDIT", "amount": 10.5},
                ],
            )
    finally:
        conn.close()


def test_m1_idempotency_replay_and_payload_conflict(tmp_path):
    from payclear.ledger import LedgerService
    from payclear.models import IdempotencyConflictError

    conn = _v2_conn(tmp_path)
    try:
        ledger = LedgerService(conn)
        lines = [
            {"account_id": "EXTERNAL:ACQUIRER:USD", "currency": "USD", "side": "DEBIT", "amount": 2500},
            {"account_id": "MERCHANT:M1:PAYABLE", "currency": "USD", "side": "CREDIT", "amount": 2500},
        ]
        e1 = ledger.post_entry("idem-1", "CAP", "P1", lines, now_utc="2026-12-20T01:00:00Z")
        before_audit = ledger.verify_audit_chain()["event_count"]
        # Exact replay (even with reversed line ordering!) returns same entry_id & no duplicate posting
        e2 = ledger.post_entry("idem-1", "CAP", "P1", list(reversed(lines)), now_utc="2026-12-20T01:01:00Z")
        assert e1 == e2
        assert ledger.get_balance("MERCHANT:M1:PAYABLE", "USD") == 2500
        assert ledger.verify_audit_chain()["event_count"] == before_audit

        # Reusing same idempotency_key with altered amount MUST raise IdempotencyConflictError
        bad_lines = [
            {"account_id": "EXTERNAL:ACQUIRER:USD", "currency": "USD", "side": "DEBIT", "amount": 2600},
            {"account_id": "MERCHANT:M1:PAYABLE", "currency": "USD", "side": "CREDIT", "amount": 2600},
        ]
        with pytest.raises(IdempotencyConflictError):
            ledger.post_entry("idem-1", "CAP", "P1", bad_lines)
    finally:
        conn.close()


def test_m1_audit_hash_chain_tamper_detection(tmp_path):
    from payclear.ledger import LedgerService
    from payclear.models import AuditIntegrityError

    conn = _v2_conn(tmp_path)
    try:
        ledger = LedgerService(conn)
        for i in range(3):
            ledger.post_entry(
                f"k-{i}",
                "TEST",
                f"R-{i}",
                [
                    {"account_id": "A", "currency": "USD", "side": "DEBIT", "amount": 100 + i},
                    {"account_id": "B", "currency": "USD", "side": "CREDIT", "amount": 100 + i},
                ],
                now_utc="2026-12-20T01:00:00Z",
            )
        chk = ledger.verify_audit_chain()
        assert chk["valid"] is True
        assert chk["event_count"] == 4  # 1 migration + 3 entries

        # Tamper with the HEAD (last) event's payload_hash — MUST be caught by event_hash recomputation!
        orig_head_ph = conn.execute("SELECT payload_hash FROM audit_events WHERE seq = 4").fetchone()[0]
        conn.execute("UPDATE audit_events SET payload_hash = 'tampered_head' WHERE seq = 4")
        conn.commit()
        with pytest.raises(AuditIntegrityError):
            ledger.verify_audit_chain()

        # Restore head and tamper with mid-chain event 2 -> MUST also be caught!
        conn.execute("UPDATE audit_events SET payload_hash = ? WHERE seq = 4", (orig_head_ph,))
        conn.execute("UPDATE audit_events SET payload_hash = 'deadbeef' WHERE seq = 2")
        conn.commit()
        with pytest.raises(AuditIntegrityError):
            ledger.verify_audit_chain()
    finally:
        conn.close()


def test_m1_migration_preserves_legacy_v1_balances_and_is_idempotent(tmp_path):
    from payclear.clearing import ClearingService
    from payclear.db import init_v1_db, migrate_db
    from payclear.ledger import LedgerService

    db_path = tmp_path / "mig.db"
    conn = init_v1_db(db_path)
    try:
        svc = ClearingService(conn)
        svc.capture_payment("L1", "M1", 10000, fee_bps=250, created_at="2026-12-10T10:00:00Z")
        svc.capture_payment("L2", "M1", 20000, fee_bps=250, created_at="2026-12-10T11:00:00Z")
        svc.settle_gross("L1", created_at="2026-12-10T12:00:00Z")

        pre_m1 = svc.ledger.get_balance("MERCHANT:M1:PAYABLE")
        pre_fee = svc.ledger.get_balance("SYSTEM:PLATFORM_FEE:USD")
        pre_bank = svc.ledger.get_balance("EXTERNAL:BANK:USD")

        m1 = migrate_db(conn, now_utc="2026-12-20T00:00:00Z")
        assert m1["migrated"] is True
        assert m1["legacy_payments_preserved"] == 2

        m2 = migrate_db(conn, now_utc="2026-12-20T00:05:00Z")
        assert m2["migrated"] is False

        ledger = LedgerService(conn)
        assert ledger.get_balance("MERCHANT:M1:PAYABLE", "USD") == pre_m1 == 19500
        assert ledger.get_balance("SYSTEM:PLATFORM_FEE:USD", "USD") == pre_fee == 750
        assert ledger.get_balance("EXTERNAL:BANK:USD", "USD") == pre_bank == 9750
        assert ledger.trial_balance() == {"USD": 0}
        assert ledger.verify_audit_chain()["event_count"] == 1
    finally:
        conn.close()


# ==============================================================================
# M2: Multi-Currency FX Quote Lock & Per-Currency Clearing Bridge
# ==============================================================================


def test_m2_fx_conversion_minor_unit_exponent_and_clearing_bridge(tmp_path):
    from payclear.fx_engine import FxEngine
    from payclear.ledger import LedgerService

    conn = _v2_conn(tmp_path)
    try:
        ledger = LedgerService(conn)
        fx = FxEngine(conn, ledger)
        # USD (2 decimals) -> JPY (0 decimals): $100.00 (10000 cents) @ 155.50 mid, 100 bps spread
        # gross JPY = 100.00 * 155.50 = 15550; eff = 155.50 * 0.99 = 153.945 -> 15394.5 -> 15394 (banker's rounding!)
        assert fx.convert_minor(10000, "USD", "JPY", "155.50") == 15550
        assert fx.convert_minor(10000, "USD", "JPY", "153.945") == 15394

        q = fx.create_quote("Q-USD-JPY-1", "USD", "JPY", "155.50", spread_bps=100, ttl_seconds=300, now_utc="2026-12-20T10:00:00Z")
        assert q["status"] == "OPEN"

        # Seed merchant USD payable
        ledger.post_entry(
            "seed-usd", "SEED", "S1",
            [
                {"account_id": "EXTERNAL:ACQUIRER:USD", "currency": "USD", "side": "DEBIT", "amount": 10000},
                {"account_id": "MERCHANT:M1:PAYABLE", "currency": "USD", "side": "CREDIT", "amount": 10000},
            ],
            now_utc="2026-12-20T10:00:00Z",
        )
        res = fx.execute_conversion(
            "Q-USD-JPY-1", "MERCHANT:M1:PAYABLE", "MERCHANT:M1:PAYABLE", 10000, "fx-idem-1", now_utc="2026-12-20T10:02:00Z"
        )
        assert res["gross_quote_minor"] == 15550
        assert res["net_quote_minor"] == 15394
        assert res["spread_fee_minor"] == 156

        assert ledger.get_balance("MERCHANT:M1:PAYABLE", "USD") == 0
        assert ledger.get_balance("MERCHANT:M1:PAYABLE", "JPY") == 15394
        assert ledger.get_balance("SYSTEM:FX_SPREAD_FEE:JPY", "JPY") == 156
        assert ledger.get_balance("SYSTEM:FX_CLEARING:USD", "USD") == 10000
        assert ledger.get_balance("SYSTEM:FX_CLEARING:JPY", "JPY") == -15550
        assert ledger.trial_balance() == {"JPY": 0, "USD": 0}

        # Idempotent replay with same key succeeds
        res2 = fx.execute_conversion(
            "Q-USD-JPY-1", "MERCHANT:M1:PAYABLE", "MERCHANT:M1:PAYABLE", 10000, "fx-idem-1", now_utc="2026-12-20T10:02:30Z"
        )
        assert res2["entry_id"] == res["entry_id"]
    finally:
        conn.close()


def test_m2_fx_expired_and_single_use_rejected(tmp_path):
    from payclear.fx_engine import FxEngine
    from payclear.ledger import LedgerService
    from payclear.models import ExpiredQuoteError

    conn = _v2_conn(tmp_path)
    try:
        ledger = LedgerService(conn)
        fx = FxEngine(conn, ledger)
        fx.create_quote("Q-EXP", "EUR", "USD", "1.1000", spread_bps=50, ttl_seconds=60, now_utc="2026-12-20T10:00:00Z")
        with pytest.raises(ExpiredQuoteError):
            fx.execute_conversion("Q-EXP", "A", "B", 1000, "fx-e1", now_utc="2026-12-20T10:01:01Z")

        fx.create_quote("Q-ONCE", "EUR", "USD", "1.1000", spread_bps=50, ttl_seconds=600, now_utc="2026-12-20T10:00:00Z")
        fx.execute_conversion("Q-ONCE", "A", "B", 1000, "fx-o1", now_utc="2026-12-20T10:01:00Z")
        with pytest.raises(ExpiredQuoteError):
            fx.execute_conversion("Q-ONCE", "A", "B", 1000, "fx-o2", now_utc="2026-12-20T10:02:00Z")
    finally:
        conn.close()


# ==============================================================================
# M3: Business-Day Cutoff, Split Waterfall, Multilateral Netting & Crash Retry
# ==============================================================================


def test_m3_business_day_cutoff_and_holiday_rollover():
    from payclear.clearing import add_business_days, effective_clearing_date

    holidays = {"2026-12-25"}  # Friday Christmas
    # Thursday 16:00:00Z -> stays Thursday 2026-12-24
    assert effective_clearing_date("2026-12-24T16:00:00Z", 16, holidays) == "2026-12-24"
    # Thursday 16:00:01Z -> skips Friday holiday + Sat + Sun -> Monday 2026-12-28!
    assert effective_clearing_date("2026-12-24T16:00:01Z", 16, holidays) == "2026-12-28"
    # Saturday -> Monday
    assert effective_clearing_date("2026-12-26T09:00:00Z", 16, holidays) == "2026-12-28"
    # Add 3 business days from Wed Dec 23 -> Thu 24 (1), Mon 28 (2), Tue 29 (3)
    assert add_business_days("2026-12-23", 3, holidays) == "2026-12-29"


def test_m3_split_waterfall_zero_penny_loss_and_multilateral_netting(tmp_path):
    from payclear.clearing import ClearingService

    conn = _v2_conn(tmp_path)
    try:
        svc = ClearingService(conn)
        # Capture 3 payments for M1 (with sub-merchant M_SUB split) and 1 for M2
        # Payment 1: 10001 cents; platform 200bps (200), rail 50bps (50), reserve 1000bps (1000) -> distributable=8751
        # Split M_SUB 3333bps -> round_half_even(8751*0.3333=2916.7083)=2917, primary M1=8751-2917=5834
        c1 = svc.capture_payment_v2(
            "P2-1", "M1", 10001, "USD", "2026-12-21T10:00:00Z", "k-p2-1",
            platform_fee_bps=200, rail_fee_bps=50, reserve_bps=1000, reserve_hold_days=2,
            splits=[{"merchant_id": "M_SUB", "bps": 3333}],
        )
        assert c1["platform_fee_minor"] == 200
        assert c1["rail_fee_minor"] == 50
        assert c1["reserve_hold_minor"] == 1000
        assert c1["splits"][0]["amount_minor"] == 2917
        assert c1["net_merchant_minor"] == 5834
        assert c1["platform_fee_minor"] + c1["rail_fee_minor"] + c1["reserve_hold_minor"] + 2917 + 5834 == 10001

        c2 = svc.capture_payment_v2(
            "P2-2", "M1", 20000, "USD", "2026-12-21T15:59:59Z", "k-p2-2",
            platform_fee_bps=200, rail_fee_bps=50, reserve_bps=1000, reserve_hold_days=2,
        )
        # After cutoff (16:00:01Z) -> clearing_date = 2026-12-22, MUST NOT enter 2026-12-21 batch!
        c3_after = svc.capture_payment_v2(
            "P2-3", "M1", 50000, "USD", "2026-12-21T16:00:01Z", "k-p2-3",
            platform_fee_bps=200, rail_fee_bps=50, reserve_bps=0, reserve_hold_days=0,
        )
        assert c3_after["clearing_date"] == "2026-12-22"

        # Batch on 2026-12-21: wait — P2-3 has already credited M1 payable at capture time;
        # wait let's verify netting compression with another merchant M2 on same day
        svc.capture_payment_v2(
            "P2-4", "M2", 15000, "USD", "2026-12-21T11:00:00Z", "k-p2-4",
            platform_fee_bps=200, rail_fee_bps=50, reserve_bps=1000, reserve_hold_days=2,
        )
        batch = svc.run_clearing_batch("B-20261221", "2026-12-21", "USD", now_utc="2026-12-21T18:00:00Z")
        assert batch["status"] == "SETTLED"
        # 3 merchants (M1, M2, M_SUB) -> exactly 1 netted instruction per merchant!
        refs = {i["merchant_id"]: i for i in batch["instructions"]}
        assert set(refs.keys()) == {"M1", "M2", "M_SUB"}
        # Post-cutoff P2-3 (48750, clearing_date=2026-12-22) MUST NOT be settled on 2026-12-21!
        assert refs["M1"]["amount_minor"] == 5834 + 17500  # 23334 (P2-1 + P2-2 netted into 1 instruction)
        assert refs["M_SUB"]["amount_minor"] == 2917
        assert refs["M2"]["amount_minor"] == 15000 - 300 - 75 - 1500  # 13125
        # Reserve holds created on 2026-12-21 with hold_days=2 mature on 2026-12-23
        assert svc.ledger.get_balance("MERCHANT:M1:RESERVE", "USD") == 3000
        assert svc.ledger.get_balance("MERCHANT:M2:RESERVE", "USD") == 1500
        # M1 still holds the unmatured post-cutoff payable (48750)
        assert svc.ledger.get_balance("MERCHANT:M1:PAYABLE", "USD") == 48750

        # Run batch on 2026-12-23 -> post-cutoff P2-3 (48750) + matured reserves (3000) MUST release and settle!
        b_rel = svc.run_clearing_batch("B-20261223", "2026-12-23", "USD", now_utc="2026-12-23T18:00:00Z")
        assert b_rel["status"] == "SETTLED"
        r_refs = {i["merchant_id"]: i for i in b_rel["instructions"]}
        assert r_refs["M1"]["amount_minor"] == 48750 + 3000
        assert r_refs["M2"]["amount_minor"] == 1500
        assert svc.ledger.get_balance("MERCHANT:M1:RESERVE", "USD") == 0
        assert svc.ledger.get_balance("MERCHANT:M2:RESERVE", "USD") == 0
        assert svc.ledger.get_balance("MERCHANT:M1:PAYABLE", "USD") == 0
        assert svc.ledger.trial_balance() == {"USD": 0}
    finally:
        conn.close()


def test_m3_crash_recovery_partial_batch_retry_no_double_payout(tmp_path):
    from payclear.clearing import ClearingService
    from payclear.models import InvalidStateTransitionError

    conn = _v2_conn(tmp_path)
    try:
        svc = ClearingService(conn)
        for idx, mid in enumerate(["MA", "MB", "MC"], start=1):
            svc.capture_payment_v2(
                f"PF-{idx}", mid, 10000 * idx, "USD", "2026-12-21T10:00:00Z", f"kf-{idx}",
                platform_fee_bps=200, rail_fee_bps=0, reserve_bps=0,
            )

        # Simulate crash after settling 1st instruction (MA settled; MB, MC still PENDING)
        partial = svc.run_clearing_batch(
            "B-CRASH", "2026-12-21", "USD", now_utc="2026-12-21T18:00:00Z", simulate_fail_after=1
        )
        assert partial["status"] == "PARTIAL_FAILED"
        st_map = {i["merchant_id"]: i["status"] for i in partial["instructions"]}
        assert st_map == {"MA": "SETTLED", "MB": "PENDING", "MC": "PENDING"}
        bank_after_partial = svc.ledger.get_balance("EXTERNAL:BANK:USD", "USD")
        assert bank_after_partial == 9800  # Only MA paid!

        # Re-calling run_clearing_batch on PARTIAL_FAILED must fail (must use retry_clearing_batch)
        with pytest.raises(InvalidStateTransitionError):
            svc.run_clearing_batch("B-CRASH", "2026-12-21", "USD", now_utc="2026-12-21T18:05:00Z")

        # Retry completes MB & MC WITHOUT double-paying MA!
        retried = svc.retry_clearing_batch("B-CRASH", now_utc="2026-12-21T18:10:00Z")
        assert retried["status"] == "SETTLED"
        assert all(i["status"] == "SETTLED" for i in retried["instructions"])
        assert svc.ledger.get_balance("EXTERNAL:BANK:USD", "USD") == 9800 + 19600 + 29400
        assert svc.ledger.get_balance("MERCHANT:MA:PAYABLE", "USD") == 0
        assert svc.ledger.get_balance("MERCHANT:MB:PAYABLE", "USD") == 0
        assert svc.ledger.get_balance("MERCHANT:MC:PAYABLE", "USD") == 0

        # Calling retry again on already SETTLED batch is idempotent (no duplicate payout)
        retried2 = svc.retry_clearing_batch("B-CRASH", now_utc="2026-12-21T18:15:00Z")
        assert retried2["status"] == "SETTLED"
        assert svc.ledger.get_balance("EXTERNAL:BANK:USD", "USD") == 58800
        assert svc.ledger.trial_balance() == {"USD": 0}
    finally:
        conn.close()


# ==============================================================================
# M4: Partial Refunds, Over-Refund Rejection, Chargebacks & Cross-Cycle Clawback
# ==============================================================================


def test_m4_partial_refunds_over_refund_and_cross_cycle_clawback(tmp_path):
    from payclear.clearing import ClearingService
    from payclear.disputes import DisputeEngine
    from payclear.models import OverRefundError

    conn = _v2_conn(tmp_path)
    try:
        clr = ClearingService(conn)
        dsp = DisputeEngine(conn, clr.ledger)

        # Capture $100 (10000): platform 200, rail 50, reserve 1000, net payable 8750
        clr.capture_payment_v2(
            "PR-1", "M1", 10000, "USD", "2026-12-21T10:00:00Z", "k-pr1",
            platform_fee_bps=200, rail_fee_bps=50, reserve_bps=1000, reserve_hold_days=5,
        )
        # Settle day 1 -> M1 payable drops to 0, reserve still holds 1000
        clr.run_clearing_batch("B-D1", "2026-12-21", "USD", now_utc="2026-12-21T18:00:00Z")
        assert clr.ledger.get_balance("MERCHANT:M1:PAYABLE", "USD") == 0
        assert clr.ledger.get_balance("MERCHANT:M1:RESERVE", "USD") == 1000

        # Partial refund #1 of 6000 (refund_platform_fee=True -> fee refund 120, merchant need 5880):
        # proportional reserve = 600, payable = 0 -> clawback = 5280!
        r1 = dsp.process_refund("RF-1", "PR-1", 6000, "rk-1", refund_platform_fee=True, now_utc="2026-12-22T10:00:00Z")
        assert r1["fee_refund_minor"] == 120
        assert r1["reserve_release_minor"] == 600
        assert r1["clawback_created_minor"] == 5280
        assert clr.ledger.get_balance("MERCHANT:M1:RESERVE", "USD") == 400
        assert clr.ledger.get_balance("MERCHANT:M1:CLAWBACK_RECEIVABLE", "USD") == -5280

        # Partial refund #2 of 4001 -> exceeds remaining 4000 -> MUST raise OverRefundError!
        with pytest.raises(OverRefundError):
            dsp.process_refund("RF-OVER", "PR-1", 4001, "rk-over", now_utc="2026-12-22T10:05:00Z")

        # Day 2: new payment for M1 of 10000 -> net payable 8750
        clr.capture_payment_v2(
            "PR-2", "M1", 10000, "USD", "2026-12-22T11:00:00Z", "k-pr2",
            platform_fee_bps=200, rail_fee_bps=50, reserve_bps=1000, reserve_hold_days=5,
        )
        # Clearing batch on Day 2 MUST automatically deduct the 5280 clawback from 8750 -> net payout 3470!
        b2 = clr.run_clearing_batch("B-D2", "2026-12-22", "USD", now_utc="2026-12-22T18:00:00Z")
        assert b2["status"] == "SETTLED"
        assert len(b2["instructions"]) == 1
        assert b2["instructions"][0]["amount_minor"] == 8750 - 5280  # 3470
        assert b2["instructions"][0]["gross_outflow_minor"] == 5280
        assert clr.ledger.get_balance("MERCHANT:M1:CLAWBACK_RECEIVABLE", "USD") == 0
        assert clr.ledger.trial_balance() == {"USD": 0}
    finally:
        conn.close()


def test_m4_chargeback_won_and_lost_lifecycle(tmp_path):
    from payclear.clearing import ClearingService
    from payclear.disputes import DisputeEngine
    from payclear.models import InvalidStateTransitionError

    conn = _v2_conn(tmp_path)
    try:
        clr = ClearingService(conn)
        dsp = DisputeEngine(conn, clr.ledger)

        # Payment 1: 10000 -> reserve 1000, payable 8750; settle payable to 0 first
        clr.capture_payment_v2("PCB-1", "M1", 10000, "USD", "2026-12-21T10:00:00Z", "kcb-1")
        clr.run_clearing_batch("B-CB1", "2026-12-21", "USD", now_utc="2026-12-21T18:00:00Z")

        # Open chargeback of 10000 + fee 1500 = 11500 need -> 1000 from reserve, 0 payable, 10500 clawback!
        o1 = dsp.open_chargeback("DSP-1", "PCB-1", 10000, "FRAUD", 1500, "cbk-1", now_utc="2026-12-22T09:00:00Z")
        assert o1["from_reserve_minor"] == 1000
        assert o1["clawback_created_minor"] == 10500
        assert clr.ledger.get_balance("MERCHANT:M1:RESERVE", "USD") == 0
        assert clr.ledger.get_balance("SYSTEM:DISPUTE_HOLD:USD", "USD") == 10000
        assert clr.ledger.get_balance("SYSTEM:DISPUTE_FEE:USD", "USD") == 1500

        # Resolve WON (fee not refunded): 10000 reverses 10000 of the 10500 clawback, leaving 500 clawback!
        w1 = dsp.resolve_chargeback("DSP-1", "WON", "cbres-1", refund_dispute_fee=False, now_utc="2026-12-23T09:00:00Z")
        assert w1["status"] == "WON"
        assert clr.ledger.get_balance("SYSTEM:DISPUTE_HOLD:USD", "USD") == 0
        assert clr.ledger.get_balance("MERCHANT:M1:CLAWBACK_RECEIVABLE", "USD") == -500

        # Re-resolving already WON dispute with new key MUST fail
        with pytest.raises(InvalidStateTransitionError):
            dsp.resolve_chargeback("DSP-1", "LOST", "cbres-2", now_utc="2026-12-23T10:00:00Z")

        # Payment 2 -> chargeback LOST moves principal to EXTERNAL:SCHEME_LOSS:USD
        clr.capture_payment_v2("PCB-2", "M2", 20000, "USD", "2026-12-22T10:00:00Z", "kcb-2")
        dsp.open_chargeback("DSP-2", "PCB-2", 20000, "PRODUCT_NOT_RECEIVED", 1500, "cbk-2", now_utc="2026-12-22T12:00:00Z")
        l2 = dsp.resolve_chargeback("DSP-2", "LOST", "cbres-l2", now_utc="2026-12-23T12:00:00Z")
        assert l2["status"] == "LOST"
        assert clr.ledger.get_balance("EXTERNAL:SCHEME_LOSS:USD", "USD") == 20000
        assert clr.ledger.get_balance("SYSTEM:DISPUTE_HOLD:USD", "USD") == 0
        assert clr.ledger.trial_balance() == {"USD": 0}
    finally:
        conn.close()


# ==============================================================================
# M5: Three-Way Reconciliation & All 6 Anomaly Classifications
# ==============================================================================


def test_m5_three_way_reconciliation_all_classifications(tmp_path):
    from payclear.clearing import ClearingService
    from payclear.fx_engine import FxEngine
    from payclear.reconciliation import ReconciliationEngine

    conn = _v2_conn(tmp_path)
    try:
        clr = ClearingService(conn)
        fx = FxEngine(conn, clr.ledger)
        rec = ReconciliationEngine(conn, clr.ledger)

        # M1: FX-converted EUR -> USD payment (so FX_DRIFT within tolerance applies)
        fx.create_quote("Q-R1", "EUR", "USD", "1.1000", spread_bps=50, ttl_seconds=600, now_utc="2026-12-21T09:00:00Z")
        clr.capture_payment_v2(
            "PRX-1", "M1", 10000, "EUR", "2026-12-21T09:05:00Z", "krx-1",
            platform_fee_bps=200, rail_fee_bps=50, reserve_bps=0, settlement_ccy="USD", fx_quote_id="Q-R1",
        )
        # M2, M3, M4: plain USD payments
        clr.capture_payment_v2("PRX-2", "M2", 10000, "USD", "2026-12-21T10:00:00Z", "krx-2", reserve_bps=0)
        clr.capture_payment_v2("PRX-3", "M3", 20000, "USD", "2026-12-21T10:00:00Z", "krx-3", reserve_bps=0)
        clr.capture_payment_v2("PRX-4", "M4", 30000, "USD", "2026-12-21T10:00:00Z", "krx-4", reserve_bps=0)

        batch = clr.run_clearing_batch("B-REC", "2026-12-21", "USD", now_utc="2026-12-21T18:00:00Z")
        insts = {i["merchant_id"]: i for i in batch["instructions"]}

        # Craft external bank statement covering ALL 6 classes:
        # - M1: off by +1 cent with fx_involved=True -> FX_DRIFT
        # - M2: exact match + duplicate row -> MATCHED + DUPLICATE_SETTLEMENT
        # - M3: off by -50 cents (exceeds tolerance) -> AMOUNT_MISMATCH
        # - M4: absent from bank statement -> MISSING_IN_BANK
        # - Ghost ref -> UNEXPECTED_BANK_TX
        ext_rows = [
            {
                "external_tx_id": "EXT-1", "instruction_ref": insts["M1"]["instruction_ref"],
                "merchant_id": "M1", "currency": "USD", "amount_minor": insts["M1"]["amount_minor"] + 1,
                "value_date": "2026-12-22", "status": "SETTLED",
            },
            {
                "external_tx_id": "EXT-2A", "instruction_ref": insts["M2"]["instruction_ref"],
                "merchant_id": "M2", "currency": "USD", "amount_minor": insts["M2"]["amount_minor"],
                "value_date": "2026-12-22", "status": "SETTLED",
            },
            {
                "external_tx_id": "EXT-2B", "instruction_ref": insts["M2"]["instruction_ref"],
                "merchant_id": "M2", "currency": "USD", "amount_minor": insts["M2"]["amount_minor"],
                "value_date": "2026-12-22", "status": "SETTLED",
            },
            {
                "external_tx_id": "EXT-3", "instruction_ref": insts["M3"]["instruction_ref"],
                "merchant_id": "M3", "currency": "USD", "amount_minor": insts["M3"]["amount_minor"] - 50,
                "value_date": "2026-12-22", "status": "SETTLED",
            },
            {
                "external_tx_id": "EXT-GHOST", "instruction_ref": "STL-UNKNOWN-999",
                "merchant_id": "M999", "currency": "USD", "amount_minor": 4200,
                "value_date": "2026-12-22", "status": "SETTLED",
            },
        ]

        rep = rec.reconcile_batch("RUN-1", "B-REC", ext_rows, fx_tolerance_minor=2, now_utc="2026-12-22T08:00:00Z")
        assert rep["internal_ledger_consistent"] is True
        assert rep["three_way_balanced"] is False
        assert rep["counts"] == {
            "MATCHED": 1,
            "FX_DRIFT": 1,
            "AMOUNT_MISMATCH": 1,
            "MISSING_IN_BANK": 1,
            "UNEXPECTED_BANK_TX": 1,
            "DUPLICATE_SETTLEMENT": 1,
        }
        assert len(rep["adjustment_proposals"]) == 5
        assert len(rep["reconciliation_digest"]) == 64

        # Verify every generated adjustment proposal is itself strictly double-entry balanced!
        for prop in rep["adjustment_proposals"]:
            debits = sum(l["amount"] for l in prop["lines"] if l["side"] == "DEBIT")
            credits = sum(l["amount"] for l in prop["lines"] if l["side"] == "CREDIT")
            assert debits == credits and debits > 0

        # Perfect statement run -> three_way_balanced == True
        clean_rows = [
            {
                "external_tx_id": f"CLEAN-{m}", "instruction_ref": inst["instruction_ref"],
                "merchant_id": m, "currency": "USD", "amount_minor": inst["amount_minor"],
                "value_date": "2026-12-22", "status": "SETTLED",
            }
            for m, inst in insts.items()
        ]
        rep_clean = rec.reconcile_batch("RUN-CLEAN", "B-REC", clean_rows, now_utc="2026-12-22T09:00:00Z")
        assert rep_clean["three_way_balanced"] is True
        assert rep_clean["discrepancy_count"] == 0
        assert rep_clean["matched_count"] == 4
        assert clr.ledger.verify_audit_chain()["valid"] is True
    finally:
        conn.close()


# ==============================================================================
# M6: Live /app/data/legacy_prod.db In-Place Migration & End-to-End CLI Pipeline
# ==============================================================================


def test_m6_live_legacy_prod_db_migrated_and_intact():
    from payclear.db import get_connection
    from payclear.ledger import LedgerService

    db_path = Path("/app/data/legacy_prod.db")
    assert db_path.exists()
    conn = get_connection(db_path)
    try:
        mig = conn.execute("SELECT version FROM schema_migrations WHERE version = 2").fetchone()
        assert mig is not None, "/app/data/legacy_prod.db must be migrated to schema v2"

        p_cnt = int(conn.execute("SELECT COUNT(*) FROM payments WHERE version = 1").fetchone()[0])
        assert p_cnt == 18
        po_cnt = int(conn.execute("SELECT COUNT(*) FROM payouts").fetchone()[0])
        assert po_cnt == 10

        ledger = LedgerService(conn)
        assert ledger.trial_balance() == {"USD": 0}
        # Verify exact unsettled v1 balances preserved (M001: 190000+260000 at 250bps -> 438750)
        assert ledger.get_balance("MERCHANT:M001:PAYABLE", "USD") == 438750
        assert ledger.get_balance("MERCHANT:M002:PAYABLE", "USD") == 401800
        assert ledger.verify_audit_chain()["valid"] is True
    finally:
        conn.close()


def test_m6_cli_end_to_end_cross_module_workflow(tmp_path):
    db = tmp_path / "e2e_cli.db"
    csv_path = tmp_path / "bank.csv"

    def run_cli(*args):
        p = subprocess.run(
            [sys.executable, "-m", "payclear.cli", *args],
            capture_output=True, text=True, check=True,
        )
        return json.loads(p.stdout)

    m = run_cli("migrate", "--db", str(db), "--now", "2026-12-21T00:00:00Z")
    assert m["schema_version"] == 2

    q = run_cli(
        "fx-quote", "--db", str(db), "--quote-id", "Q-CLI-1",
        "--base", "EUR", "--quote", "USD", "--mid-rate", "1.1000",
        "--spread-bps", "50", "--ttl", "600", "--now", "2026-12-21T09:00:00Z",
    )
    assert q["status"] == "OPEN"

    cap = run_cli(
        "capture-v2", "--db", str(db), "--payment-id", "P-CLI-1", "--merchant", "MCLI",
        "--amount", "10000", "--currency", "EUR", "--captured-at", "2026-12-21T09:05:00Z",
        "--idempotency-key", "ik-cli-1", "--reserve-bps", "0",
        "--settlement-ccy", "USD", "--fx-quote-id", "Q-CLI-1",
    )
    assert cap["fx_converted"] is True

    batch = run_cli(
        "clear-batch", "--db", str(db), "--batch-id", "B-CLI-1",
        "--batch-date", "2026-12-21", "--currency", "USD", "--now", "2026-12-21T18:00:00Z",
    )
    assert batch["status"] == "SETTLED"
    inst = batch["instructions"][0]

    with open(csv_path, "w", encoding="utf-8", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["external_tx_id", "instruction_ref", "merchant_id", "currency", "amount_minor", "value_date", "status"])
        w.writerow(["EXT-CLI-1", inst["instruction_ref"], "MCLI", "USD", inst["amount_minor"], "2026-12-22", "SETTLED"])

    rec = run_cli(
        "reconcile", "--db", str(db), "--run-id", "R-CLI-1", "--batch-id", "B-CLI-1",
        "--statement-csv", str(csv_path), "--now", "2026-12-22T09:00:00Z",
    )
    assert rec["three_way_balanced"] is True
    assert rec["matched_count"] == 1

    aud = run_cli("verify-audit", "--db", str(db))
    assert aud["valid"] is True
    assert aud["event_count"] >= 4
