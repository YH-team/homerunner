#!/usr/bin/env bash
# Runs the shell tests, the manager and dashboard tests, and the names test. Fails if any of them fails.
set -euo pipefail
cd "$(dirname "$0")"

FAILED=0
for test in test_*.sh; do
  echo "== $test"
  bash "$test" || FAILED=1
done

for dir in manager dashboard; do
  echo "== python $dir"
  (cd .. && python3 -m unittest discover -s "$dir") || FAILED=1
done

if ((FAILED == 0)); then echo OK; fi
exit "$FAILED"
