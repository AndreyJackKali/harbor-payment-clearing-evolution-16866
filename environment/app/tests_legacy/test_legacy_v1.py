"""Legacy v1 regression test suite — ALL 12 tests MUST remain green after v2 evolution."""

from __future__ import annotations

import json
import subprocess
import sys

import pytest

from payclear.clearing import ClearingService
from payclear.db import init_v1_db
from payclear.ledger import LedgerService
from payclear.models import PayClearError, PaymentNotFoundError


@pytest.fixture
def conn(tmp_path):
    c = init_v1_db(tmp_path / "v1.db")
    yield c
    c.close()


def test_v1_account_creation_idempotent(conn):
    ledger = LedgerService(conn)
    ledger.ensure_account("MERCHANT:M1:PAYABLE", "MERCHANT_PAYABLE", "M1")
    ledger.ensure_account("MERCHANT:M1:PAYABLE", "MERCHANT_PAYABLE", "M1")
    assert ledger.get_balance("MERCHANT:M1:PAYABLE") == 0


def test_v1_simple_entry_balances_zero_sum(conn):
    ledger = LedgerService(conn)
    ledger.ensure_account("A", "ASSET", "SYS")
    ledger.ensure_account("B", "LIABILITY", "M1")
    ledger.post_simple_entry("E1", "test transfer", "A", "B", 10000)
    assert ledger.get_balance("A") == -10000
    assert ledger.get_balance("B") == 10000


def test_v1_simple_entry_rejects_non_positive(conn):
    ledger = LedgerService(conn)
    ledger.ensure_account("A", "ASSET", "SYS")
    ledger.ensure_account("B", "LIABILITY", "M1")
    with pytest.raises(PayClearError):
        ledger.post_simple_entry("E0", "zero", "A", "B", 0)
    with pytest.raises(PayClearError):
        ledger.post_simple_entry("E-1", "neg", "A", "B", -500)


def test_v1_simple_entry_rejects_bool(conn):
    ledger = LedgerService(conn)
    ledger.ensure_account("A", "ASSET", "SYS")
    ledger.ensure_account("B", "LIABILITY", "M1")
    with pytest.raises(PayClearError):
        ledger.post_simple_entry("EB", "bool", "A", "B", True)  # type: ignore[arg-type]


def test_v1_capture_payment_fee_split(conn):
    svc = ClearingService(conn)
    res = svc.capture_payment("P1", "M1", 10000, fee_bps=250)
    assert res["fee_cents"] == 250
    assert res["net_cents"] == 9750
    assert res["status"] == "CAPTURED"
    assert svc.ledger.get_balance("MERCHANT:M1:PAYABLE") == 9750
    assert svc.ledger.get_balance("SYSTEM:PLATFORM_FEE:USD") == 250
    assert svc.ledger.get_balance("EXTERNAL:ACQUIRER:USD") == -10000


def test_v1_capture_rejects_bad_fee_bps(conn):
    svc = ClearingService(conn)
    with pytest.raises(PayClearError):
        svc.capture_payment("P1", "M1", 10000, fee_bps=-1)
    with pytest.raises(PayClearError):
        svc.capture_payment("P2", "M1", 10000, fee_bps=10001)


def test_v1_settle_gross_payout(conn):
    svc = ClearingService(conn)
    svc.capture_payment("P1", "M1", 20000, fee_bps=200)
    out = svc.settle_gross("P1")
    assert out["amount_cents"] == 19600
    assert out["status"] == "SETTLED"
    assert svc.ledger.get_balance("MERCHANT:M1:PAYABLE") == 0
    assert svc.ledger.get_balance("EXTERNAL:BANK:USD") == 19600


def test_v1_settle_gross_double_settle_rejected(conn):
    svc = ClearingService(conn)
    svc.capture_payment("P1", "M1", 5000, fee_bps=100)
    svc.settle_gross("P1")
    with pytest.raises(PayClearError):
        svc.settle_gross("P1")


def test_v1_settle_unknown_payment_rejected(conn):
    svc = ClearingService(conn)
    with pytest.raises(PaymentNotFoundError):
        svc.settle_gross("NO-SUCH-PAY")


def test_v1_multiple_merchants_isolated(conn):
    svc = ClearingService(conn)
    svc.capture_payment("P1", "M1", 10000, fee_bps=200)
    svc.capture_payment("P2", "M2", 30000, fee_bps=100)
    svc.settle_gross("P1")
    assert svc.ledger.get_balance("MERCHANT:M1:PAYABLE") == 0
    assert svc.ledger.get_balance("MERCHANT:M2:PAYABLE") == 29700


def test_v1_zero_fee_capture_and_settle(conn):
    svc = ClearingService(conn)
    res = svc.capture_payment("P0", "M9", 7777, fee_bps=0)
    assert res["fee_cents"] == 0
    assert res["net_cents"] == 7777
    svc.settle_gross("P0")
    assert svc.ledger.get_balance("MERCHANT:M9:PAYABLE") == 0
    assert svc.ledger.get_balance("EXTERNAL:BANK:USD") == 7777


def test_v1_cli_capture_balance_settle(tmp_path):
    db = tmp_path / "cli_v1.db"
    r1 = subprocess.run(
        [sys.executable, "-m", "payclear.cli", "capture", "--db", str(db), "--payment-id", "PC1", "--merchant", "MC1", "--amount", "10000"],
        capture_output=True, text=True, check=True,
    )
    assert json.loads(r1.stdout)["net_cents"] == 9750
    r2 = subprocess.run(
        [sys.executable, "-m", "payclear.cli", "balance", "--db", str(db), "--account", "MERCHANT:MC1:PAYABLE"],
        capture_output=True, text=True, check=True,
    )
    assert json.loads(r2.stdout)["balance"] == 9750
    r3 = subprocess.run(
        [sys.executable, "-m", "payclear.cli", "settle-gross", "--db", str(db), "--payment-id", "PC1"],
        capture_output=True, text=True, check=True,
    )
    assert json.loads(r3.stdout)["status"] == "SETTLED"
