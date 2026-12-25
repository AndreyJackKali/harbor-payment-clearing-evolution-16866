#!/usr/bin/env bash
set -euo pipefail

cd /app

cat <<'EOF' > /app/payclear/__init__.py
"""PayClear — Payment Clearing & Settlement Engine (v2 Evolved)."""

__version__ = "2.0.0"
EOF

cat <<'EOF' > /app/payclear/models.py
"""Core domain models, currency rules, rounding helpers, and exceptions (v2)."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
from decimal import Decimal, ROUND_HALF_EVEN

CURRENCY_MINOR_UNITS: dict[str, int] = {
    "USD": 2,
    "EUR": 2,
    "GBP": 2,
    "JPY": 0,
    "CNY": 2,
    "HKD": 2,
}


class PayClearError(Exception):
    """Base error for PayClear domain operations."""


class PaymentNotFoundError(PayClearError):
    """Raised when a payment identifier does not exist."""


class LedgerImbalanceError(PayClearError):
    """Raised when a journal entry violates per-currency zero-sum conservation or line rules."""


class IdempotencyConflictError(PayClearError):
    """Raised when an idempotency key is reused with a different canonical payload."""


class ExpiredQuoteError(PayClearError):
    """Raised when an FX quote is missing, expired, or already consumed."""


class OverRefundError(PayClearError):
    """Raised when cumulative refunds would exceed the original payment amount."""


class InvalidStateTransitionError(PayClearError):
    """Raised on illegal state machine transitions for batches or disputes."""


class AuditIntegrityError(PayClearError):
    """Raised when audit hash-chain verification detects tampering or gaps."""


def round_half_even(value: Decimal) -> int:
    """Deterministic banker's rounding from Decimal to integer minor units."""
    return int(value.quantize(Decimal("1"), rounding=ROUND_HALF_EVEN))


