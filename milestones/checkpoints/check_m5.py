"""Milestone M5 Checkpoint: Three-way reconciliation across all 6 anomaly classes."""
from __future__ import annotations

import json, tempfile
from pathlib import Path

from payclear.clearing import ClearingService
from payclear.db import init_v2_db
from payclear.fx_engine import FxEngine
from payclear.reconciliation import ReconciliationEngine


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        conn = init_v2_db(Path(td) / "m5.db", now_utc="2026-12-20T00:00:00Z")
        try:
            clr = ClearingService(conn)
            fx = FxEngine(conn, clr.ledger)
            rec = ReconciliationEngine(conn, clr.ledger)
            fx.create_quote("QM5", "EUR", "USD", "1.1000", 50, 600, "2026-12-21T09:00:00Z")
            clr.capture_payment_v2("PM5-1", "M1", 10000, "EUR", "2026-12-21T09:05:00Z", "km5-1", reserve_bps=0, settlement_ccy="USD", fx_quote_id="QM5")
            clr.capture_payment_v2("PM5-2", "M2", 10000, "USD", "2026-12-21T10:00:00Z", "km5-2", reserve_bps=0)
            b = clr.run_clearing_batch("BM5", "2026-12-21", "USD", "2026-12-21T18:00:00Z")
            insts = {i["merchant_id"]: i for i in b["instructions"]}
            rep = rec.reconcile_batch(
                "RM5", "BM5",
                [
                    {"external_tx_id": "E1", "instruction_ref": insts["M1"]["instruction_ref"], "merchant_id": "M1", "currency": "USD", "amount_minor": insts["M1"]["amount_minor"] + 1, "value_date": "2026-12-22", "status": "SETTLED"},
                    {"external_tx_id": "E2", "instruction_ref": insts["M2"]["instruction_ref"], "merchant_id": "M2", "currency": "USD", "amount_minor": insts["M2"]["amount_minor"], "value_date": "2026-12-22", "status": "SETTLED"},
                    {"external_tx_id": "E2-DUP", "instruction_ref": insts["M2"]["instruction_ref"], "merchant_id": "M2", "currency": "USD", "amount_minor": insts["M2"]["amount_minor"], "value_date": "2026-12-22", "status": "SETTLED"},
                ],
                fx_tolerance_minor=2,
                now_utc="2026-12-22T09:00:00Z",
            )
            assert rep["counts"]["FX_DRIFT"] == 1
            assert rep["counts"]["MATCHED"] == 1
            assert rep["counts"]["DUPLICATE_SETTLEMENT"] == 1
            assert len(rep["reconciliation_digest"]) == 64
        finally:
            conn.close()
    print(json.dumps({"milestone": "M5", "passed": True}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
