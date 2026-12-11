#!/usr/bin/env bash
# Fails when a file that is tracked, or new and not ignored, holds a name that must not appear in this repository.
# The pattern is built from pieces so that this file does not match itself.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

pattern="inertia-?""x|(^|[^a-z])in""x([^a-z]|$)"
list="$(mktemp)" || exit 1
trap 'rm -f "$list"' EXIT
if ! git ls-files -z --cached --others --exclude-standard > "$list"; then
  echo "FAIL: could not list the files (git failed)" >&2
  exit 1
fi
found=""
while IFS= read -r -d '' file; do
  [[ -f "$file" ]] || continue
  grep -I -i -q -E -- "$pattern" "$file"
  case $? in
    0) found+="$file"$'\n' ;;
    1) ;;
    *)
      echo "FAIL: grep failed on $file" >&2
      exit 1
      ;;
  esac
done < "$list"
if [[ -n "$found" ]]; then
  echo "FAIL: forbidden name in:" >&2
  printf '%s' "$found" >&2
  exit 1
fi
echo "PASS: no forbidden names"
