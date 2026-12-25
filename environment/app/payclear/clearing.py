"""Basic v1 gross 1-to-1 USD clearing service."""

from __future__ import annotations

import sqlite3
from datetime import datetime, timezone

from .ledger import LedgerService
from .models import PayClearError, PaymentNotFoundError


def _utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class ClearingService:
    def __init__(self, conn: sqlite3.Connection) -> None:
        self.conn = conn
        self.ledger = LedgerService(conn)

    def capture_payment(
        self,
        payment_id: str,
        merchant_id: str,
        amount_cents: int,
        fee_bps: int = 250,
        created_at: str | None = None,
    ) -> dict:
        if not isinstance(amount_cents, int) or isinstance(amount_cents, bool) or amount_cents <= 0:
            raise PayClearError("amount_cents must be a positive integer")
        if fee_bps < 0 or fee_bps > 10000:
            raise PayClearError("fee_bps must be between 0 and 10000")
        ts = created_at or _utc_now()
        fee_cents = (amount_cents * fee_bps) // 10000
        net_cents = amount_cents - fee_cents

        acq = "EXTERNAL:ACQUIRER:USD"
        fee_acc = "SYSTEM:PLATFORM_FEE:USD"
        pay_acc = f"MERCHANT:{merchant_id}:PAYABLE"
        self.ledger.ensure_account(acq, "EXTERNAL_ACQUIRER", "SYSTEM", ts)
        self.ledger.ensure_account(fee_acc, "PLATFORM_FEE", "SYSTEM", ts)
        self.ledger.ensure_account(pay_acc, "MERCHANT_PAYABLE", merchant_id, ts)

        with self.conn:
            self.conn.execute(
                """
                INSERT INTO payments (payment_id, merchant_id, amount_cents, fee_cents, net_cents, status, created_at)
                VALUES (?, ?, ?, ?, ?, 'CAPTURED', ?)
                """,
                (payment_id, merchant_id, amount_cents, fee_cents, net_cents, ts),
            )
            entry_id = f"cap-v1-{payment_id}"
            self.conn.execute(
                "INSERT INTO journal_entries (entry_id, description, created_at) VALUES (?, ?, ?)",
                (entry_id, f"v1 capture {payment_id}", ts),
            )
            self.conn.execute(
                "INSERT INTO ledger_lines (entry_id, account_id, side, amount) VALUES (?, ?, 'DEBIT', ?)",
                (entry_id, acq, amount_cents),
            )
            if fee_cents > 0:
                self.conn.execute(
                    "INSERT INTO ledger_lines (entry_id, account_id, side, amount) VALUES (?, ?, 'CREDIT', ?)",
                    (entry_id, fee_acc, fee_cents),
                )
            if net_cents > 0:
                self.conn.execute(
                    "INSERT INTO ledger_lines (entry_id, account_id, side, amount) VALUES (?, ?, 'CREDIT', ?)",
                    (entry_id, pay_acc, net_cents),
                )
        return {
            "payment_id": payment_id,
            "merchant_id": merchant_id,
            "amount_cents": amount_cents,
            "fee_cents": fee_cents,
            "net_cents": net_cents,
            "status": "CAPTURED",
        }

    def settle_gross(self, payment_id: str, created_at: str | None = None) -> dict:
        row = self.conn.execute(
            "SELECT * FROM payments WHERE payment_id = ?", (payment_id,)
        ).fetchone()
        if not row:
            raise PaymentNotFoundError(f"Unknown payment {payment_id}")
        if row["status"] != "CAPTURED":
            raise PayClearError(f"Payment {payment_id} already {row['status']}")

        ts = created_at or _utc_now()
        merchant_id = row["merchant_id"]
        net_cents = int(row["net_cents"])
        pay_acc = f"MERCHANT:{merchant_id}:PAYABLE"
        bank_acc = "EXTERNAL:BANK:USD"
        self.ledger.ensure_account(bank_acc, "EXTERNAL_BANK", "SYSTEM", ts)

        payout_id = f"po-v1-{payment_id}"
        with self.conn:
            self.conn.execute(
                "UPDATE payments SET status = 'SETTLED' WHERE payment_id = ?",
                (payment_id,),
            )
            self.conn.execute(
                """
                INSERT INTO payouts (payout_id, payment_id, merchant_id, amount_cents, created_at)
                VALUES (?, ?, ?, ?, ?)
                """,
                (payout_id, payment_id, merchant_id, net_cents, ts),
            )
        if net_cents > 0:
            self.ledger.post_simple_entry(
                f"stl-v1-{payment_id}",
                f"v1 gross payout {payment_id}",
                pay_acc,
                bank_acc,
                net_cents,
                created_at=ts,
            )
        return {
            "payout_id": payout_id,
            "payment_id": payment_id,
            "merchant_id": merchant_id,
            "amount_cents": net_cents,
            "status": "SETTLED",
        }
