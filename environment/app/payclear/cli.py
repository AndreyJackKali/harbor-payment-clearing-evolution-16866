"""Basic v1 CLI for PayClear."""

from __future__ import annotations

import argparse
import json
import sys

from .clearing import ClearingService
from .db import init_v1_db
from .ledger import LedgerService


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="payclear")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_bal = sub.add_parser("balance")
    p_bal.add_argument("--db", required=True)
    p_bal.add_argument("--account", required=True)

    p_cap = sub.add_parser("capture")
    p_cap.add_argument("--db", required=True)
    p_cap.add_argument("--payment-id", required=True)
    p_cap.add_argument("--merchant", required=True)
    p_cap.add_argument("--amount", type=int, required=True)
    p_cap.add_argument("--fee-bps", type=int, default=250)

    p_stl = sub.add_parser("settle-gross")
    p_stl.add_argument("--db", required=True)
    p_stl.add_argument("--payment-id", required=True)

    args = parser.parse_args(argv)
    conn = init_v1_db(args.db)
    try:
        if args.cmd == "balance":
            bal = LedgerService(conn).get_balance(args.account)
            print(json.dumps({"account": args.account, "balance": bal}))
        elif args.cmd == "capture":
            res = ClearingService(conn).capture_payment(
                args.payment_id, args.merchant, args.amount, args.fee_bps
            )
            print(json.dumps(res))
        elif args.cmd == "settle-gross":
            res = ClearingService(conn).settle_gross(args.payment_id)
            print(json.dumps(res))
        return 0
    finally:
        conn.close()


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
