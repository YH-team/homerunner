#!/usr/bin/env bash
# Fails when a file that is tracked, or new and not ignored, holds a name that must not appear in this repository.
# The pattern is built from pieces so that this file does not match itself.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

pattern="inertia-?""x|(^|[^a-z])in""x([^a-z]|$)"
found="$(git ls-files -z --cached --others --exclude-standard | xargs -0 grep -I -i -l -E -- "$pattern" 2> /dev/null)"
if [[ -n "$found" ]]; then
  echo "FAIL: forbidden name in:" >&2
  echo "$found" >&2
  exit 1
fi
echo "PASS: no forbidden names"
