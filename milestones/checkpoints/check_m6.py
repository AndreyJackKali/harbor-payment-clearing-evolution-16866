"""Milestone M6 Checkpoint: Live /app/data/legacy_prod.db migration integrity & CLI E2E."""
from __future__ import annotations

import json, subprocess, sys
from pathlib import Path

from payclear.db import get_connection
from payclear.ledger import LedgerService


def main() -> int:
    db = Path("/app/data/legacy_prod.db")
    assert db.exists()
    conn = get_connection(db)
    try:
        assert conn.execute("SELECT version FROM schema_migrations WHERE version = 2").fetchone() is not None
        assert int(conn.execute("SELECT COUNT(*) FROM payments WHERE version = 1").fetchone()[0]) == 18
        ledger = LedgerService(conn)
        assert ledger.trial_balance() == {"USD": 0}
        assert ledger.get_balance("MERCHANT:M001:PAYABLE", "USD") == 438750
        assert ledger.verify_audit_chain()["valid"] is True
    finally:
        conn.close()
    out = subprocess.run([sys.executable, "-m", "payclear.cli", "verify-audit", "--db", str(db)], capture_output=True, text=True, check=True)
    assert json.loads(out.stdout)["valid"] is True
    print(json.dumps({"milestone": "M6", "passed": True}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
