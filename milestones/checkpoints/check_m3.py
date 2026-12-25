"""Milestone M3 Checkpoint: Cutoff, split waterfall, netting, reserve release, crash retry."""
from __future__ import annotations

import json, tempfile
from pathlib import Path

from payclear.clearing import ClearingService, effective_clearing_date
from payclear.db import init_v2_db


def main() -> int:
    assert effective_clearing_date("2026-12-24T16:00:01Z", 16, {"2026-12-25"}) == "2026-12-28"
    with tempfile.TemporaryDirectory() as td:
        conn = init_v2_db(Path(td) / "m3.db", now_utc="2026-12-20T00:00:00Z")
        try:
            svc = ClearingService(conn)
            c1 = svc.capture_payment_v2(
                "PM3-1", "M1", 10001, "USD", "2026-12-21T10:00:00Z", "km3-1",
                splits=[{"merchant_id": "M2", "bps": 3333}], reserve_hold_days=2,
            )
            assert c1["net_merchant_minor"] == 5834 and c1["splits"][0]["amount_minor"] == 2917
            svc.capture_payment_v2("PM3-AFTER", "M1", 20000, "USD", "2026-12-21T16:00:01Z", "km3-2", reserve_bps=0)
            part = svc.run_clearing_batch("BM3", "2026-12-21", "USD", "2026-12-21T18:00:00Z", simulate_fail_after=1)
            assert part["status"] == "PARTIAL_FAILED"
            done = svc.retry_clearing_batch("BM3", "2026-12-21T18:05:00Z")
            assert done["status"] == "SETTLED"
            refs = {i["merchant_id"]: i["amount_minor"] for i in done["instructions"]}
            assert refs == {"M1": 5834, "M2": 2917}
            assert svc.ledger.trial_balance() == {"USD": 0}
        finally:
            conn.close()
    print(json.dumps({"milestone": "M3", "passed": True}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
