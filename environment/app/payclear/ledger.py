"""Basic single-currency USD ledger service (v1 baseline).

Balance convention across PayClear:
    balance(account) = SUM(CREDIT amounts) - SUM(DEBIT amounts)
Thus:
  - Merchant payable / reserve / fee accounts carry positive balances when credited.
  - External acquirer / bank / clawback receivable accounts carry negative balances when debited.
  - The sum of balances across ALL accounts for a currency is ALWAYS 0.
"""

from __future__ import annotations

import sqlite3
from datetime import datetime, timezone

from .models import PayClearError


def _utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class LedgerService:
    def __init__(self, conn: sqlite3.Connection) -> None:
        self.conn = conn

    def ensure_account(
        self,
        account_id: str,
        account_type: str,
        owner_id: str,
        created_at: str | None = None,
    ) -> None:
        ts = created_at or _utc_now()
        self.conn.execute(
            """
            INSERT OR IGNORE INTO accounts (account_id, account_type, owner_id, created_at)
            VALUES (?, ?, ?, ?)
            """,
            (account_id, account_type, owner_id, ts),
        )

    def post_simple_entry(
        self,
        entry_id: str,
        description: str,
        debit_account: str,
        credit_account: str,
        amount_cents: int,
        created_at: str | None = None,
    ) -> str:
        if not isinstance(amount_cents, int) or isinstance(amount_cents, bool) or amount_cents <= 0:
            raise PayClearError("amount_cents must be a positive integer")
        ts = created_at or _utc_now()
        with self.conn:
            self.conn.execute(
                "INSERT INTO journal_entries (entry_id, description, created_at) VALUES (?, ?, ?)",
                (entry_id, description, ts),
            )
            self.conn.execute(
                "INSERT INTO ledger_lines (entry_id, account_id, side, amount) VALUES (?, ?, 'DEBIT', ?)",
                (entry_id, debit_account, amount_cents),
            )
            self.conn.execute(
                "INSERT INTO ledger_lines (entry_id, account_id, side, amount) VALUES (?, ?, 'CREDIT', ?)",
                (entry_id, credit_account, amount_cents),
            )
        return entry_id

    def get_balance(self, account_id: str) -> int:
        row = self.conn.execute(
            """
            SELECT COALESCE(SUM(CASE WHEN side = 'CREDIT' THEN amount ELSE -amount END), 0) AS bal
            FROM ledger_lines
            WHERE account_id = ?
            """,
            (account_id,),
        ).fetchone()
        return int(row["bal"]) if row else 0
