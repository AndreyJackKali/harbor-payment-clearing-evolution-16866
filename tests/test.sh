#!/usr/bin/env bash
set -euo pipefail

mkdir -p /logs/verifier

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PYTHONPATH=/app

set +e
pytest -q /app/tests_legacy "${TEST_DIR}/test_outputs.py"
RC=$?
set -e

if [ "${RC}" -eq 0 ]; then
  echo 1 > /logs/verifier/reward.txt
else
  echo 0 > /logs/verifier/reward.txt
fi

exit 0
