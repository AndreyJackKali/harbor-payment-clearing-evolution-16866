"""Milestone M1 Checkpoint: Multi-currency double-entry, idempotency conflict, audit chain, migration."""
from __future__ import annotations

import json, sys, tempfile
from decimal import Decimal
from pathlib import Path

from payclear.clearing import ClearingService
from payclear.db import init_v1_db, migrate_db
from payclear.ledger import LedgerService
from payclear.models import AuditIntegrityError, IdempotencyConflictError, LedgerImbalanceError, round_half_even


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        p = Path(td) / "m1.db"
        conn = init_v1_db(p)
        try:
            ClearingService(conn).capture_payment("V1-1", "M1", 10000, 250, "2026-12-10T10:00:00Z")
            r1 = migrate_db(conn, "2026-12-20T00:00:00Z")
            r2 = migrate_db(conn, "2026-12-20T00:01:00Z")
            assert r1["migrated"] is True and r2["migrated"] is False
            assert round_half_even(Decimal("2.5")) == 2 and round_half_even(Decimal("3.5")) == 4

            ledger = LedgerService(conn)
            assert ledger.get_balance("MERCHANT:M1:PAYABLE", "USD") == 9750
            e1 = ledger.post_entry(
                "m1-k", "T", "R",
                [
                    {"account_id": "A", "currency": "EUR", "side": "DEBIT", "amount": 500},
                    {"account_id": "B", "currency": "EUR", "side": "CREDIT", "amount": 500},
                ],
                now_utc="2026-12-20T01:00:00Z",
            )
            assert e1 == ledger.post_entry(
                "m1-k", "T", "R",
                [
                    {"account_id": "B", "currency": "EUR", "side": "CREDIT", "amount": 500},
                    {"account_id": "A", "currency": "EUR", "side": "DEBIT", "amount": 500},
                ],
            )
            try:
                ledger.post_entry(
                    "m1-k", "T", "R",
                    [
                        {"account_id": "A", "currency": "EUR", "side": "DEBIT", "amount": 501},
                        {"account_id": "B", "currency": "EUR", "side": "CREDIT", "amount": 501},
                    ],
                )
                raise AssertionError("Expected IdempotencyConflictError")
            except IdempotencyConflictError:
                pass
            try:
                ledger.post_entry(
                    "m1-bad", "T", "R2",
                    [
                        {"account_id": "A", "currency": "USD", "side": "DEBIT", "amount": 100},
                        {"account_id": "B", "currency": "EUR", "side": "CREDIT", "amount": 100},
                    ],
                )
                raise AssertionError("Expected LedgerImbalanceError")
            except LedgerImbalanceError:
                pass
            assert ledger.trial_balance() == {"EUR": 0, "USD": 0}
            assert ledger.verify_audit_chain()["valid"] is True
            conn.execute("UPDATE audit_events SET payload_hash = 'tampered' WHERE seq = 1")
            conn.commit()
            try:
                ledger.verify_audit_chain()
                raise AssertionError("Expected AuditIntegrityError")
            except AuditIntegrityError:
                pass
        finally:
            conn.close()
    print(json.dumps({"milestone": "M1", "passed": True}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