def parse_utc(ts: str) -> datetime:
    """Parse an ISO-8601 UTC timestamp string into an aware UTC datetime."""
    norm = ts.strip()
    if norm.endswith("Z"):
        norm = norm[:-1] + "+00:00"
    dt = datetime.fromisoformat(norm)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def format_utc(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def utc_now_iso() -> str:
    return format_utc(datetime.now(timezone.utc))


def validate_currency(currency: str) -> str:
    if currency not in CURRENCY_MINOR_UNITS:
        raise PayClearError(f"Unsupported currency: {currency}")
    return currency


def validate_positive_int(value: object, name: str = "amount") -> int:
    if not isinstance(value, int) or isinstance(value, bool) or value <= 0:
        raise LedgerImbalanceError(f"{name} must be a positive integer")
    return value


@dataclass(frozen=True)
class PaymentV1:
    payment_id: str
    merchant_id: str
    amount_cents: int
    fee_cents: int
    net_cents: int
    status: str
    created_at: str
EOF

cat <<'EOF' > /app/payclear/db.py
"""SQLite database schema, v1 baseline initialization, and idempotent v1 -> v2 migration."""

from __future__ import annotations

import hashlib
import json
import sqlite3
from pathlib import Path

from .models import utc_now_iso

V1_SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS accounts (
    account_id TEXT PRIMARY KEY,
    account_type TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS journal_entries (
    entry_id TEXT PRIMARY KEY,
    description TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ledger_lines (
    line_id INTEGER PRIMARY KEY AUTOINCREMENT,
    entry_id TEXT NOT NULL,
    account_id TEXT NOT NULL,
    side TEXT NOT NULL CHECK (side IN ('DEBIT', 'CREDIT')),
    amount INTEGER NOT NULL CHECK (amount > 0),
    FOREIGN KEY (entry_id) REFERENCES journal_entries(entry_id),
    FOREIGN KEY (account_id) REFERENCES accounts(account_id)
);

CREATE TABLE IF NOT EXISTS payments (
    payment_id TEXT PRIMARY KEY,
    merchant_id TEXT NOT NULL,
    amount_cents INTEGER NOT NULL CHECK (amount_cents > 0),
    fee_cents INTEGER NOT NULL CHECK (fee_cents >= 0),
    net_cents INTEGER NOT NULL CHECK (net_cents >= 0),
    status TEXT NOT NULL CHECK (status IN ('CAPTURED', 'SETTLED')),
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS payouts (
    payout_id TEXT PRIMARY KEY,
    payment_id TEXT NOT NULL UNIQUE,
    merchant_id TEXT NOT NULL,
    amount_cents INTEGER NOT NULL CHECK (amount_cents > 0),
    created_at TEXT NOT NULL,
    FOREIGN KEY (payment_id) REFERENCES payments(payment_id)
);
"""

V2_TABLES_SQL = """
CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY,
    applied_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS audit_events (
    seq INTEGER PRIMARY KEY,
    event_type TEXT NOT NULL,
    entity_id TEXT NOT NULL,
    payload_hash TEXT NOT NULL,
    prev_hash TEXT NOT NULL,
    event_hash TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS fx_quotes (
    quote_id TEXT PRIMARY KEY,
    base_ccy TEXT NOT NULL,
    quote_ccy TEXT NOT NULL,
    mid_rate TEXT NOT NULL,
    spread_bps INTEGER NOT NULL CHECK (spread_bps >= 0),
    effective_rate TEXT NOT NULL,
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('OPEN', 'CONSUMED', 'EXPIRED')),
    consumed_by_key TEXT,
    conversion_json TEXT
);

CREATE TABLE IF NOT EXISTS reserve_holds (
    hold_id TEXT PRIMARY KEY,
    payment_id TEXT NOT NULL,
    merchant_id TEXT NOT NULL,
    currency TEXT NOT NULL,
    original_amount_minor INTEGER NOT NULL CHECK (original_amount_minor > 0),
    remaining_amount_minor INTEGER NOT NULL CHECK (remaining_amount_minor >= 0),
    mature_date TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('HELD', 'RELEASED', 'DRAWN')),
    released_batch_id TEXT,
    created_at TEXT NOT NULL,
    FOREIGN KEY (payment_id) REFERENCES payments(payment_id)
);

CREATE TABLE IF NOT EXISTS clearing_batches (
    batch_id TEXT PRIMARY KEY,
    batch_date TEXT NOT NULL,
    currency TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('OPEN', 'PARTIAL_FAILED', 'SETTLED')),
    gross_inflow_minor INTEGER NOT NULL DEFAULT 0,
    gross_outflow_minor INTEGER NOT NULL DEFAULT 0,
    net_payout_minor INTEGER NOT NULL DEFAULT 0,
    item_count INTEGER NOT NULL DEFAULT 0,
    instruction_count INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS settlement_instructions (
    instruction_ref TEXT PRIMARY KEY,
    batch_id TEXT NOT NULL,
    merchant_id TEXT NOT NULL,
    currency TEXT NOT NULL,
    amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
    gross_inflow_minor INTEGER NOT NULL DEFAULT 0,
    gross_outflow_minor INTEGER NOT NULL DEFAULT 0,
    item_count INTEGER NOT NULL DEFAULT 0,
    fx_involved INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL CHECK (status IN ('PENDING', 'SETTLED')),
    entry_id TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    FOREIGN KEY (batch_id) REFERENCES clearing_batches(batch_id)
);

CREATE TABLE IF NOT EXISTS refunds (
    refund_id TEXT PRIMARY KEY,
    payment_id TEXT NOT NULL,
    merchant_id TEXT NOT NULL,
    currency TEXT NOT NULL,
    amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
    fee_refund_minor INTEGER NOT NULL DEFAULT 0,
    reserve_release_minor INTEGER NOT NULL DEFAULT 0,
    clawback_created_minor INTEGER NOT NULL DEFAULT 0,
    idempotency_key TEXT NOT NULL UNIQUE,
    payload_hash TEXT NOT NULL,
    entry_id TEXT NOT NULL,
    created_at TEXT NOT NULL,
    FOREIGN KEY (payment_id) REFERENCES payments(payment_id)
);

CREATE TABLE IF NOT EXISTS disputes (
    dispute_id TEXT PRIMARY KEY,
    payment_id TEXT NOT NULL,
    merchant_id TEXT NOT NULL,
    currency TEXT NOT NULL,
    amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
    dispute_fee_minor INTEGER NOT NULL DEFAULT 0,
    reason_code TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('OPEN', 'WON', 'LOST')),
    open_idempotency_key TEXT NOT NULL UNIQUE,
    open_payload_hash TEXT NOT NULL,
    open_entry_id TEXT NOT NULL,
    resolve_idempotency_key TEXT,
    resolve_payload_hash TEXT,
    resolve_entry_id TEXT,
    created_at TEXT NOT NULL,
    resolved_at TEXT,
    FOREIGN KEY (payment_id) REFERENCES payments(payment_id)
);

CREATE TABLE IF NOT EXISTS clawbacks (
    clawback_id TEXT PRIMARY KEY,
    merchant_id TEXT NOT NULL,
    currency TEXT NOT NULL,
    source_type TEXT NOT NULL,
    source_id TEXT NOT NULL,
    original_amount_minor INTEGER NOT NULL CHECK (original_amount_minor > 0),
    remaining_amount_minor INTEGER NOT NULL CHECK (remaining_amount_minor >= 0),
    status TEXT NOT NULL CHECK (status IN ('OPEN', 'SETTLED')),
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS reconciliation_runs (
    run_id TEXT PRIMARY KEY,
    batch_id TEXT NOT NULL,
    digest TEXT NOT NULL,
    three_way_balanced INTEGER NOT NULL,
    matched_count INTEGER NOT NULL,
    discrepancy_count INTEGER NOT NULL,
    report_json TEXT NOT NULL,
    created_at TEXT NOT NULL,
    FOREIGN KEY (batch_id) REFERENCES clearing_batches(batch_id)
);

CREATE TABLE IF NOT EXISTS reconciliation_items (
    item_id INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id TEXT NOT NULL,
    instruction_ref TEXT,
    external_tx_id TEXT,
    classification TEXT NOT NULL,
    currency TEXT NOT NULL,
    expected_minor INTEGER NOT NULL,
    actual_minor INTEGER NOT NULL,
    diff_minor INTEGER NOT NULL,
    adjustment_json TEXT NOT NULL,
    FOREIGN KEY (run_id) REFERENCES reconciliation_runs(run_id)
);
"""


def get_connection(db_path: str | Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.execute("PRAGMA journal_mode = WAL;")
    return conn


def init_v1_db(db_path: str | Path) -> sqlite3.Connection:
    conn = get_connection(db_path)
    conn.executescript(V1_SCHEMA_SQL)
    conn.commit()
    return conn


def _table_columns(conn: sqlite3.Connection, table: str) -> set[str]:
    rows = conn.execute(f"PRAGMA table_info({table})").fetchall()
    return {str(r["name"]) for r in rows}


def _add_column_if_missing(conn: sqlite3.Connection, table: str, col: str, col_def: str) -> None:
    if col not in _table_columns(conn, table):
        conn.execute(f"ALTER TABLE {table} ADD COLUMN {col} {col_def}")


def migrate_db(conn: sqlite3.Connection, now_utc: str | None = None) -> dict:
    """Idempotently migrate a v1 PayClear database to v2 in-place with zero data loss."""
    ts = now_utc or utc_now_iso()
    conn.executescript(V1_SCHEMA_SQL)
    conn.executescript(V2_TABLES_SQL)

    # Evolve existing v1 tables with additive backwards-compatible columns
    _add_column_if_missing(conn, "journal_entries", "idempotency_key", "TEXT")
    _add_column_if_missing(conn, "journal_entries", "payload_hash", "TEXT")
    _add_column_if_missing(conn, "journal_entries", "entry_type", "TEXT NOT NULL DEFAULT 'LEGACY_V1'")
    _add_column_if_missing(conn, "journal_entries", "reference_id", "TEXT NOT NULL DEFAULT ''")
    _add_column_if_missing(conn, "journal_entries", "metadata_json", "TEXT NOT NULL DEFAULT '{}'")

    _add_column_if_missing(conn, "ledger_lines", "currency", "TEXT NOT NULL DEFAULT 'USD'")

    _add_column_if_missing(conn, "payments", "currency", "TEXT NOT NULL DEFAULT 'USD'")
    _add_column_if_missing(conn, "payments", "settlement_ccy", "TEXT NOT NULL DEFAULT 'USD'")
    _add_column_if_missing(conn, "payments", "platform_fee_minor", "INTEGER NOT NULL DEFAULT 0")
    _add_column_if_missing(conn, "payments", "rail_fee_minor", "INTEGER NOT NULL DEFAULT 0")
    _add_column_if_missing(conn, "payments", "reserve_hold_minor", "INTEGER NOT NULL DEFAULT 0")
    _add_column_if_missing(conn, "payments", "clearing_date", "TEXT")
    _add_column_if_missing(conn, "payments", "fx_quote_id", "TEXT")
    _add_column_if_missing(conn, "payments", "fx_converted", "INTEGER NOT NULL DEFAULT 0")
    _add_column_if_missing(conn, "payments", "idempotency_key", "TEXT")
    _add_column_if_missing(conn, "payments", "payload_hash", "TEXT")
    _add_column_if_missing(conn, "payments", "version", "INTEGER NOT NULL DEFAULT 1")
    _add_column_if_missing(conn, "payments", "splits_json", "TEXT NOT NULL DEFAULT '[]'")
    _add_column_if_missing(conn, "payments", "batch_id", "TEXT")

    conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_je_idem ON journal_entries(idempotency_key) WHERE idempotency_key IS NOT NULL"
    )
    conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_pay_idem ON payments(idempotency_key) WHERE idempotency_key IS NOT NULL"
    )

    existing = conn.execute("SELECT version, applied_at FROM schema_migrations WHERE version = 2").fetchone()
    if existing:
        conn.commit()
        v1_count = int(conn.execute("SELECT COUNT(*) FROM payments WHERE version = 1").fetchone()[0])
        return {
            "migrated": False,
            "schema_version": 2,
            "applied_at": str(existing["applied_at"]),
            "legacy_payments_preserved": v1_count,
        }

    # Backfill platform_fee_minor on migrated v1 rows
    conn.execute(
        "UPDATE payments SET platform_fee_minor = fee_cents, clearing_date = substr(created_at, 1, 10) "
        "WHERE version = 1 AND platform_fee_minor = 0 AND fee_cents > 0"
    )

    # Snapshot pre-migration account balances into the genesis audit event
    bal_rows = conn.execute(
        """
        SELECT account_id, currency,
               COALESCE(SUM(CASE WHEN side = 'CREDIT' THEN amount ELSE -amount END), 0) AS bal
        FROM ledger_lines
        GROUP BY account_id, currency
        ORDER BY account_id, currency
        """
    ).fetchall()
    snapshot = [
        {"account_id": str(r["account_id"]), "currency": str(r["currency"]), "balance": int(r["bal"])}
        for r in bal_rows
    ]
    v1_count = int(conn.execute("SELECT COUNT(*) FROM payments WHERE version = 1").fetchone()[0])
    snap_payload = {"schema_version": 2, "legacy_payments": v1_count, "balances": snapshot}
    payload_hash = hashlib.sha256(
        json.dumps(snap_payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    ).hexdigest()

    last_audit = conn.execute("SELECT seq, event_hash FROM audit_events ORDER BY seq DESC LIMIT 1").fetchone()
    next_seq = int(last_audit["seq"]) + 1 if last_audit else 1
    prev_hash = str(last_audit["event_hash"]) if last_audit else ("0" * 64)
    event_hash = hashlib.sha256(
        f"{next_seq}|{prev_hash}|MIGRATION_V1_TO_V2|schema_v2|{payload_hash}".encode("utf-8")
    ).hexdigest()

    with conn:
        conn.execute(
            "INSERT INTO schema_migrations (version, applied_at) VALUES (2, ?)",
            (ts,),
        )
        conn.execute(
            """
            INSERT INTO audit_events (seq, event_type, entity_id, payload_hash, prev_hash, event_hash, created_at)
            VALUES (?, 'MIGRATION_V1_TO_V2', 'schema_v2', ?, ?, ?, ?)
            """,
            (next_seq, payload_hash, prev_hash, event_hash, ts),
        )

    return {
        "migrated": True,
        "schema_version": 2,
        "applied_at": ts,
        "legacy_payments_preserved": v1_count,
        "audit_event_hash": event_hash,
    }


def init_v2_db(db_path: str | Path, now_utc: str | None = None) -> sqlite3.Connection:
    conn = init_v1_db(db_path)
    migrate_db(conn, now_utc=now_utc)
    return conn
EOF

cat <<'EOF' > /app/payclear/ledger.py
"""Multi-currency double-entry ledger with payload-checked idempotency and hash-chained audit trail (v2)."""

from __future__ import annotations

import hashlib
import json
import sqlite3
from collections import defaultdict

from .models import (
    AuditIntegrityError,
    IdempotencyConflictError,
    LedgerImbalanceError,
    PayClearError,
    utc_now_iso,
    validate_currency,
    validate_positive_int,
)


def _infer_account_meta(account_id: str) -> tuple[str, str]:
    parts = account_id.split(":")
    if len(parts) >= 3 and parts[0] == "MERCHANT":
        return f"MERCHANT_{parts[2]}", parts[1]
    if len(parts) >= 2 and parts[0] in ("SYSTEM", "EXTERNAL"):
        return f"{parts[0]}_{parts[1]}", "SYSTEM"
    return "GENERIC", "SYSTEM"


class LedgerService:
    def __init__(self, conn: sqlite3.Connection) -> None:
        self.conn = conn

    def _has_v2_columns(self) -> bool:
        cols = {str(r["name"]) for r in self.conn.execute("PRAGMA table_info(ledger_lines)").fetchall()}
        return "currency" in cols

    def ensure_account(
        self,
        account_id: str,
        account_type: str | None = None,
        owner_id: str | None = None,
        created_at: str | None = None,
    ) -> None:
        inferred_type, inferred_owner = _infer_account_meta(account_id)
        ts = created_at or utc_now_iso()
        self.conn.execute(
            """
            INSERT OR IGNORE INTO accounts (account_id, account_type, owner_id, created_at)
            VALUES (?, ?, ?, ?)
            """,
            (account_id, account_type or inferred_type, owner_id or inferred_owner, ts),
        )

    def _canonical_entry_hash(self, entry_type: str, reference_id: str, lines: list[dict]) -> str:
        norm_lines = sorted(
            [
                {
                    "account_id": str(ln["account_id"]),
                    "currency": str(ln["currency"]),
                    "side": str(ln["side"]),
                    "amount": int(ln["amount"]),
                }
                for ln in lines
            ],
            key=lambda x: (x["currency"], x["account_id"], x["side"], x["amount"]),
        )
        payload = {"entry_type": entry_type, "reference_id": reference_id, "lines": norm_lines}
        return hashlib.sha256(
            json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()

    def _append_audit_event_in_tx(
        self,
        event_type: str,
        entity_id: str,
        payload_hash: str,
        ts: str,
    ) -> tuple[int, str]:
        last = self.conn.execute(
            "SELECT seq, event_hash FROM audit_events ORDER BY seq DESC LIMIT 1"
        ).fetchone()
        next_seq = int(last["seq"]) + 1 if last else 1
        prev_hash = str(last["event_hash"]) if last else ("0" * 64)
        event_hash = hashlib.sha256(
            f"{next_seq}|{prev_hash}|{event_type}|{entity_id}|{payload_hash}".encode("utf-8")
        ).hexdigest()
        self.conn.execute(
            """
            INSERT INTO audit_events (seq, event_type, entity_id, payload_hash, prev_hash, event_hash, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (next_seq, event_type, entity_id, payload_hash, prev_hash, event_hash, ts),
        )
        return next_seq, event_hash

    def append_audit_event(
        self,
        event_type: str,
        entity_id: str,
        payload_obj: dict,
        now_utc: str | None = None,
    ) -> dict:
        ts = now_utc or utc_now_iso()
        payload_hash = hashlib.sha256(
            json.dumps(payload_obj, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        with self.conn:
            seq, ev_hash = self._append_audit_event_in_tx(event_type, entity_id, payload_hash, ts)
        return {"seq": seq, "event_hash": ev_hash, "payload_hash": payload_hash}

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
        ts = created_at or utc_now_iso()
        if not self._has_v2_columns():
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

        lines = [
            {"account_id": debit_account, "currency": "USD", "side": "DEBIT", "amount": amount_cents},
            {"account_id": credit_account, "currency": "USD", "side": "CREDIT", "amount": amount_cents},
        ]
        return self.post_entry(
            idempotency_key=f"legacy:{entry_id}",
            entry_type="LEGACY_SIMPLE",
            reference_id=entry_id,
            lines=lines,
            metadata={"description": description},
            now_utc=ts,
            explicit_entry_id=entry_id,
        )

    def post_entry(
        self,
        idempotency_key: str,
        entry_type: str,
        reference_id: str,
        lines: list[dict],
        metadata: dict | None = None,
        now_utc: str | None = None,
        explicit_entry_id: str | None = None,
    ) -> str:
        if not idempotency_key or not isinstance(idempotency_key, str):
            raise PayClearError("idempotency_key must be a non-empty string")
        if not isinstance(lines, list) or len(lines) < 2:
            raise LedgerImbalanceError("Journal entry requires at least 2 lines")

        per_ccy_debits: dict[str, int] = defaultdict(int)
        per_ccy_credits: dict[str, int] = defaultdict(int)
        validated_lines: list[dict] = []

        for ln in lines:
            acc = str(ln["account_id"])
            ccy = validate_currency(str(ln["currency"]))
            side = str(ln["side"])
            if side not in ("DEBIT", "CREDIT"):
                raise LedgerImbalanceError(f"Invalid side: {side}")
            amt = validate_positive_int(ln["amount"], "line.amount")
            if side == "DEBIT":
                per_ccy_debits[ccy] += amt
            else:
                per_ccy_credits[ccy] += amt
            validated_lines.append({"account_id": acc, "currency": ccy, "side": side, "amount": amt})

        for ccy in set(per_ccy_debits.keys()) | set(per_ccy_credits.keys()):
            if per_ccy_debits[ccy] != per_ccy_credits[ccy]:
                raise LedgerImbalanceError(
                    f"Currency {ccy} imbalanced: debits={per_ccy_debits[ccy]} credits={per_ccy_credits[ccy]}"
                )

        payload_hash = self._canonical_entry_hash(entry_type, reference_id, validated_lines)

        existing = self.conn.execute(
            "SELECT entry_id, payload_hash FROM journal_entries WHERE idempotency_key = ?",
            (idempotency_key,),
        ).fetchone()
        if existing:
            if str(existing["payload_hash"]) != payload_hash:
                raise IdempotencyConflictError(
                    f"Idempotency conflict for key '{idempotency_key}': payload hash mismatch"
                )
            return str(existing["entry_id"])

        ts = now_utc or utc_now_iso()
        entry_id = explicit_entry_id or f"je-{hashlib.sha256(idempotency_key.encode('utf-8')).hexdigest()[:16]}"
        desc = (metadata or {}).get("description") or f"{entry_type}:{reference_id}"
        meta_json = json.dumps(metadata or {}, sort_keys=True, separators=(",", ":"))

        with self.conn:
            for ln in validated_lines:
                self.ensure_account(ln["account_id"], created_at=ts)
            self.conn.execute(
                """
                INSERT INTO journal_entries
                    (entry_id, description, created_at, idempotency_key, payload_hash, entry_type, reference_id, metadata_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (entry_id, desc, ts, idempotency_key, payload_hash, entry_type, reference_id, meta_json),
            )
            for ln in validated_lines:
                self.conn.execute(
                    """
                    INSERT INTO ledger_lines (entry_id, account_id, side, amount, currency)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    (entry_id, ln["account_id"], ln["side"], ln["amount"], ln["currency"]),
                )
            self._append_audit_event_in_tx(f"LEDGER_{entry_type}", entry_id, payload_hash, ts)
        return entry_id

    def get_balance(self, account_id: str, currency: str = "USD") -> int:
        if not self._has_v2_columns():
            row = self.conn.execute(
                """
                SELECT COALESCE(SUM(CASE WHEN side = 'CREDIT' THEN amount ELSE -amount END), 0) AS bal
                FROM ledger_lines
                WHERE account_id = ?
                """,
                (account_id,),
            ).fetchone()
            return int(row["bal"]) if row else 0
        validate_currency(currency)
        row = self.conn.execute(
            """
            SELECT COALESCE(SUM(CASE WHEN side = 'CREDIT' THEN amount ELSE -amount END), 0) AS bal
            FROM ledger_lines
            WHERE account_id = ? AND currency = ?
            """,
            (account_id, currency),
        ).fetchone()
        return int(row["bal"]) if row else 0

    def get_balances_by_currency(self, account_id: str) -> dict[str, int]:
        rows = self.conn.execute(
            """
            SELECT currency,
                   COALESCE(SUM(CASE WHEN side = 'CREDIT' THEN amount ELSE -amount END), 0) AS bal
            FROM ledger_lines
            WHERE account_id = ?
            GROUP BY currency
            ORDER BY currency
            """,
            (account_id,),
        ).fetchall()
        return {str(r["currency"]): int(r["bal"]) for r in rows}

    def trial_balance(self) -> dict[str, int]:
        rows = self.conn.execute(
            """
            SELECT currency,
                   COALESCE(SUM(CASE WHEN side = 'CREDIT' THEN amount ELSE -amount END), 0) AS net
            FROM ledger_lines
            GROUP BY currency
            ORDER BY currency
            """
        ).fetchall()
        return {str(r["currency"]): int(r["net"]) for r in rows}

    def verify_audit_chain(self) -> dict:
        rows = self.conn.execute(
            "SELECT seq, event_type, entity_id, payload_hash, prev_hash, event_hash FROM audit_events ORDER BY seq ASC"
        ).fetchall()
        expected_prev = "0" * 64
        expected_seq = 1
        head_hash = expected_prev
        for r in rows:
            seq = int(r["seq"])
            if seq != expected_seq:
                raise AuditIntegrityError(f"Audit sequence gap: expected {expected_seq}, got {seq}")
            prev_hash = str(r["prev_hash"])
            if prev_hash != expected_prev:
                raise AuditIntegrityError(f"Audit prev_hash broken at seq {seq}")
            recomputed = hashlib.sha256(
                f"{seq}|{prev_hash}|{r['event_type']}|{r['entity_id']}|{r['payload_hash']}".encode("utf-8")
            ).hexdigest()
            if recomputed != str(r["event_hash"]):
                raise AuditIntegrityError(f"Audit hash tampered at seq {seq}")
            expected_prev = recomputed
            head_hash = recomputed
            expected_seq += 1
        return {"valid": True, "event_count": len(rows), "head_hash": head_hash}
EOF

cat <<'EOF' > /app/payclear/fx_engine.py
"""Multi-currency FX quote lock and per-currency clearing bridge (M2)."""

from __future__ import annotations

import json
import sqlite3
from datetime import timedelta
from decimal import Decimal

from .ledger import LedgerService
from .models import (
    CURRENCY_MINOR_UNITS,
    ExpiredQuoteError,
    IdempotencyConflictError,
    PayClearError,
    format_utc,
    parse_utc,
    round_half_even,
    utc_now_iso,
    validate_currency,
    validate_positive_int,
)


class FxEngine:
    def __init__(self, conn: sqlite3.Connection, ledger: LedgerService | None = None) -> None:
        self.conn = conn
        self.ledger = ledger or LedgerService(conn)

    @staticmethod
    def convert_minor(amount_minor: int, base_ccy: str, quote_ccy: str, rate_str: str) -> int:
        validate_positive_int(amount_minor, "amount_minor")
        validate_currency(base_ccy)
        validate_currency(quote_ccy)
        rate = Decimal(str(rate_str))
        if rate <= 0:
            raise PayClearError("FX rate must be positive")
        exp_diff = CURRENCY_MINOR_UNITS[quote_ccy] - CURRENCY_MINOR_UNITS[base_ccy]
        scale = Decimal(10) ** exp_diff
        return round_half_even(Decimal(amount_minor) * rate * scale)

    def create_quote(
        self,
        quote_id: str,
        base_ccy: str,
        quote_ccy: str,
        mid_rate: str,
        spread_bps: int,
        ttl_seconds: int,
        now_utc: str | None = None,
    ) -> dict:
        validate_currency(base_ccy)
        validate_currency(quote_ccy)
        if base_ccy == quote_ccy:
            raise PayClearError("base_ccy and quote_ccy must differ")
        mid = Decimal(str(mid_rate))
        if mid <= 0:
            raise PayClearError("mid_rate must be positive")
        if not isinstance(spread_bps, int) or isinstance(spread_bps, bool) or spread_bps < 0 or spread_bps >= 10000:
            raise PayClearError("spread_bps must be in [0, 9999]")
        if not isinstance(ttl_seconds, int) or isinstance(ttl_seconds, bool) or ttl_seconds <= 0:
            raise PayClearError("ttl_seconds must be positive")

        now_dt = parse_utc(now_utc) if now_utc else parse_utc(utc_now_iso())
        exp_dt = now_dt + timedelta(seconds=ttl_seconds)
        eff = (mid * (Decimal(10000 - spread_bps) / Decimal(10000))).normalize()
        created_s = format_utc(now_dt)
        expires_s = format_utc(exp_dt)
        eff_str = format(eff, "f")

        with self.conn:
            self.conn.execute(
                """
                INSERT INTO fx_quotes
                    (quote_id, base_ccy, quote_ccy, mid_rate, spread_bps, effective_rate, created_at, expires_at, status)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'OPEN')
                """,
                (quote_id, base_ccy, quote_ccy, str(mid), spread_bps, eff_str, created_s, expires_s),
            )
        return {
            "quote_id": quote_id,
            "base_ccy": base_ccy,
            "quote_ccy": quote_ccy,
            "mid_rate": str(mid),
            "spread_bps": spread_bps,
            "effective_rate": eff_str,
            "created_at": created_s,
            "expires_at": expires_s,
            "status": "OPEN",
        }

    def execute_conversion(
        self,
        quote_id: str,
        source_account_id: str,
        target_account_id: str,
        amount_base_minor: int,
        idempotency_key: str,
        now_utc: str | None = None,
    ) -> dict:
        validate_positive_int(amount_base_minor, "amount_base_minor")
        row = self.conn.execute("SELECT * FROM fx_quotes WHERE quote_id = ?", (quote_id,)).fetchone()
        if not row:
            raise ExpiredQuoteError(f"FX quote not found: {quote_id}")

        base_ccy = str(row["base_ccy"])
        quote_ccy = str(row["quote_ccy"])
        mid_rate = str(row["mid_rate"])
        eff_rate = str(row["effective_rate"])

        gross_quote = self.convert_minor(amount_base_minor, base_ccy, quote_ccy, mid_rate)
        net_quote = self.convert_minor(amount_base_minor, base_ccy, quote_ccy, eff_rate)
        spread_fee = gross_quote - net_quote
        if net_quote <= 0 or spread_fee < 0:
            raise PayClearError("Converted FX amount must be positive with non-negative spread")

        lines = [
            {"account_id": source_account_id, "currency": base_ccy, "side": "DEBIT", "amount": amount_base_minor},
            {"account_id": f"SYSTEM:FX_CLEARING:{base_ccy}", "currency": base_ccy, "side": "CREDIT", "amount": amount_base_minor},
            {"account_id": f"SYSTEM:FX_CLEARING:{quote_ccy}", "currency": quote_ccy, "side": "DEBIT", "amount": gross_quote},
            {"account_id": target_account_id, "currency": quote_ccy, "side": "CREDIT", "amount": net_quote},
        ]
        if spread_fee > 0:
            lines.append(
                {"account_id": f"SYSTEM:FX_SPREAD_FEE:{quote_ccy}", "currency": quote_ccy, "side": "CREDIT", "amount": spread_fee}
            )

        # Check idempotency replay before rejecting already-consumed quote
        if row["status"] == "CONSUMED" and row["consumed_by_key"] == idempotency_key:
            # Verify payload matches via ledger idempotency check
            entry_id = self.ledger.post_entry(
                idempotency_key=idempotency_key,
                entry_type="FX_CONVERSION",
                reference_id=quote_id,
                lines=lines,
                now_utc=now_utc,
            )
            cached = json.loads(row["conversion_json"])
            cached["entry_id"] = entry_id
            return cached

        # Check if same idempotency_key was already used with a conflicting payload elsewhere
        existing_je = self.conn.execute(
            "SELECT entry_id FROM journal_entries WHERE idempotency_key = ?", (idempotency_key,)
        ).fetchone()
        if existing_je:
            # Let ledger check hash and raise IdempotencyConflictError if mismatched
            self.ledger.post_entry(
                idempotency_key=idempotency_key,
                entry_type="FX_CONVERSION",
                reference_id=quote_id,
                lines=lines,
                now_utc=now_utc,
            )

        now_dt = parse_utc(now_utc) if now_utc else parse_utc(utc_now_iso())
        exp_dt = parse_utc(str(row["expires_at"]))
        if now_dt > exp_dt:
            with self.conn:
                self.conn.execute("UPDATE fx_quotes SET status = 'EXPIRED' WHERE quote_id = ? AND status = 'OPEN'", (quote_id,))
            raise ExpiredQuoteError(f"FX quote {quote_id} expired at {row['expires_at']}")
        if row["status"] != "OPEN":
            raise ExpiredQuoteError(f"FX quote {quote_id} is already {row['status']}")

        ts = format_utc(now_dt)
        entry_id = self.ledger.post_entry(
            idempotency_key=idempotency_key,
            entry_type="FX_CONVERSION",
            reference_id=quote_id,
            lines=lines,
            metadata={"quote_id": quote_id, "base_ccy": base_ccy, "quote_ccy": quote_ccy},
            now_utc=ts,
        )
        result = {
            "quote_id": quote_id,
            "entry_id": entry_id,
            "base_ccy": base_ccy,
            "quote_ccy": quote_ccy,
            "amount_base_minor": amount_base_minor,
            "gross_quote_minor": gross_quote,
            "net_quote_minor": net_quote,
            "spread_fee_minor": spread_fee,
        }
        with self.conn:
            self.conn.execute(
                "UPDATE fx_quotes SET status = 'CONSUMED', consumed_by_key = ?, conversion_json = ? WHERE quote_id = ?",
                (idempotency_key, json.dumps(result, sort_keys=True), quote_id),
            )
        return result
EOF

cat <<'EOF' > /app/payclear/clearing.py
"""v1 gross USD clearing (preserved) + v2 business-day cutoff, split waterfall, multilateral netting & retry (M3)."""

from __future__ import annotations

import hashlib
import json
import sqlite3
from collections import defaultdict
from datetime import date, timedelta
from decimal import Decimal

from .fx_engine import FxEngine
from .ledger import LedgerService
from .models import (
    IdempotencyConflictError,
    InvalidStateTransitionError,
    PayClearError,
    PaymentNotFoundError,
    parse_utc,
    round_half_even,
    utc_now_iso,
    validate_currency,
    validate_positive_int,
)


def _is_business_day(d: date, holidays: set[str] | None) -> bool:
    if d.weekday() >= 5:
        return False
    if holidays and d.isoformat() in holidays:
        return False
    return True


def add_business_days(start_date_iso: str, n_days: int, holidays: set[str] | None = None) -> str:
    if n_days < 0:
        raise PayClearError("n_days must be non-negative")
    cur = date.fromisoformat(start_date_iso)
    remaining = n_days
    while remaining > 0:
        cur += timedelta(days=1)
        if _is_business_day(cur, holidays):
            remaining -= 1
    while not _is_business_day(cur, holidays):
        cur += timedelta(days=1)
    return cur.isoformat()


def effective_clearing_date(
    captured_at_iso: str,
    cutoff_hour_utc: int = 16,
    holidays: set[str] | None = None,
) -> str:
    dt = parse_utc(captured_at_iso)
    cur = dt.date()
    after_cutoff = (
        dt.hour > cutoff_hour_utc
        or (dt.hour == cutoff_hour_utc and (dt.minute > 0 or dt.second > 0 or dt.microsecond > 0))
    )
    if after_cutoff:
        cur += timedelta(days=1)
    while not _is_business_day(cur, holidays):
        cur += timedelta(days=1)
    return cur.isoformat()


class ClearingService:
    def __init__(self, conn: sqlite3.Connection) -> None:
        self.conn = conn
        self.ledger = LedgerService(conn)
        self.fx = FxEngine(conn, self.ledger)

    # ---------------- v1 Legacy Backwards-Compatible Methods ----------------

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
        ts = created_at or utc_now_iso()
        fee_cents = (amount_cents * fee_bps) // 10000
        net_cents = amount_cents - fee_cents

        acq = "EXTERNAL:ACQUIRER:USD"
        fee_acc = "SYSTEM:PLATFORM_FEE:USD"
        pay_acc = f"MERCHANT:{merchant_id}:PAYABLE"
        self.ledger.ensure_account(acq, "EXTERNAL_ACQUIRER", "SYSTEM", ts)
        self.ledger.ensure_account(fee_acc, "PLATFORM_FEE", "SYSTEM", ts)
        self.ledger.ensure_account(pay_acc, "MERCHANT_PAYABLE", merchant_id, ts)

        has_v2 = self.ledger._has_v2_columns()
        with self.conn:
            if has_v2:
                self.conn.execute(
                    """
                    INSERT INTO payments
                        (payment_id, merchant_id, amount_cents, fee_cents, net_cents, status, created_at,
                         currency, settlement_ccy, platform_fee_minor, clearing_date, version)
                    VALUES (?, ?, ?, ?, ?, 'CAPTURED', ?, 'USD', 'USD', ?, ?, 1)
                    """,
                    (payment_id, merchant_id, amount_cents, fee_cents, net_cents, ts, fee_cents, ts[:10]),
                )
            else:
                self.conn.execute(
                    """
                    INSERT INTO payments (payment_id, merchant_id, amount_cents, fee_cents, net_cents, status, created_at)
                    VALUES (?, ?, ?, ?, ?, 'CAPTURED', ?)
                    """,
                    (payment_id, merchant_id, amount_cents, fee_cents, net_cents, ts),
                )

        if has_v2:
            lines = [{"account_id": acq, "currency": "USD", "side": "DEBIT", "amount": amount_cents}]
            if fee_cents > 0:
                lines.append({"account_id": fee_acc, "currency": "USD", "side": "CREDIT", "amount": fee_cents})
            if net_cents > 0:
                lines.append({"account_id": pay_acc, "currency": "USD", "side": "CREDIT", "amount": net_cents})
            self.ledger.post_entry(
                idempotency_key=f"legacy-cap:{payment_id}",
                entry_type="LEGACY_CAPTURE",
                reference_id=payment_id,
                lines=lines,
                now_utc=ts,
                explicit_entry_id=f"cap-v1-{payment_id}",
            )
        else:
            with self.conn:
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
        row = self.conn.execute("SELECT * FROM payments WHERE payment_id = ?", (payment_id,)).fetchone()
        if not row:
            raise PaymentNotFoundError(f"Unknown payment {payment_id}")
        if row["status"] != "CAPTURED":
            raise PayClearError(f"Payment {payment_id} already {row['status']}")

        ts = created_at or utc_now_iso()
        merchant_id = str(row["merchant_id"])
        net_cents = int(row["net_cents"])
        pay_acc = f"MERCHANT:{merchant_id}:PAYABLE"
        bank_acc = "EXTERNAL:BANK:USD"
        self.ledger.ensure_account(bank_acc, "EXTERNAL_BANK", "SYSTEM", ts)

        payout_id = f"po-v1-{payment_id}"
        with self.conn:
            self.conn.execute("UPDATE payments SET status = 'SETTLED' WHERE payment_id = ?", (payment_id,))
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

    # ---------------- v2 Evolved Cross-Module Methods (M3) ----------------

    def capture_payment_v2(
        self,
        payment_id: str,
        merchant_id: str,
        amount_minor: int,
        currency: str,
        captured_at_utc: str,
        idempotency_key: str,
        platform_fee_bps: int = 200,
        rail_fee_bps: int = 50,
        reserve_bps: int = 1000,
        reserve_hold_days: int = 3,
        settlement_ccy: str | None = None,
        fx_quote_id: str | None = None,
        splits: list[dict] | None = None,
        cutoff_hour_utc: int = 16,
        holidays: set[str] | None = None,
    ) -> dict:
        validate_positive_int(amount_minor, "amount_minor")
        validate_currency(currency)
        target_ccy = validate_currency(settlement_ccy or currency)
        if platform_fee_bps < 0 or rail_fee_bps < 0 or reserve_bps < 0:
            raise PayClearError("Fee and reserve bps must be non-negative")
        if platform_fee_bps + rail_fee_bps + reserve_bps > 10000:
            raise PayClearError("Combined fee + reserve bps cannot exceed 10000")

        norm_splits = sorted(
            [{"merchant_id": str(s["merchant_id"]), "bps": int(s["bps"])} for s in (splits or [])],
            key=lambda x: (x["merchant_id"], x["bps"]),
        )
        if sum(s["bps"] for s in norm_splits) > 10000 or any(s["bps"] < 0 for s in norm_splits):
            raise PayClearError("Invalid sub-merchant splits bps")

        payload_obj = {
            "payment_id": payment_id,
            "merchant_id": merchant_id,
            "amount_minor": amount_minor,
            "currency": currency,
            "captured_at_utc": captured_at_utc,
            "platform_fee_bps": platform_fee_bps,
            "rail_fee_bps": rail_fee_bps,
            "reserve_bps": reserve_bps,
            "reserve_hold_days": reserve_hold_days,
            "settlement_ccy": target_ccy,
            "fx_quote_id": fx_quote_id,
            "splits": norm_splits,
        }
        payload_hash = hashlib.sha256(
            json.dumps(payload_obj, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()

        existing = self.conn.execute(
            "SELECT * FROM payments WHERE idempotency_key = ?", (idempotency_key,)
        ).fetchone()
        if existing:
            if str(existing["payload_hash"]) != payload_hash:
                raise IdempotencyConflictError(f"Idempotency conflict on capture_payment_v2 key {idempotency_key}")
            return {
                "payment_id": str(existing["payment_id"]),
                "merchant_id": str(existing["merchant_id"]),
                "currency": str(existing["currency"]),
                "settlement_ccy": str(existing["settlement_ccy"]),
                "amount_minor": int(existing["amount_cents"]),
                "platform_fee_minor": int(existing["platform_fee_minor"]),
                "rail_fee_minor": int(existing["rail_fee_minor"]),
                "reserve_hold_minor": int(existing["reserve_hold_minor"]),
                "net_merchant_minor": int(existing["net_cents"]),
                "clearing_date": str(existing["clearing_date"]),
                "fx_converted": bool(existing["fx_converted"]),
                "splits": json.loads(str(existing["splits_json"])),
                "status": str(existing["status"]),
            }

        platform_fee = round_half_even(Decimal(amount_minor) * Decimal(platform_fee_bps) / Decimal(10000))
        rail_fee = round_half_even(Decimal(amount_minor) * Decimal(rail_fee_bps) / Decimal(10000))
        reserve_hold = round_half_even(Decimal(amount_minor) * Decimal(reserve_bps) / Decimal(10000))
        distributable = amount_minor - platform_fee - rail_fee - reserve_hold
        if distributable < 0:
            raise PayClearError("Fees and reserve exceed payment amount")

        allocated_splits: list[dict] = []
        sub_total = 0
        for sp in norm_splits:
            share = round_half_even(Decimal(distributable) * Decimal(sp["bps"]) / Decimal(10000))
            sub_total += share
            allocated_splits.append({"merchant_id": sp["merchant_id"], "bps": sp["bps"], "amount_minor": share})
        primary_share = distributable - sub_total
        if primary_share < 0:
            raise PayClearError("Sub-merchant split shares exceed distributable amount")

        clearing_date = effective_clearing_date(captured_at_utc, cutoff_hour_utc=cutoff_hour_utc, holidays=holidays)

        lines = [
            {"account_id": f"EXTERNAL:ACQUIRER:{currency}", "currency": currency, "side": "DEBIT", "amount": amount_minor}
        ]
        if platform_fee > 0:
            lines.append(
                {"account_id": f"SYSTEM:PLATFORM_FEE:{currency}", "currency": currency, "side": "CREDIT", "amount": platform_fee}
            )
        if rail_fee > 0:
            lines.append(
                {"account_id": f"SYSTEM:RAIL_FEE:{currency}", "currency": currency, "side": "CREDIT", "amount": rail_fee}
            )
        if reserve_hold > 0:
            lines.append(
                {"account_id": f"MERCHANT:{merchant_id}:RESERVE", "currency": currency, "side": "CREDIT", "amount": reserve_hold}
            )
        if primary_share > 0:
            lines.append(
                {"account_id": f"MERCHANT:{merchant_id}:PAYABLE", "currency": currency, "side": "CREDIT", "amount": primary_share}
            )
        for sp in allocated_splits:
            if sp["amount_minor"] > 0:
                lines.append(
                    {
                        "account_id": f"MERCHANT:{sp['merchant_id']}:PAYABLE",
                        "currency": currency,
                        "side": "CREDIT",
                        "amount": sp["amount_minor"],
                    }
                )

        fx_converted = False
        fx_result = None
        if target_ccy != currency:
            if not fx_quote_id:
                raise PayClearError("fx_quote_id required when settlement_ccy differs from currency")

        # Post capture entry first
        self.ledger.post_entry(
            idempotency_key=f"cap-v2:{idempotency_key}",
            entry_type="CAPTURE_V2",
            reference_id=payment_id,
            lines=lines,
            metadata={"merchant_id": merchant_id, "clearing_date": clearing_date},
            now_utc=captured_at_utc,
        )

        # Execute FX conversion for primary merchant share if cross-currency
        if target_ccy != currency and primary_share > 0:
            fx_result = self.fx.execute_conversion(
                quote_id=fx_quote_id,  # type: ignore[arg-type]
                source_account_id=f"MERCHANT:{merchant_id}:PAYABLE",
                target_account_id=f"MERCHANT:{merchant_id}:PAYABLE",
                amount_base_minor=primary_share,
                idempotency_key=f"fx-cap-v2:{idempotency_key}",
                now_utc=captured_at_utc,
            )
            fx_converted = True

        with self.conn:
            self.conn.execute(
                """
                INSERT INTO payments
                    (payment_id, merchant_id, amount_cents, fee_cents, net_cents, status, created_at,
                     currency, settlement_ccy, platform_fee_minor, rail_fee_minor, reserve_hold_minor,
                     clearing_date, fx_quote_id, fx_converted, idempotency_key, payload_hash, version, splits_json)
                VALUES (?, ?, ?, ?, ?, 'CAPTURED', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 2, ?)
                """,
                (
                    payment_id,
                    merchant_id,
                    amount_minor,
                    platform_fee + rail_fee,
                    primary_share,
                    captured_at_utc,
                    currency,
                    target_ccy,
                    platform_fee,
                    rail_fee,
                    reserve_hold,
                    clearing_date,
                    fx_quote_id,
                    1 if fx_converted else 0,
                    idempotency_key,
                    payload_hash,
                    json.dumps(allocated_splits, sort_keys=True),
                ),
            )
            if reserve_hold > 0:
                mature_date = add_business_days(clearing_date, reserve_hold_days, holidays=holidays)
                self.conn.execute(
                    """
                    INSERT INTO reserve_holds
                        (hold_id, payment_id, merchant_id, currency, original_amount_minor, remaining_amount_minor,
                         mature_date, status, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, 'HELD', ?)
                    """,
                    (
                        f"rsv-{payment_id}",
                        payment_id,
                        merchant_id,
                        currency,
                        reserve_hold,
                        reserve_hold,
                        mature_date,
                        captured_at_utc,
                    ),
                )

        res = {
            "payment_id": payment_id,
            "merchant_id": merchant_id,
            "currency": currency,
            "settlement_ccy": target_ccy,
            "amount_minor": amount_minor,
            "platform_fee_minor": platform_fee,
            "rail_fee_minor": rail_fee,
            "reserve_hold_minor": reserve_hold,
            "net_merchant_minor": primary_share,
            "clearing_date": clearing_date,
            "fx_converted": fx_converted,
            "splits": allocated_splits,
            "status": "CAPTURED",
        }
        if fx_result:
            res["fx"] = fx_result
        return res

    def _build_batch_summary(self, batch_id: str) -> dict:
        b = self.conn.execute("SELECT * FROM clearing_batches WHERE batch_id = ?", (batch_id,)).fetchone()
        insts = self.conn.execute(
            "SELECT * FROM settlement_instructions WHERE batch_id = ? ORDER BY merchant_id", (batch_id,)
        ).fetchall()
        return {
            "batch_id": str(b["batch_id"]),
            "batch_date": str(b["batch_date"]),
            "currency": str(b["currency"]),
            "status": str(b["status"]),
            "gross_inflow_minor": int(b["gross_inflow_minor"]),
            "gross_outflow_minor": int(b["gross_outflow_minor"]),
            "net_payout_minor": int(b["net_payout_minor"]),
            "item_count": int(b["item_count"]),
            "instruction_count": int(b["instruction_count"]),
            "instructions": [
                {
                    "instruction_ref": str(i["instruction_ref"]),
                    "merchant_id": str(i["merchant_id"]),
                    "currency": str(i["currency"]),
                    "amount_minor": int(i["amount_minor"]),
                    "gross_inflow_minor": int(i["gross_inflow_minor"]),
                    "gross_outflow_minor": int(i["gross_outflow_minor"]),
                    "item_count": int(i["item_count"]),
                    "fx_involved": bool(i["fx_involved"]),
                    "status": str(i["status"]),
                    "entry_id": i["entry_id"],
                }
                for i in insts
            ],
        }

    def run_clearing_batch(
        self,
        batch_id: str,
        batch_date: str,
        currency: str,
        now_utc: str | None = None,
        holidays: set[str] | None = None,
        simulate_fail_after: int | None = None,
    ) -> dict:
        validate_currency(currency)
        ts = now_utc or utc_now_iso()

        existing = self.conn.execute("SELECT * FROM clearing_batches WHERE batch_id = ?", (batch_id,)).fetchone()
        if existing:
            if existing["status"] == "SETTLED":
                return self._build_batch_summary(batch_id)
            raise InvalidStateTransitionError(
                f"Batch {batch_id} already exists in status {existing['status']}; use retry_clearing_batch"
            )

        # 1. Release matured rolling reserves in this currency
        matured_holds = self.conn.execute(
            """
            SELECT * FROM reserve_holds
            WHERE currency = ? AND status = 'HELD' AND remaining_amount_minor > 0 AND mature_date <= ?
            ORDER BY hold_id
            """,
            (currency, batch_date),
        ).fetchall()

        merchant_inflow: dict[str, int] = defaultdict(int)
        merchant_outflow: dict[str, int] = defaultdict(int)
        merchant_items: dict[str, int] = defaultdict(int)
        merchant_fx: dict[str, bool] = defaultdict(bool)
        candidate_merchants: set[str] = set()

        for h in matured_holds:
            rem = int(h["remaining_amount_minor"])
            mid = str(h["merchant_id"])
            hid = str(h["hold_id"])
            self.ledger.post_entry(
                idempotency_key=f"rsv-rel:{batch_id}:{hid}",
                entry_type="RESERVE_RELEASE",
                reference_id=hid,
                lines=[
                    {"account_id": f"MERCHANT:{mid}:RESERVE", "currency": currency, "side": "DEBIT", "amount": rem},
                    {"account_id": f"MERCHANT:{mid}:PAYABLE", "currency": currency, "side": "CREDIT", "amount": rem},
                ],
                metadata={"batch_id": batch_id, "hold_id": hid},
                now_utc=ts,
            )
            with self.conn:
                self.conn.execute(
                    "UPDATE reserve_holds SET remaining_amount_minor = 0, status = 'RELEASED', released_batch_id = ? WHERE hold_id = ?",
                    (batch_id, hid),
                )
            merchant_inflow[mid] += rem
            merchant_items[mid] += 1
            candidate_merchants.add(mid)

        # 2. Collect eligible v2 captured payments for this currency and clearing window
        elig_payments = self.conn.execute(
            """
            SELECT * FROM payments
            WHERE version = 2 AND status = 'CAPTURED' AND settlement_ccy = ? AND clearing_date <= ?
            ORDER BY payment_id
            """,
            (currency, batch_date),
        ).fetchall()

        elig_payment_ids: list[str] = []
        for p in elig_payments:
            pid = str(p["payment_id"])
            mid = str(p["merchant_id"])
            elig_payment_ids.append(pid)
            candidate_merchants.add(mid)
            merchant_items[mid] += 1
            if int(p["fx_converted"]):
                merchant_fx[mid] = True
                # Estimate inflow in settlement_ccy from quote conversion record
                qrow = self.conn.execute(
                    "SELECT conversion_json FROM fx_quotes WHERE quote_id = ?", (p["fx_quote_id"],)
                ).fetchone()
                if qrow and qrow["conversion_json"]:
                    merchant_inflow[mid] += int(json.loads(qrow["conversion_json"])["net_quote_minor"])
            else:
                merchant_inflow[mid] += int(p["net_cents"])
            for sp in json.loads(str(p["splits_json"] or "[]")):
                smid = str(sp["merchant_id"])
                samt = int(sp.get("amount_minor", 0))
                if samt > 0 and str(p["currency"]) == currency:
                    candidate_merchants.add(smid)
                    merchant_inflow[smid] += samt
                    merchant_items[smid] += 1

        # Include any merchant with positive payable (e.g. from WON chargebacks or splits) or open clawbacks
        cb_rows = self.conn.execute(
            "SELECT DISTINCT merchant_id FROM clawbacks WHERE currency = ? AND status = 'OPEN' AND remaining_amount_minor > 0",
            (currency,),
        ).fetchall()
        for r in cb_rows:
            candidate_merchants.add(str(r["merchant_id"]))

        pay_rows = self.conn.execute(
            """
            SELECT account_id,
                   COALESCE(SUM(CASE WHEN side = 'CREDIT' THEN amount ELSE -amount END), 0) AS bal
            FROM ledger_lines
            WHERE currency = ? AND account_id LIKE 'MERCHANT:%:PAYABLE'
            GROUP BY account_id
            HAVING bal > 0
            """,
            (currency,),
        ).fetchall()
        # Exclude purely legacy v1-only unsettled balances unless they have v2 activity in this batch
        v1_only_unsettled = {
            str(r["merchant_id"])
            for r in self.conn.execute("SELECT DISTINCT merchant_id FROM payments WHERE version = 1 AND status = 'CAPTURED'").fetchall()
        }
        for r in pay_rows:
            mid = str(r["account_id"]).split(":")[1]
            if mid not in v1_only_unsettled or mid in candidate_merchants:
                candidate_merchants.add(mid)

        # 3. Apply clawback offsets & construct multilateral netted settlement instructions
        instructions_to_create: list[dict] = []
        total_inflow = 0
        total_outflow = 0
        total_net = 0
        total_items = 0

        for mid in sorted(candidate_merchants):
            payable_bal = self.ledger.get_balance(f"MERCHANT:{mid}:PAYABLE", currency)
            # Protect any legacy v1 unsettled balance AND any post-cutoff (future clearing_date > batch_date) v2 balance
            v1_reserved = 0
            if currency == "USD":
                v1_r = self.conn.execute(
                    "SELECT COALESCE(SUM(net_cents), 0) FROM payments WHERE version = 1 AND status = 'CAPTURED' AND merchant_id = ?",
                    (mid,),
                ).fetchone()
                v1_reserved = int(v1_r[0]) if v1_r else 0

            future_v2_reserved = 0
            fut_rows = self.conn.execute(
                """
                SELECT * FROM payments
                WHERE version = 2 AND status = 'CAPTURED' AND clearing_date > ?
                """,
                (batch_date,),
            ).fetchall()
            for fp in fut_rows:
                if str(fp["merchant_id"]) == mid and str(fp["settlement_ccy"]) == currency:
                    if int(fp["fx_converted"]):
                        qrow = self.conn.execute(
                            "SELECT conversion_json FROM fx_quotes WHERE quote_id = ?", (fp["fx_quote_id"],)
                        ).fetchone()
                        if qrow and qrow["conversion_json"]:
                            future_v2_reserved += int(json.loads(qrow["conversion_json"])["net_quote_minor"])
                    else:
                        future_v2_reserved += int(fp["net_cents"])
                if str(fp["currency"]) == currency:
                    for sp in json.loads(str(fp["splits_json"] or "[]")):
                        if str(sp["merchant_id"]) == mid:
                            future_v2_reserved += int(sp.get("amount_minor", 0))

            available_payable = max(0, payable_bal - v1_reserved - future_v2_reserved)

            open_cbs = self.conn.execute(
                """
                SELECT * FROM clawbacks
                WHERE merchant_id = ? AND currency = ? AND status = 'OPEN' AND remaining_amount_minor > 0
                ORDER BY created_at ASC, clawback_id ASC
                """,
                (mid, currency),
            ).fetchall()

            clawback_applied = 0
            for cb in open_cbs:
                if available_payable <= 0:
                    break
                rem = int(cb["remaining_amount_minor"])
                take = min(available_payable, rem)
                if take <= 0:
                    continue
                cbid = str(cb["clawback_id"])
                self.ledger.post_entry(
                    idempotency_key=f"cb-offset:{batch_id}:{cbid}",
                    entry_type="CLAWBACK_OFFSET",
                    reference_id=cbid,
                    lines=[
                        {"account_id": f"MERCHANT:{mid}:PAYABLE", "currency": currency, "side": "DEBIT", "amount": take},
                        {"account_id": f"MERCHANT:{mid}:CLAWBACK_RECEIVABLE", "currency": currency, "side": "CREDIT", "amount": take},
                    ],
                    metadata={"batch_id": batch_id, "clawback_id": cbid},
                    now_utc=ts,
                )
                new_rem = rem - take
                new_status = "SETTLED" if new_rem == 0 else "OPEN"
                with self.conn:
                    self.conn.execute(
                        "UPDATE clawbacks SET remaining_amount_minor = ?, status = ?, updated_at = ? WHERE clawback_id = ?",
                        (new_rem, new_status, ts, cbid),
                    )
                available_payable -= take
                clawback_applied += take
                merchant_outflow[mid] += take
                merchant_items[mid] += 1

            net_payout = available_payable
            inflow_m = max(merchant_inflow[mid], net_payout + clawback_applied)
            outflow_m = merchant_outflow[mid]
            items_m = max(merchant_items[mid], 1 if net_payout > 0 else 0)

            total_inflow += inflow_m
            total_outflow += outflow_m
            total_items += items_m

            if net_payout > 0:
                total_net += net_payout
                instructions_to_create.append(
                    {
                        "instruction_ref": f"STL-{batch_id}-{mid}-{currency}",
                        "merchant_id": mid,
                        "currency": currency,
                        "amount_minor": net_payout,
                        "gross_inflow_minor": inflow_m,
                        "gross_outflow_minor": outflow_m,
                        "item_count": items_m,
                        "fx_involved": 1 if merchant_fx[mid] else 0,
                    }
                )

        with self.conn:
            self.conn.execute(
                """
                INSERT INTO clearing_batches
                    (batch_id, batch_date, currency, status, gross_inflow_minor, gross_outflow_minor,
                     net_payout_minor, item_count, instruction_count, created_at, updated_at)
                VALUES (?, ?, ?, 'OPEN', ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    batch_id,
                    batch_date,
                    currency,
                    total_inflow,
                    total_outflow,
                    total_net,
                    total_items,
                    len(instructions_to_create),
                    ts,
                    ts,
                ),
            )
            for pid in elig_payment_ids:
                self.conn.execute("UPDATE payments SET batch_id = ? WHERE payment_id = ?", (batch_id, pid))
            for inst in instructions_to_create:
                self.conn.execute(
                    """
                    INSERT INTO settlement_instructions
                        (instruction_ref, batch_id, merchant_id, currency, amount_minor, gross_inflow_minor,
                         gross_outflow_minor, item_count, fx_involved, status, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'PENDING', ?, ?)
                    """,
                    (
                        inst["instruction_ref"],
                        batch_id,
                        inst["merchant_id"],
                        inst["currency"],
                        inst["amount_minor"],
                        inst["gross_inflow_minor"],
                        inst["gross_outflow_minor"],
                        inst["item_count"],
                        inst["fx_involved"],
                        ts,
                        ts,
                    ),
                )

        return self._execute_pending_instructions(batch_id, ts, simulate_fail_after=simulate_fail_after)

    def _execute_pending_instructions(
        self,
        batch_id: str,
        ts: str,
        simulate_fail_after: int | None = None,
    ) -> dict:
        pending = self.conn.execute(
            "SELECT * FROM settlement_instructions WHERE batch_id = ? AND status = 'PENDING' ORDER BY merchant_id",
            (batch_id,),
        ).fetchall()

        settled_this_call = 0
        for inst in pending:
            if simulate_fail_after is not None and settled_this_call >= simulate_fail_after:
                with self.conn:
                    self.conn.execute(
                        "UPDATE clearing_batches SET status = 'PARTIAL_FAILED', updated_at = ? WHERE batch_id = ?",
                        (ts, batch_id),
                    )
                return self._build_batch_summary(batch_id)

            ref = str(inst["instruction_ref"])
            mid = str(inst["merchant_id"])
            ccy = str(inst["currency"])
            amt = int(inst["amount_minor"])
            entry_id = self.ledger.post_entry(
                idempotency_key=f"settle:{ref}",
                entry_type="SETTLEMENT_PAYOUT",
                reference_id=ref,
                lines=[
                    {"account_id": f"MERCHANT:{mid}:PAYABLE", "currency": ccy, "side": "DEBIT", "amount": amt},
                    {"account_id": f"EXTERNAL:BANK:{ccy}", "currency": ccy, "side": "CREDIT", "amount": amt},
                ],
                metadata={"batch_id": batch_id, "merchant_id": mid},
                now_utc=ts,
            )
            with self.conn:
                self.conn.execute(
                    "UPDATE settlement_instructions SET status = 'SETTLED', entry_id = ?, updated_at = ? WHERE instruction_ref = ?",
                    (entry_id, ts, ref),
                )
            settled_this_call += 1

        with self.conn:
            self.conn.execute(
                "UPDATE payments SET status = 'SETTLED' WHERE batch_id = ? AND status = 'CAPTURED'",
                (batch_id,),
            )
            self.conn.execute(
                "UPDATE clearing_batches SET status = 'SETTLED', updated_at = ? WHERE batch_id = ?",
                (ts, batch_id),
            )
        return self._build_batch_summary(batch_id)

    def retry_clearing_batch(self, batch_id: str, now_utc: str | None = None) -> dict:
        ts = now_utc or utc_now_iso()
        b = self.conn.execute("SELECT * FROM clearing_batches WHERE batch_id = ?", (batch_id,)).fetchone()
        if not b:
            raise InvalidStateTransitionError(f"Unknown clearing batch: {batch_id}")
        if b["status"] == "SETTLED":
            return self._build_batch_summary(batch_id)
        if b["status"] != "PARTIAL_FAILED":
            raise InvalidStateTransitionError(f"Cannot retry batch {batch_id} in status {b['status']}")
        return self._execute_pending_instructions(batch_id, ts, simulate_fail_after=None)
EOF

cat <<'EOF' > /app/payclear/disputes.py
"""Rolling reserve coordination, partial/full refunds, chargeback lifecycle & clawback engine (M4)."""

from __future__ import annotations

import hashlib
import json
import sqlite3
from decimal import Decimal

from .ledger import LedgerService
from .models import (
    IdempotencyConflictError,
    InvalidStateTransitionError,
    OverRefundError,
    PayClearError,
    PaymentNotFoundError,
    round_half_even,
    utc_now_iso,
    validate_positive_int,
)


class DisputeEngine:
    def __init__(self, conn: sqlite3.Connection, ledger: LedgerService | None = None) -> None:
        self.conn = conn
        self.ledger = ledger or LedgerService(conn)

    def _draw_merchant_reserve_holds(self, merchant_id: str, currency: str, max_draw: int, payment_id: str | None = None) -> int:
        """Reduce HELD reserve_holds rows in deterministic order up to max_draw."""
        if max_draw <= 0:
            return 0
        if payment_id:
            holds = self.conn.execute(
                """
                SELECT hold_id, remaining_amount_minor FROM reserve_holds
                WHERE payment_id = ? AND currency = ? AND status = 'HELD' AND remaining_amount_minor > 0
                ORDER BY hold_id
                """,
                (payment_id, currency),
            ).fetchall()
        else:
            holds = self.conn.execute(
                """
                SELECT hold_id, remaining_amount_minor FROM reserve_holds
                WHERE merchant_id = ? AND currency = ? AND status = 'HELD' AND remaining_amount_minor > 0
                ORDER BY mature_date ASC, hold_id ASC
                """,
                (merchant_id, currency),
            ).fetchall()

        drawn = 0
        for h in holds:
            if drawn >= max_draw:
                break
            rem = int(h["remaining_amount_minor"])
            take = min(rem, max_draw - drawn)
            if take <= 0:
                continue
            new_rem = rem - take
            new_st = "DRAWN" if new_rem == 0 else "HELD"
            self.conn.execute(
                "UPDATE reserve_holds SET remaining_amount_minor = ?, status = ? WHERE hold_id = ?",
                (new_rem, new_st, str(h["hold_id"])),
            )
            drawn += take
        return drawn

    def process_refund(
        self,
        refund_id: str,
        payment_id: str,
        amount_minor: int,
        idempotency_key: str,
        refund_platform_fee: bool = False,
        now_utc: str | None = None,
    ) -> dict:
        validate_positive_int(amount_minor, "amount_minor")
        ts = now_utc or utc_now_iso()

        payload_hash = hashlib.sha256(
            json.dumps(
                {
                    "refund_id": refund_id,
                    "payment_id": payment_id,
                    "amount_minor": amount_minor,
                    "refund_platform_fee": bool(refund_platform_fee),
                },
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
        ).hexdigest()

        existing = self.conn.execute(
            "SELECT * FROM refunds WHERE idempotency_key = ?", (idempotency_key,)
        ).fetchone()
        if existing:
            if str(existing["payload_hash"]) != payload_hash:
                raise IdempotencyConflictError(f"Idempotency conflict on refund key {idempotency_key}")
            return {
                "refund_id": str(existing["refund_id"]),
                "payment_id": str(existing["payment_id"]),
                "merchant_id": str(existing["merchant_id"]),
                "currency": str(existing["currency"]),
                "amount_minor": int(existing["amount_minor"]),
                "fee_refund_minor": int(existing["fee_refund_minor"]),
                "reserve_release_minor": int(existing["reserve_release_minor"]),
                "clawback_created_minor": int(existing["clawback_created_minor"]),
                "entry_id": str(existing["entry_id"]),
            }

        pay = self.conn.execute("SELECT * FROM payments WHERE payment_id = ?", (payment_id,)).fetchone()
        if not pay:
            raise PaymentNotFoundError(f"Unknown payment {payment_id}")

        orig_amt = int(pay["amount_cents"])
        already_ref = int(
            self.conn.execute(
                "SELECT COALESCE(SUM(amount_minor), 0) FROM refunds WHERE payment_id = ?", (payment_id,)
            ).fetchone()[0]
        )
        if already_ref + amount_minor > orig_amt:
            raise OverRefundError(
                f"Refund {amount_minor} plus prior {already_ref} exceeds payment amount {orig_amt}"
            )

        mid = str(pay["merchant_id"])
        ccy = str(pay["currency"])
        orig_fee = int(pay["platform_fee_minor"])
        orig_rsv = int(pay["reserve_hold_minor"])

        fee_refund = (
            round_half_even(Decimal(orig_fee) * Decimal(amount_minor) / Decimal(orig_amt))
            if (refund_platform_fee and orig_fee > 0)
            else 0
        )
        merchant_need = amount_minor - fee_refund

        # Proportional reserve draw cap from this payment's held reserve
        prop_rsv = (
            round_half_even(Decimal(orig_rsv) * Decimal(amount_minor) / Decimal(orig_amt))
            if orig_rsv > 0
            else 0
        )
        rsv_cap = min(merchant_need, prop_rsv)
        rsv_avail_ledger = max(0, self.ledger.get_balance(f"MERCHANT:{mid}:RESERVE", ccy))
        with self.conn:
            from_reserve = self._draw_merchant_reserve_holds(mid, ccy, min(rsv_cap, rsv_avail_ledger), payment_id=payment_id)

        rem_need = merchant_need - from_reserve
        payable_avail = max(0, self.ledger.get_balance(f"MERCHANT:{mid}:PAYABLE", ccy))
        from_payable = min(rem_need, payable_avail)
        clawback_created = rem_need - from_payable

        lines = [
            {"account_id": f"EXTERNAL:ACQUIRER:{ccy}", "currency": ccy, "side": "CREDIT", "amount": amount_minor}
        ]
        if fee_refund > 0:
            lines.append({"account_id": f"SYSTEM:PLATFORM_FEE:{ccy}", "currency": ccy, "side": "DEBIT", "amount": fee_refund})
        if from_reserve > 0:
            lines.append({"account_id": f"MERCHANT:{mid}:RESERVE", "currency": ccy, "side": "DEBIT", "amount": from_reserve})
        if from_payable > 0:
            lines.append({"account_id": f"MERCHANT:{mid}:PAYABLE", "currency": ccy, "side": "DEBIT", "amount": from_payable})
        if clawback_created > 0:
            lines.append(
                {"account_id": f"MERCHANT:{mid}:CLAWBACK_RECEIVABLE", "currency": ccy, "side": "DEBIT", "amount": clawback_created}
            )

        entry_id = self.ledger.post_entry(
            idempotency_key=f"refund:{idempotency_key}",
            entry_type="REFUND",
            reference_id=refund_id,
            lines=lines,
            metadata={"payment_id": payment_id, "merchant_id": mid},
            now_utc=ts,
        )

        with self.conn:
            self.conn.execute(
                """
                INSERT INTO refunds
                    (refund_id, payment_id, merchant_id, currency, amount_minor, fee_refund_minor,
                     reserve_release_minor, clawback_created_minor, idempotency_key, payload_hash, entry_id, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    refund_id,
                    payment_id,
                    mid,
                    ccy,
                    amount_minor,
                    fee_refund,
                    from_reserve,
                    clawback_created,
                    idempotency_key,
                    payload_hash,
                    entry_id,
                    ts,
                ),
            )
            if clawback_created > 0:
                self.conn.execute(
                    """
                    INSERT INTO clawbacks
                        (clawback_id, merchant_id, currency, source_type, source_id,
                         original_amount_minor, remaining_amount_minor, status, created_at, updated_at)
                    VALUES (?, ?, ?, 'REFUND', ?, ?, ?, 'OPEN', ?, ?)
                    """,
                    (f"cb-ref-{refund_id}", mid, ccy, refund_id, clawback_created, clawback_created, ts, ts),
                )

        return {
            "refund_id": refund_id,
            "payment_id": payment_id,
            "merchant_id": mid,
            "currency": ccy,
            "amount_minor": amount_minor,
            "fee_refund_minor": fee_refund,
            "reserve_release_minor": from_reserve,
            "clawback_created_minor": clawback_created,
            "entry_id": entry_id,
        }

    def open_chargeback(
        self,
        dispute_id: str,
        payment_id: str,
        amount_minor: int,
        reason_code: str,
        dispute_fee_minor: int,
        idempotency_key: str,
        now_utc: str | None = None,
    ) -> dict:
        validate_positive_int(amount_minor, "amount_minor")
        if not isinstance(dispute_fee_minor, int) or isinstance(dispute_fee_minor, bool) or dispute_fee_minor < 0:
            raise PayClearError("dispute_fee_minor must be a non-negative integer")
        ts = now_utc or utc_now_iso()

        payload_hash = hashlib.sha256(
            json.dumps(
                {
                    "dispute_id": dispute_id,
                    "payment_id": payment_id,
                    "amount_minor": amount_minor,
                    "reason_code": reason_code,
                    "dispute_fee_minor": dispute_fee_minor,
                },
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
        ).hexdigest()

        existing = self.conn.execute(
            "SELECT * FROM disputes WHERE open_idempotency_key = ?", (idempotency_key,)
        ).fetchone()
        if existing:
            if str(existing["open_payload_hash"]) != payload_hash:
                raise IdempotencyConflictError(f"Idempotency conflict on open_chargeback key {idempotency_key}")
            return {
                "dispute_id": str(existing["dispute_id"]),
                "payment_id": str(existing["payment_id"]),
                "merchant_id": str(existing["merchant_id"]),
                "currency": str(existing["currency"]),
                "amount_minor": int(existing["amount_minor"]),
                "dispute_fee_minor": int(existing["dispute_fee_minor"]),
                "status": str(existing["status"]),
                "entry_id": str(existing["open_entry_id"]),
            }

        pay = self.conn.execute("SELECT * FROM payments WHERE payment_id = ?", (payment_id,)).fetchone()
        if not pay:
            raise PaymentNotFoundError(f"Unknown payment {payment_id}")
        if amount_minor > int(pay["amount_cents"]):
            raise PayClearError("Chargeback amount exceeds original payment amount")

        mid = str(pay["merchant_id"])
        ccy = str(pay["currency"])
        total_need = amount_minor + dispute_fee_minor

        rsv_avail = max(0, self.ledger.get_balance(f"MERCHANT:{mid}:RESERVE", ccy))
        with self.conn:
            from_reserve = self._draw_merchant_reserve_holds(mid, ccy, min(total_need, rsv_avail), payment_id=None)

        rem_need = total_need - from_reserve
        payable_avail = max(0, self.ledger.get_balance(f"MERCHANT:{mid}:PAYABLE", ccy))
        from_payable = min(rem_need, payable_avail)
        clawback_created = rem_need - from_payable

        lines = [
            {"account_id": f"SYSTEM:DISPUTE_HOLD:{ccy}", "currency": ccy, "side": "CREDIT", "amount": amount_minor}
        ]
        if dispute_fee_minor > 0:
            lines.append(
                {"account_id": f"SYSTEM:DISPUTE_FEE:{ccy}", "currency": ccy, "side": "CREDIT", "amount": dispute_fee_minor}
            )
        if from_reserve > 0:
            lines.append({"account_id": f"MERCHANT:{mid}:RESERVE", "currency": ccy, "side": "DEBIT", "amount": from_reserve})
        if from_payable > 0:
            lines.append({"account_id": f"MERCHANT:{mid}:PAYABLE", "currency": ccy, "side": "DEBIT", "amount": from_payable})
        if clawback_created > 0:
            lines.append(
                {"account_id": f"MERCHANT:{mid}:CLAWBACK_RECEIVABLE", "currency": ccy, "side": "DEBIT", "amount": clawback_created}
            )

        entry_id = self.ledger.post_entry(
            idempotency_key=f"cb-open:{idempotency_key}",
            entry_type="CHARGEBACK_OPEN",
            reference_id=dispute_id,
            lines=lines,
            metadata={"payment_id": payment_id, "reason_code": reason_code},
            now_utc=ts,
        )

        with self.conn:
            self.conn.execute(
                """
                INSERT INTO disputes
                    (dispute_id, payment_id, merchant_id, currency, amount_minor, dispute_fee_minor,
                     reason_code, status, open_idempotency_key, open_payload_hash, open_entry_id, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 'OPEN', ?, ?, ?, ?)
                """,
                (
                    dispute_id,
                    payment_id,
                    mid,
                    ccy,
                    amount_minor,
                    dispute_fee_minor,
                    reason_code,
                    idempotency_key,
                    payload_hash,
                    entry_id,
                    ts,
                ),
            )
            if clawback_created > 0:
                self.conn.execute(
                    """
                    INSERT INTO clawbacks
                        (clawback_id, merchant_id, currency, source_type, source_id,
                         original_amount_minor, remaining_amount_minor, status, created_at, updated_at)
                    VALUES (?, ?, ?, 'CHARGEBACK', ?, ?, ?, 'OPEN', ?, ?)
                    """,
                    (f"cb-dsp-{dispute_id}", mid, ccy, dispute_id, clawback_created, clawback_created, ts, ts),
                )

        return {
            "dispute_id": dispute_id,
            "payment_id": payment_id,
            "merchant_id": mid,
            "currency": ccy,
            "amount_minor": amount_minor,
            "dispute_fee_minor": dispute_fee_minor,
            "from_reserve_minor": from_reserve,
            "from_payable_minor": from_payable,
            "clawback_created_minor": clawback_created,
            "status": "OPEN",
            "entry_id": entry_id,
        }

    def resolve_chargeback(
        self,
        dispute_id: str,
        outcome: str,
        idempotency_key: str,
        refund_dispute_fee: bool = False,
        now_utc: str | None = None,
    ) -> dict:
        if outcome not in ("WON", "LOST"):
            raise InvalidStateTransitionError(f"Invalid chargeback outcome: {outcome}")
        ts = now_utc or utc_now_iso()

        d = self.conn.execute("SELECT * FROM disputes WHERE dispute_id = ?", (dispute_id,)).fetchone()
        if not d:
            raise InvalidStateTransitionError(f"Unknown dispute {dispute_id}")

        payload_hash = hashlib.sha256(
            json.dumps(
                {"dispute_id": dispute_id, "outcome": outcome, "refund_dispute_fee": bool(refund_dispute_fee)},
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
        ).hexdigest()

        if d["resolve_idempotency_key"] == idempotency_key:
            if str(d["resolve_payload_hash"]) != payload_hash:
                raise IdempotencyConflictError(f"Idempotency conflict on resolve_chargeback key {idempotency_key}")
            return {
                "dispute_id": dispute_id,
                "status": str(d["status"]),
                "outcome": str(d["status"]),
                "entry_id": str(d["resolve_entry_id"]),
            }

        if d["status"] != "OPEN":
            raise InvalidStateTransitionError(f"Dispute {dispute_id} already resolved as {d['status']}")

        mid = str(d["merchant_id"])
        ccy = str(d["currency"])
        amt = int(d["amount_minor"])
        fee = int(d["dispute_fee_minor"])

        if outcome == "WON":
            total_return = amt + (fee if refund_dispute_fee else 0)
            lines = [{"account_id": f"SYSTEM:DISPUTE_HOLD:{ccy}", "currency": ccy, "side": "DEBIT", "amount": amt}]
            if refund_dispute_fee and fee > 0:
                lines.append({"account_id": f"SYSTEM:DISPUTE_FEE:{ccy}", "currency": ccy, "side": "DEBIT", "amount": fee})

            # First offset any uncollected clawback originated by this dispute
            cb_row = self.conn.execute(
                "SELECT * FROM clawbacks WHERE source_type = 'CHARGEBACK' AND source_id = ? AND status = 'OPEN'",
                (dispute_id,),
            ).fetchone()
            cb_reverse = 0
            if cb_row and int(cb_row["remaining_amount_minor"]) > 0:
                cb_reverse = min(total_return, int(cb_row["remaining_amount_minor"]))
                lines.append(
                    {"account_id": f"MERCHANT:{mid}:CLAWBACK_RECEIVABLE", "currency": ccy, "side": "CREDIT", "amount": cb_reverse}
                )
            to_payable = total_return - cb_reverse
            if to_payable > 0:
                lines.append({"account_id": f"MERCHANT:{mid}:PAYABLE", "currency": ccy, "side": "CREDIT", "amount": to_payable})

            entry_id = self.ledger.post_entry(
                idempotency_key=f"cb-res:{idempotency_key}",
                entry_type="CHARGEBACK_WON",
                reference_id=dispute_id,
                lines=lines,
                metadata={"outcome": "WON", "cb_reverse": cb_reverse},
                now_utc=ts,
            )
            with self.conn:
                if cb_row and cb_reverse > 0:
                    new_rem = int(cb_row["remaining_amount_minor"]) - cb_reverse
                    self.conn.execute(
                        "UPDATE clawbacks SET remaining_amount_minor = ?, status = ?, updated_at = ? WHERE clawback_id = ?",
                        (new_rem, "SETTLED" if new_rem == 0 else "OPEN", ts, str(cb_row["clawback_id"])),
                    )
                self.conn.execute(
                    """
                    UPDATE disputes
                    SET status = 'WON', resolve_idempotency_key = ?, resolve_payload_hash = ?,
                        resolve_entry_id = ?, resolved_at = ?
                    WHERE dispute_id = ?
                    """,
                    (idempotency_key, payload_hash, entry_id, ts, dispute_id),
                )
        else:
            lines = [
                {"account_id": f"SYSTEM:DISPUTE_HOLD:{ccy}", "currency": ccy, "side": "DEBIT", "amount": amt},
                {"account_id": f"EXTERNAL:SCHEME_LOSS:{ccy}", "currency": ccy, "side": "CREDIT", "amount": amt},
            ]
            entry_id = self.ledger.post_entry(
                idempotency_key=f"cb-res:{idempotency_key}",
                entry_type="CHARGEBACK_LOST",
                reference_id=dispute_id,
                lines=lines,
                metadata={"outcome": "LOST"},
                now_utc=ts,
            )
            with self.conn:
                self.conn.execute(
                    """
                    UPDATE disputes
                    SET status = 'LOST', resolve_idempotency_key = ?, resolve_payload_hash = ?,
                        resolve_entry_id = ?, resolved_at = ?
                    WHERE dispute_id = ?
                    """,
                    (idempotency_key, payload_hash, entry_id, ts, dispute_id),
                )

        return {
            "dispute_id": dispute_id,
            "status": outcome,
            "outcome": outcome,
            "entry_id": entry_id,
        }
EOF

cat <<'EOF' > /app/payclear/reconciliation.py
"""Three-way external settlement statement reconciliation & anomaly adjustment engine (M5)."""

from __future__ import annotations

import csv
import hashlib
import json
import sqlite3
from collections import defaultdict
from pathlib import Path

from .ledger import LedgerService
from .models import PayClearError, utc_now_iso


class ReconciliationEngine:
    def __init__(self, conn: sqlite3.Connection, ledger: LedgerService | None = None) -> None:
        self.conn = conn
        self.ledger = ledger or LedgerService(conn)

    @staticmethod
    def parse_statement_csv(csv_path: str | Path) -> list[dict]:
        rows: list[dict] = []
        with open(csv_path, "r", encoding="utf-8", newline="") as fh:
            reader = csv.DictReader(fh)
            for r in reader:
                rows.append(
                    {
                        "external_tx_id": str(r["external_tx_id"]).strip(),
                        "instruction_ref": str(r["instruction_ref"]).strip(),
                        "merchant_id": str(r["merchant_id"]).strip(),
                        "currency": str(r["currency"]).strip(),
                        "amount_minor": int(r["amount_minor"]),
                        "value_date": str(r["value_date"]).strip(),
                        "status": str(r["status"]).strip(),
                    }
                )
        return rows

    def reconcile_batch(
        self,
        run_id: str,
        batch_id: str,
        external_rows: list[dict],
        fx_tolerance_minor: int = 2,
        now_utc: str | None = None,
    ) -> dict:
        if fx_tolerance_minor < 0:
            raise PayClearError("fx_tolerance_minor must be non-negative")
        ts = now_utc or utc_now_iso()

        batch = self.conn.execute("SELECT * FROM clearing_batches WHERE batch_id = ?", (batch_id,)).fetchone()
        if not batch:
            raise PayClearError(f"Unknown clearing batch: {batch_id}")
        batch_ccy = str(batch["currency"])

        inst_rows = self.conn.execute(
            "SELECT * FROM settlement_instructions WHERE batch_id = ? AND status = 'SETTLED' ORDER BY instruction_ref",
            (batch_id,),
        ).fetchall()
        inst_by_ref = {str(r["instruction_ref"]): dict(r) for r in inst_rows}

        # Verify internal two-way consistency: sum of SETTLED instructions vs ledger entries
        inst_total = sum(int(r["amount_minor"]) for r in inst_rows)
        ledger_total = 0
        for r in inst_rows:
            if r["entry_id"]:
                lrow = self.conn.execute(
                    """
                    SELECT COALESCE(SUM(amount), 0) FROM ledger_lines
                    WHERE entry_id = ? AND side = 'CREDIT' AND account_id = ? AND currency = ?
                    """,
                    (r["entry_id"], f"EXTERNAL:BANK:{batch_ccy}", batch_ccy),
                ).fetchone()
                ledger_total += int(lrow[0]) if lrow else 0
        internal_ledger_consistent = (inst_total == ledger_total)

        grouped_ext: dict[str, list[dict]] = defaultdict(list)
        for er in external_rows:
            grouped_ext[str(er["instruction_ref"])].append(er)

        items: list[dict] = []
        adjustment_proposals: list[dict] = []
        counts: dict[str, int] = {
            "MATCHED": 0,
            "FX_DRIFT": 0,
            "AMOUNT_MISMATCH": 0,
            "MISSING_IN_BANK": 0,
            "UNEXPECTED_BANK_TX": 0,
            "DUPLICATE_SETTLEMENT": 0,
        }

        def _make_adj(cls: str, ccy: str, diff: int, ref: str, ext_tx: str | None) -> list[dict]:
            if diff == 0:
                return []
            abs_d = abs(diff)
            if cls == "FX_DRIFT":
                other = f"SYSTEM:FX_ROUNDING:{ccy}"
            else:
                other = f"SYSTEM:RECON_SUSPENSE:{ccy}"
            if diff > 0:
                # Bank paid out MORE than expected -> credit bank, debit suspense/fx_rounding
                return [
                    {"account_id": other, "currency": ccy, "side": "DEBIT", "amount": abs_d},
                    {"account_id": f"EXTERNAL:BANK:{ccy}", "currency": ccy, "side": "CREDIT", "amount": abs_d},
                ]
            # Bank paid out LESS than expected (or missing) -> debit bank, credit suspense/fx_rounding
            return [
                {"account_id": f"EXTERNAL:BANK:{ccy}", "currency": ccy, "side": "DEBIT", "amount": abs_d},
                {"account_id": other, "currency": ccy, "side": "CREDIT", "amount": abs_d},
            ]

        seen_refs: set[str] = set()
        for ref in sorted(inst_by_ref.keys()):
            inst = inst_by_ref[ref]
            expected = int(inst["amount_minor"])
            ccy = str(inst["currency"])
            fx_inv = bool(inst["fx_involved"])
            ext_list = grouped_ext.get(ref, [])
            seen_refs.add(ref)

            if not ext_list:
                diff = -expected
                adj = _make_adj("MISSING_IN_BANK", ccy, diff, ref, None)
                item = {
                    "instruction_ref": ref,
                    "external_tx_id": None,
                    "classification": "MISSING_IN_BANK",
                    "currency": ccy,
                    "expected_minor": expected,
                    "actual_minor": 0,
                    "diff_minor": diff,
                    "adjustment_lines": adj,
                }
                items.append(item)
                counts["MISSING_IN_BANK"] += 1
                adjustment_proposals.append({"instruction_ref": ref, "classification": "MISSING_IN_BANK", "lines": adj})
                continue

            # Primary occurrence
            first = ext_list[0]
            actual = int(first["amount_minor"])
            ext_ccy = str(first["currency"])
            diff = actual - expected
            if ext_ccy == ccy and diff == 0:
                cls = "MATCHED"
                adj = []
            elif ext_ccy == ccy and fx_inv and 0 < abs(diff) <= fx_tolerance_minor:
                cls = "FX_DRIFT"
                adj = _make_adj(cls, ccy, diff, ref, str(first["external_tx_id"]))
            else:
                cls = "AMOUNT_MISMATCH"
                adj = _make_adj(cls, ccy, diff if ext_ccy == ccy else actual, ref, str(first["external_tx_id"]))

            items.append(
                {
                    "instruction_ref": ref,
                    "external_tx_id": str(first["external_tx_id"]),
                    "classification": cls,
                    "currency": ccy,
                    "expected_minor": expected,
                    "actual_minor": actual,
                    "diff_minor": diff,
                    "adjustment_lines": adj,
                }
            )
            counts[cls] += 1
            if cls != "MATCHED":
                adjustment_proposals.append(
                    {
                        "instruction_ref": ref,
                        "external_tx_id": str(first["external_tx_id"]),
                        "classification": cls,
                        "lines": adj,
                    }
                )

            # Extra occurrences -> DUPLICATE_SETTLEMENT
            for dup in ext_list[1:]:
                dup_amt = int(dup["amount_minor"])
                dup_ccy = str(dup["currency"])
                adj_dup = _make_adj("DUPLICATE_SETTLEMENT", dup_ccy, dup_amt, ref, str(dup["external_tx_id"]))
                items.append(
                    {
                        "instruction_ref": ref,
                        "external_tx_id": str(dup["external_tx_id"]),
                        "classification": "DUPLICATE_SETTLEMENT",
                        "currency": dup_ccy,
                        "expected_minor": 0,
                        "actual_minor": dup_amt,
                        "diff_minor": dup_amt,
                        "adjustment_lines": adj_dup,
                    }
                )
                counts["DUPLICATE_SETTLEMENT"] += 1
                adjustment_proposals.append(
                    {
                        "instruction_ref": ref,
                        "external_tx_id": str(dup["external_tx_id"]),
                        "classification": "DUPLICATE_SETTLEMENT",
                        "lines": adj_dup,
                    }
                )

        # Unexpected bank rows (unknown instruction_ref)
        for ref in sorted(grouped_ext.keys()):
            if ref in seen_refs:
                continue
            for er in grouped_ext[ref]:
                amt = int(er["amount_minor"])
                ccy = str(er["currency"])
                adj = _make_adj("UNEXPECTED_BANK_TX", ccy, amt, ref, str(er["external_tx_id"]))
                items.append(
                    {
                        "instruction_ref": ref,
                        "external_tx_id": str(er["external_tx_id"]),
                        "classification": "UNEXPECTED_BANK_TX",
                        "currency": ccy,
                        "expected_minor": 0,
                        "actual_minor": amt,
                        "diff_minor": amt,
                        "adjustment_lines": adj,
                    }
                )
                counts["UNEXPECTED_BANK_TX"] += 1
                adjustment_proposals.append(
                    {
                        "instruction_ref": ref,
                        "external_tx_id": str(er["external_tx_id"]),
                        "classification": "UNEXPECTED_BANK_TX",
                        "lines": adj,
                    }
                )

        discrepancy_count = sum(v for k, v in counts.items() if k != "MATCHED")
        three_way_balanced = internal_ledger_consistent and discrepancy_count == 0

        canonical_items = sorted(
            items,
            key=lambda x: (str(x["instruction_ref"] or ""), str(x["external_tx_id"] or ""), x["classification"]),
        )
        digest = hashlib.sha256(
            json.dumps(
                {"batch_id": batch_id, "counts": counts, "items": canonical_items},
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
        ).hexdigest()

        report = {
            "run_id": run_id,
            "batch_id": batch_id,
            "currency": batch_ccy,
            "internal_ledger_consistent": internal_ledger_consistent,
            "three_way_balanced": three_way_balanced,
            "counts": counts,
            "matched_count": counts["MATCHED"],
            "discrepancy_count": discrepancy_count,
            "items": canonical_items,
            "adjustment_proposals": adjustment_proposals,
            "reconciliation_digest": digest,
        }

        with self.conn:
            self.conn.execute(
                """
                INSERT INTO reconciliation_runs
                    (run_id, batch_id, digest, three_way_balanced, matched_count, discrepancy_count, report_json, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    run_id,
                    batch_id,
                    digest,
                    1 if three_way_balanced else 0,
                    counts["MATCHED"],
                    discrepancy_count,
                    json.dumps(report, sort_keys=True),
                    ts,
                ),
            )
            for it in canonical_items:
                self.conn.execute(
                    """
                    INSERT INTO reconciliation_items
                        (run_id, instruction_ref, external_tx_id, classification, currency,
                         expected_minor, actual_minor, diff_minor, adjustment_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        run_id,
                        it["instruction_ref"],
                        it["external_tx_id"],
                        it["classification"],
                        it["currency"],
                        it["expected_minor"],
                        it["actual_minor"],
                        it["diff_minor"],
                        json.dumps(it["adjustment_lines"], sort_keys=True),
                    ),
                )

        self.ledger.append_audit_event(
            "RECONCILIATION_COMPLETED",
            run_id,
            {"batch_id": batch_id, "digest": digest, "three_way_balanced": three_way_balanced, "counts": counts},
            now_utc=ts,
        )
        return report
EOF

cat <<'EOF' > /app/payclear/cli.py
"""Unified v1 + v2 CLI for PayClear (M6)."""

from __future__ import annotations

import argparse
import json
import sys

from .clearing import ClearingService
from .db import get_connection, init_v1_db, init_v2_db, migrate_db
from .disputes import DisputeEngine
from .fx_engine import FxEngine
from .ledger import LedgerService
from .reconciliation import ReconciliationEngine


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="payclear")
    sub = parser.add_subparsers(dest="cmd", required=True)

    # v1 commands (preserved)
    p_bal = sub.add_parser("balance")
    p_bal.add_argument("--db", required=True)
    p_bal.add_argument("--account", required=True)
    p_bal.add_argument("--currency", default="USD")

    p_cap = sub.add_parser("capture")
    p_cap.add_argument("--db", required=True)
    p_cap.add_argument("--payment-id", required=True)
    p_cap.add_argument("--merchant", required=True)
    p_cap.add_argument("--amount", type=int, required=True)
    p_cap.add_argument("--fee-bps", type=int, default=250)

    p_stl = sub.add_parser("settle-gross")
    p_stl.add_argument("--db", required=True)
    p_stl.add_argument("--payment-id", required=True)

    # v2 commands
    p_mig = sub.add_parser("migrate")
    p_mig.add_argument("--db", required=True)
    p_mig.add_argument("--now", default=None)

    p_fx = sub.add_parser("fx-quote")
    p_fx.add_argument("--db", required=True)
    p_fx.add_argument("--quote-id", required=True)
    p_fx.add_argument("--base", required=True)
    p_fx.add_argument("--quote", required=True)
    p_fx.add_argument("--mid-rate", required=True)
    p_fx.add_argument("--spread-bps", type=int, required=True)
    p_fx.add_argument("--ttl", type=int, required=True)
    p_fx.add_argument("--now", required=True)

    p_cap2 = sub.add_parser("capture-v2")
    p_cap2.add_argument("--db", required=True)
    p_cap2.add_argument("--payment-id", required=True)
    p_cap2.add_argument("--merchant", required=True)
    p_cap2.add_argument("--amount", type=int, required=True)
    p_cap2.add_argument("--currency", required=True)
    p_cap2.add_argument("--captured-at", required=True)
    p_cap2.add_argument("--idempotency-key", required=True)
    p_cap2.add_argument("--platform-fee-bps", type=int, default=200)
    p_cap2.add_argument("--rail-fee-bps", type=int, default=50)
    p_cap2.add_argument("--reserve-bps", type=int, default=1000)
    p_cap2.add_argument("--reserve-hold-days", type=int, default=3)
    p_cap2.add_argument("--settlement-ccy", default=None)
    p_cap2.add_argument("--fx-quote-id", default=None)
    p_cap2.add_argument("--splits-json", default=None)

    p_clr = sub.add_parser("clear-batch")
    p_clr.add_argument("--db", required=True)
    p_clr.add_argument("--batch-id", required=True)
    p_clr.add_argument("--batch-date", required=True)
    p_clr.add_argument("--currency", required=True)
    p_clr.add_argument("--now", required=True)
    p_clr.add_argument("--simulate-fail-after", type=int, default=None)

    p_ret = sub.add_parser("retry-batch")
    p_ret.add_argument("--db", required=True)
    p_ret.add_argument("--batch-id", required=True)
    p_ret.add_argument("--now", required=True)

    p_ref = sub.add_parser("refund")
    p_ref.add_argument("--db", required=True)
    p_ref.add_argument("--refund-id", required=True)
    p_ref.add_argument("--payment-id", required=True)
    p_ref.add_argument("--amount", type=int, required=True)
    p_ref.add_argument("--idempotency-key", required=True)
    p_ref.add_argument("--refund-platform-fee", action="store_true")
    p_ref.add_argument("--now", required=True)

    p_do = sub.add_parser("dispute-open")
    p_do.add_argument("--db", required=True)
    p_do.add_argument("--dispute-id", required=True)
    p_do.add_argument("--payment-id", required=True)
    p_do.add_argument("--amount", type=int, required=True)
    p_do.add_argument("--reason", required=True)
    p_do.add_argument("--fee", type=int, required=True)
    p_do.add_argument("--idempotency-key", required=True)
    p_do.add_argument("--now", required=True)

    p_dr = sub.add_parser("dispute-resolve")
    p_dr.add_argument("--db", required=True)
    p_dr.add_argument("--dispute-id", required=True)
    p_dr.add_argument("--outcome", required=True, choices=["WON", "LOST"])
    p_dr.add_argument("--idempotency-key", required=True)
    p_dr.add_argument("--refund-fee", action="store_true")
    p_dr.add_argument("--now", required=True)

    p_rec = sub.add_parser("reconcile")
    p_rec.add_argument("--db", required=True)
    p_rec.add_argument("--run-id", required=True)
    p_rec.add_argument("--batch-id", required=True)
    p_rec.add_argument("--statement-csv", required=True)
    p_rec.add_argument("--fx-tolerance", type=int, default=2)
    p_rec.add_argument("--now", required=True)

    p_aud = sub.add_parser("verify-audit")
    p_aud.add_argument("--db", required=True)

    args = parser.parse_args(argv)

    if args.cmd in ("balance", "capture", "settle-gross"):
        conn = init_v1_db(args.db)
        try:
            if args.cmd == "balance":
                bal = LedgerService(conn).get_balance(args.account, args.currency)
                print(json.dumps({"account": args.account, "currency": args.currency, "balance": bal}))
            elif args.cmd == "capture":
                print(json.dumps(ClearingService(conn).capture_payment(args.payment_id, args.merchant, args.amount, args.fee_bps)))
            elif args.cmd == "settle-gross":
                print(json.dumps(ClearingService(conn).settle_gross(args.payment_id)))
            return 0
        finally:
            conn.close()

    if args.cmd == "migrate":
        conn = get_connection(args.db)
        try:
            print(json.dumps(migrate_db(conn, now_utc=args.now)))
            return 0
        finally:
            conn.close()

    if args.cmd == "verify-audit":
        conn = get_connection(args.db)
        try:
            print(json.dumps(LedgerService(conn).verify_audit_chain()))
            return 0
        finally:
            conn.close()

    conn = init_v2_db(args.db)
    try:
        ledger = LedgerService(conn)
        if args.cmd == "fx-quote":
            res = FxEngine(conn, ledger).create_quote(
                args.quote_id, args.base, args.quote, args.mid_rate, args.spread_bps, args.ttl, args.now
            )
        elif args.cmd == "capture-v2":
            splits = json.loads(args.splits_json) if args.splits_json else None
            res = ClearingService(conn).capture_payment_v2(
                payment_id=args.payment_id,
                merchant_id=args.merchant,
                amount_minor=args.amount,
                currency=args.currency,
                captured_at_utc=args.captured_at,
                idempotency_key=args.idempotency_key,
                platform_fee_bps=args.platform_fee_bps,
                rail_fee_bps=args.rail_fee_bps,
                reserve_bps=args.reserve_bps,
                reserve_hold_days=args.reserve_hold_days,
                settlement_ccy=args.settlement_ccy,
                fx_quote_id=args.fx_quote_id,
                splits=splits,
            )
        elif args.cmd == "clear-batch":
            res = ClearingService(conn).run_clearing_batch(
                args.batch_id, args.batch_date, args.currency, args.now, simulate_fail_after=args.simulate_fail_after
            )
        elif args.cmd == "retry-batch":
            res = ClearingService(conn).retry_clearing_batch(args.batch_id, args.now)
        elif args.cmd == "refund":
            res = DisputeEngine(conn, ledger).process_refund(
                args.refund_id, args.payment_id, args.amount, args.idempotency_key, args.refund_platform_fee, args.now
            )
        elif args.cmd == "dispute-open":
            res = DisputeEngine(conn, ledger).open_chargeback(
                args.dispute_id, args.payment_id, args.amount, args.reason, args.fee, args.idempotency_key, args.now
            )
        elif args.cmd == "dispute-resolve":
            res = DisputeEngine(conn, ledger).resolve_chargeback(
                args.dispute_id, args.outcome, args.idempotency_key, args.refund_fee, args.now
            )
        elif args.cmd == "reconcile":
            eng = ReconciliationEngine(conn, ledger)
            ext = eng.parse_statement_csv(args.statement_csv)
            res = eng.reconcile_batch(args.run_id, args.batch_id, ext, fx_tolerance_minor=args.fx_tolerance, now_utc=args.now)
        else:
            raise RuntimeError(f"Unknown command: {args.cmd}")
        print(json.dumps(res, sort_keys=True))
        return 0
    finally:
        conn.close()


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
EOF

# Migrate the live legacy_prod.db in-place (M6)
python -m payclear.cli migrate --db /app/data/legacy_prod.db --now 2026-12-25T13:15:00Z
python -m payclear.cli verify-audit --db /app/data/legacy_prod.db
pytest -q /app/tests_legacy
