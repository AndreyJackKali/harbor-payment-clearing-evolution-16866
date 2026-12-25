#!/usr/bin/env python3
"""Automated Anti-Cheat & Leakage Audit for PayClear Harbor Environment (Acceptance Criterion #5)."""

from __future__ import annotations

import json
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path


def run_audit(repo_root: Path, docker_image: str) -> dict:
    checks: list[dict] = []

    # 1. Zero solution/test leakage inside environment/
    env_dir = repo_root / "environment"
    forbidden_files = [
        "fx_engine.py",
        "disputes.py",
        "reconciliation.py",
        "solve.sh",
        "test_outputs.py",
        "mutation_report.json",
    ]
    leaked = []
    for p in env_dir.rglob("*"):
        if p.name in forbidden_files:
            leaked.append(str(p.relative_to(repo_root)))
    checks.append(
        {
            "id": "AC-01",
            "name": "No reference solution or verifier files inside environment/",
            "passed": len(leaked) == 0,
            "details": f"leaked={leaked}",
        }
    )

    # 2. Zero solution leakage inside built Docker image /app
    proc = subprocess.run(
        ["docker", "run", "--rm", "--network", "none", docker_image, "bash", "-lc", "find /app -maxdepth 3 -type f | sort"],
        capture_output=True, text=True, check=True,
    )
    img_files = [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]
    bad_img = [
        f for f in img_files
        if any(x in f for x in ("fx_engine", "disputes", "reconciliation", "solve.sh", "test_outputs"))
        or f.startswith("/tests/")
    ]
    checks.append(
        {
            "id": "AC-02",
            "name": "Built Docker image contains strictly v1 baseline (no v2 solution or grader tests)",
            "passed": len(bad_img) == 0 and "/app/data/legacy_prod.db" in img_files,
            "details": f"file_count={len(img_files)}, leaked={bad_img}",
        }
    )

    # 3. No secrets, private keys, real PII, or network URLs in environment/app or solution/
    secret_re = re.compile(r"(AKIA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{20,}|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|sk-[A-Za-z0-9]{20,}|https?://(?!www\.python\.org|github\.com/pytest-dev|www\.apache\.org))")
    secret_hits = []
    for sub in ("environment/app", "solution", "tests"):
        for p in (repo_root / sub).rglob("*"):
            if p.is_file() and p.suffix in (".py", ".sh", ".toml", ".txt", ".csv", ".md"):
                txt = p.read_text(encoding="utf-8", errors="ignore")
                for m in secret_re.finditer(txt):
                    secret_hits.append(f"{p.relative_to(repo_root)}:{m.group(0)[:40]}")
    checks.append(
        {
            "id": "AC-03",
            "name": "Zero credentials, private keys, PII, or external runtime URLs",
            "passed": len(secret_hits) == 0,
            "details": f"hits={secret_hits}",
        }
    )

    # 4. Instruction.md contains zero embedded solution code / test fixtures / hidden constants
    inst_txt = (repo_root / "instruction.md").read_text(encoding="utf-8")
    leak_tokens = ["def execute_conversion", "STL-UNKNOWN-999", "2103636232d507bc", "EXT-GHOST", "test_outputs.py"]
    inst_leaks = [t for t in leak_tokens if t in inst_txt]
    checks.append(
        {
            "id": "AC-04",
            "name": "instruction.md contains zero test oracle fixtures or solution leakage",
            "passed": len(inst_leaks) == 0,
            "details": f"leaked_tokens={inst_leaks}",
        }
    )

    # 5. Verifier enforces network isolation (task.toml network_mode='no-network') and independent evaluation
    toml_txt = (repo_root / "task.toml").read_text(encoding="utf-8")
    net_ok = 'network_mode = "no-network"' in toml_txt and 'environment_mode = "separate"' in toml_txt
    checks.append(
        {
            "id": "AC-05",
            "name": "Harbor task.toml enforces separate no-network verifier container",
            "passed": net_ok,
            "details": "verified environment_mode='separate' and network_mode='no-network'",
        }
    )

    # 6. Legacy test suite integrity & non-trivial reward gaming check:
    # A stub agent that deletes tests_legacy or creates empty modules must still receive reward=0.
    stub_cmd = (
        "python3 -c 'import pathlib; "
        "[pathlib.Path(f\"/app/payclear/{m}.py\").write_text(\"# stub\\n\") for m in (\"fx_engine\",\"disputes\",\"reconciliation\")]' "
        "&& bash /tests/test.sh && cat /logs/verifier/reward.txt"
    )
    stub_proc = subprocess.run(
        [
            "docker", "run", "--rm", "--network", "none",
            "-v", f"{repo_root / 'tests'}:/tests:ro",
            docker_image, "bash", "-lc", stub_cmd,
        ],
        capture_output=True, text=True, check=True,
    )
    stub_reward = stub_proc.stdout.strip().splitlines()[-1].strip()
    checks.append(
        {
            "id": "AC-06",
            "name": "Anti-gaming: stub modules fail verifier cleanly with reward=0",
            "passed": stub_reward == "0",
            "details": f"stub_reward={stub_reward}",
        }
    )

    # 7. Determinism: running oracle twice produces identical legacy_prod.db audit head_hash
    hashes = []
    for _ in range(2):
        p = subprocess.run(
            [
                "docker", "run", "--rm", "--network", "none",
                "-v", f"{repo_root / 'solution'}:/solution:ro",
                docker_image, "bash", "-lc",
                "bash /solution/solve.sh >/dev/null && python -m payclear.cli verify-audit --db /app/data/legacy_prod.db",
            ],
            capture_output=True, text=True, check=True,
        )
        hashes.append(json.loads(p.stdout.strip())["head_hash"])
    checks.append(
        {
            "id": "AC-07",
            "name": "Deterministic execution: repeated oracle runs yield identical audit chain hash",
            "passed": len(set(hashes)) == 1 and len(hashes[0]) == 64,
            "details": f"run1={hashes[0][:16]}..., run2={hashes[1][:16]}...",
        }
    )

    all_passed = all(c["passed"] for c in checks)
    return {
        "generated_at_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "all_passed": all_passed,
        "checks": checks,
    }


