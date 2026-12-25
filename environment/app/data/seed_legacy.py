"""Deterministic synthetic v1 legacy production database seeder.

Generates /app/data/legacy_prod.db with zero real production data or PII:
- 5 synthetic merchants (M001..M005)
- 18 historical USD captured payments (total gross $48,500.00)
- 10 already-settled v1 gross payouts and 8 unsettled v1 captured payments
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from payclear.clearing import ClearingService
from payclear.db import init_v1_db


SEED_PAYMENTS = [
    ("PAY-V1-0001", "M001", 125000, 250, "2026-12-15T10:00:00Z", True),
    ("PAY-V1-0002", "M001", 340000, 250, "2026-12-15T14:20:00Z", True),
    ("PAY-V1-0003", "M002", 89000, 200, "2026-12-16T09:15:00Z", True),
    ("PAY-V1-0004", "M002", 215000, 200, "2026-12-16T11:30:00Z", True),
    ("PAY-V1-0005", "M003", 500000, 300, "2026-12-17T08:45:00Z", True),
    ("PAY-V1-0006", "M003", 175000, 300, "2026-12-17T15:10:00Z", True),
    ("PAY-V1-0007", "M004", 420000, 250, "2026-12-18T12:00:00Z", True),
    ("PAY-V1-0008", "M004", 96000, 250, "2026-12-18T13:45:00Z", True),
    ("PAY-V1-0009", "M005", 310000, 180, "2026-12-19T10:30:00Z", True),
    ("PAY-V1-0010", "M005", 280000, 180, "2026-12-19T15:00:00Z", True),
    # Unsettled historical v1 captured payments (must remain intact post-migration)
    ("PAY-V1-0011", "M001", 190000, 250, "2026-12-20T09:00:00Z", False),
    ("PAY-V1-0012", "M001", 260000, 250, "2026-12-20T11:20:00Z", False),
    ("PAY-V1-0013", "M002", 410000, 200, "2026-12-20T13:10:00Z", False),
    ("PAY-V1-0014", "M003", 330000, 300, "2026-12-21T08:00:00Z", False),
    ("PAY-V1-0015", "M003", 145000, 300, "2026-12-21T10:30:00Z", False),
    ("PAY-V1-0016", "M004", 295000, 250, "2026-12-21T14:00:00Z", False),
    ("PAY-V1-0017", "M005", 385000, 180, "2026-12-22T09:40:00Z", False),
    ("PAY-V1-0018", "M005", 235000, 180, "2026-12-22T11:55:00Z", False),
]


def seed(db_path: str) -> None:
    if os.path.exists(db_path):
        os.remove(db_path)
    conn = init_v1_db(db_path)
    try:
        svc = ClearingService(conn)
        for pid, mid, amt, bps, ts, settled in SEED_PAYMENTS:
            svc.capture_payment(pid, mid, amt, bps, created_at=ts)
            if settled:
                svc.settle_gross(pid, created_at=ts)
    finally:
        conn.close()


if __name__ == "__main__":
    target = sys.argv[1] if len(sys.argv) > 1 else "/app/data/legacy_prod.db"
    seed(target)
    print(f"Seeded legacy v1 database at {target} ({len(SEED_PAYMENTS)} payments)")
