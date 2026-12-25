"""Milestone M4 Checkpoint: Partial refunds, OverRefundError, chargebacks, cross-cycle clawback."""
from __future__ import annotations

import json, tempfile
from pathlib import Path

from payclear.clearing import ClearingService
from payclear.db import init_v2_db
from payclear.disputes import DisputeEngine
from payclear.models import OverRefundError


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        conn = init_v2_db(Path(td) / "m4.db", now_utc="2026-12-20T00:00:00Z")
        try:
            clr = ClearingService(conn)
            dsp = DisputeEngine(conn, clr.ledger)
            clr.capture_payment_v2("PM4-1", "M1", 10000, "USD", "2026-12-21T10:00:00Z", "km4-1")
            clr.run_clearing_batch("BM4-1", "2026-12-21", "USD", "2026-12-21T18:00:00Z")
            rf = dsp.process_refund("RM4-1", "PM4-1", 6000, "rkm4-1", refund_platform_fee=True, now_utc="2026-12-22T10:00:00Z")
            assert rf["clawback_created_minor"] == 5280
            try:
                dsp.process_refund("RM4-OVER", "PM4-1", 4001, "rkm4-over")
                raise AssertionError("Expected OverRefundError")
            except OverRefundError:
                pass
            clr.capture_payment_v2("PM4-2", "M1", 10000, "USD", "2026-12-22T10:00:00Z", "km4-2")
            b2 = clr.run_clearing_batch("BM4-2", "2026-12-22", "USD", "2026-12-22T18:00:00Z")
            assert b2["instructions"][0]["amount_minor"] == 8750 - 5280
            assert clr.ledger.trial_balance() == {"USD": 0}
        finally:
            conn.close()
    print(json.dumps({"milestone": "M4", "passed": True}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
