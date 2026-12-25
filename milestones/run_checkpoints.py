#!/usr/bin/env python3
"""Run all M1..M6 milestone checkpoints with per-milestone wall-clock telemetry."""
from __future__ import annotations

import json
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path


def main() -> int:
    root = Path(__file__).resolve().parent
    results = []
    all_ok = True
    for i in range(1, 7):
        script = root / "checkpoints" / f"check_m{i}.py"
        t0 = time.monotonic()
        ts_start = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        proc = subprocess.run([sys.executable, str(script)], capture_output=True, text=True)
        elapsed_ms = round((time.monotonic() - t0) * 1000.0, 2)
        ok = proc.returncode == 0
        if not ok:
            all_ok = False
        results.append(
            {
                "milestone": f"M{i}",
                "started_at_utc": ts_start,
                "duration_ms": elapsed_ms,
                "passed": ok,
                "stdout": proc.stdout.strip(),
                "stderr": proc.stderr.strip(),
            }
        )
    print(json.dumps({"all_passed": all_ok, "checkpoints": results}, indent=2))
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
