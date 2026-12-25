"""Core domain models and exceptions for PayClear (v1 baseline)."""

from __future__ import annotations

from dataclasses import dataclass


class PayClearError(Exception):
    """Base error for PayClear domain operations."""


class PaymentNotFoundError(PayClearError):
    """Raised when a payment identifier does not exist."""


@dataclass(frozen=True)
class PaymentV1:
    payment_id: str
    merchant_id: str
    amount_cents: int
    fee_cents: int
    net_cents: int
    status: str
    created_at: str
