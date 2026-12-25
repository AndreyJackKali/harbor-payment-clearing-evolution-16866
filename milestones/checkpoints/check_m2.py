"""Milestone M2 Checkpoint: FX quote lock, minor-unit scaling, FX_CLEARING conservation, expiry."""
from __future__ import annotations

import json, tempfile
from pathlib import Path

from payclear.db import init_v2_db
from payclear.fx_engine import FxEngine
from payclear.ledger import LedgerService
from payclear.models import ExpiredQuoteError


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        conn = init_v2_db(Path(td) / "m2.db", now_utc="2026-12-20T00:00:00Z")
        try:
            ledger = LedgerService(conn)
            fx = FxEngine(conn, ledger)
            assert fx.convert_minor(10000, "USD", "JPY", "155.50") == 15550
            fx.create_quote("QM2", "USD", "JPY", "155.50", 100, 300, "2026-12-20T10:00:00Z")
            ledger.post_entry(
                "seed", "SEED", "S",
                [
                    {"account_id": "EXTERNAL:ACQUIRER:USD", "currency": "USD", "side": "DEBIT", "amount": 10000},
                    {"account_id": "MERCHANT:M1:PAYABLE", "currency": "USD", "side": "CREDIT", "amount": 10000},
                ],
            )
            res = fx.execute_conversion("QM2", "MERCHANT:M1:PAYABLE", "MERCHANT:M1:PAYABLE", 10000, "k-m2", "2026-12-20T10:01:00Z")
            assert res["net_quote_minor"] == 15394 and res["spread_fee_minor"] == 156
            assert ledger.trial_balance() == {"JPY": 0, "USD": 0}
            try:
                fx.execute_conversion("QM2", "MERCHANT:M1:PAYABLE", "MERCHANT:M1:PAYABLE", 10000, "k-m2-dup", "2026-12-20T10:02:00Z")
                raise AssertionError("Expected ExpiredQuoteError on single-use replay")
            except ExpiredQuoteError:
                pass
        finally:
            conn.close()
    print(json.dumps({"milestone": "M2", "passed": True}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
