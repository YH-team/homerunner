# shellcheck shell=bash disable=SC2034
# Shared by the test files: a sandbox per test, running code with the real library, assertions.
# Never run against the real home, Docker, GitHub or sudo: every HOMERUNNER_* path points into a temp directory.
# A token whose secrecy a test checks holds the word SECRET, which safe() looks for.
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
FAILED=0
SANDBOXES=()
trap 'rm -rf "${SANDBOXES[@]}"' EXIT

# new_sandbox: a fresh HOME, config, data and stub directories; stubs first on PATH.
new_sandbox() {
  unset TMPDIR
  SANDBOX="$(mktemp -d)"
  SANDBOXES+=("$SANDBOX")
  mkdir -p "$SANDBOX/home" "$SANDBOX/stub" "$SANDBOX/tmp"
  export TMPDIR="$SANDBOX/tmp"
  export HOME="$SANDBOX/home"
  export HOMERUNNER_CONFIG_DIR="$SANDBOX/config" HOMERUNNER_DATA_DIR="$SANDBOX/data"
  export HOMERUNNER_CONFIG_FILE="$HOMERUNNER_CONFIG_DIR/env"
  export HOMERUNNER_REPO_DIR="$REPO"
  export HOMERUNNER_HOST_CPUS=16 HOMERUNNER_HOST_MEMORY_GIB=30
  # A path that never exists, so no test reaches this machine's own slice file; a test that needs one sets its own.
  export HOMERUNNER_SLICE_FILE="$SANDBOX/no-such-dir/homerunner.slice"
  export STUB_DIR="$SANDBOX/stub" STUB_LOG="$SANDBOX/stub.log"
  : > "$STUB_LOG"
  export PATH="$REPO/tests/stubs:$ORIGINAL_PATH"
}
ORIGINAL_PATH="$PATH"

# Each docker call is answered by a different fixture, named after an argument only that call has.
POOL="label=io.github.yh-team.homerunner.pool"
WORKERS='{{.Names}} {{.State}}'
MANAGER='label=com.docker.compose.service=manager'
DASHBOARD='label=com.docker.compose.service=dashboard'

# run <command...>: runs it, keeps stdout in $OUT, stderr in $ERR, the exit status in $STATUS.
run() {
  STATUS=0
  "$@" > "$SANDBOX/out" 2> "$SANDBOX/err" || STATUS=$?
  OUT="$(cat "$SANDBOX/out")"
  ERR="$(cat "$SANDBOX/err")"
}

# lib_run <code>: runs the code in a fresh strict shell that has sourced lib/common.sh and lib/github.sh.
# LIB_UNSET names a variable to remove from its environment first.
# shellcheck disable=SC2016 # the code is meant to expand in the child shell
lib_run() {
  run env ${LIB_UNSET:+-u "$LIB_UNSET"} bash -c 'set -euo pipefail; . "$1/lib/common.sh"; . "$1/lib/github.sh"; eval "$2"' _ "$REPO" "$1"
}

pass() { echo "✔ $1"; }
flunk() { echo "✘ $1${2:+: $2}"; FAILED=1; }

assert_eq() { # name expected actual
  if [[ "$2" == "$3" ]]; then pass "$1"; else flunk "$1" "expected [$2], got [$3]"; fi
}
assert_contains() { # name haystack needle
  if [[ "$2" == *"$3"* ]]; then pass "$1"; else flunk "$1" "missing [$3] in [$2]"; fi
}
assert_not_contains() { # name haystack needle
  if [[ "$2" == *"$3"* ]]; then flunk "$1" "found [$3]"; else pass "$1"; fi
}
assert_line() { # name haystack whole-line
  if grep -Fxq -- "$3" <<< "$2"; then pass "$1"; else flunk "$1" "no line [$3] in [$2]"; fi
}
assert_no_line() { # name haystack whole-line
  if grep -Fxq -- "$3" <<< "$2"; then flunk "$1" "found line [$3]"; else pass "$1"; fi
}

# safe <name>: nothing in this sandbox's calls or the last run's output may expose the token or a worker's command.
safe() {
  local stream
  for stream in "$(cat "$STUB_LOG")" "$OUT" "$ERR"; do
    assert_not_contains "$1: token not leaked" "$stream" "SECRET"
  done
  assert_not_contains "$1: no --no-trunc" "$(cat "$STUB_LOG")" "--no-trunc"
  assert_not_contains "$1: no .Command" "$(cat "$STUB_LOG")" ".Command"
  assert_not_contains "$1: no inspect of a container" "$(grep -v '^docker network inspect' "$STUB_LOG")" "inspect"
  assert_not_contains "$1: token in no child's environment" "$(cat "$STUB_LOG")" "token in environment"
}
