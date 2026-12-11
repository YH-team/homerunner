#!/usr/bin/env bash
# Runs every tests/test_*.sh. Fails if any of them fails.
set -euo pipefail
cd "$(dirname "$0")"

FAILED=0
for test in test_*.sh; do
  echo "== $test"
  bash "$test" || FAILED=1
done

exit "$FAILED"