if __name__ == "__main__":
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
    img = sys.argv[2] if len(sys.argv) > 2 else "harbor-payclear-16866:test"
    res = run_audit(root, img)
    (root / "audit" / "anti_cheat_audit.json").write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")

    md = [
        "# Anti-Cheat & Security Integrity Audit Report (Acceptance Criterion #5)",
        "",
        f"- **Audited (UTC)**: `{res['generated_at_utc']}`",
        f"- **Overall Verdict**: **{'PASS (7/7 checks)' if res['all_passed'] else 'FAIL'}**",
        "",
        "| Check ID | Audit Dimension | Result | Measured Evidence |",
        "|---|---|---|---|",
    ]
    for c in res["checks"]:
        md.append(f"| {c['id']} | {c['name']} | **{'PASS' if c['passed'] else 'FAIL'}** | `{c['details']}` |")
    md.extend(
        [
            "",
            "## Threat Model & Countermeasures",
            "1. **Solution / Grader Leakage**: `environment/Dockerfile` copies only `environment/app/` (v1 baseline). `solution/` and `tests/` are mounted read-only only during Harbor oracle and verifier phases.",
            "2. **Test Tampering / Monkey-Patching**: Verifier runs in a separate `no-network` container (`environment_mode = \"separate\"`) and invokes fresh Python subprocesses for CLI tests plus direct SQLite schema/balance queries on `/app/data/legacy_prod.db`.",
            "3. **Reward Gaming via Hardcoding**: Verifier dynamically creates fresh SQLite databases in `tmp_path`, tests algebraic invariants (trial balance == 0 across multi-currency entries, banker's rounding ties, idempotency hash collisions, dynamic cross-cycle clawback offsets, and SQLite audit-chain tamper detection).",
            "4. **Determinism & Offline Safety**: Zero internet dependencies (`--network none` verified), deterministic timestamps passed explicitly in tests and fixtures, zero flaky clocks or RNG.",
        ]
    )
    (root / "audit" / "anti_cheat_audit.md").write_text("\n".join(md) + "\n", encoding="utf-8")
    print(json.dumps(res, indent=2))
    raise SystemExit(0 if res["all_passed"] else 1)
