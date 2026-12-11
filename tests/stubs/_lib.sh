# shellcheck shell=bash
# Shared by the stubs. A stub appends its arguments to $STUB_LOG, then answers from the first of
# $STUB_DIR/<name>.<any argument>.out/.status that exists, else $STUB_DIR/<name>.out/.status, else with status 0.
name="$(basename "$0")"

stub_record() {
  printf '%s %s\n' "$name" "$*" >> "$STUB_LOG"
  # Lets a test prove that the token never reaches a child's environment.
  if [[ -n "${HOMERUNNER_TOKEN:-}" ]]; then echo "$name: token in environment" >> "$STUB_LOG"; fi
}

# A call can also be answered differently each time: <base>.#1.out/.status for the first call, .#2 for
# the second, and so on; the last one answers every later call. Every step needs its own file (an empty
# .out for "no output"). The count is kept in <base>.calls.
# <base>.sleep holds a number of seconds the call takes before it answers.
stub_has() { [[ -f "$1.out" || -f "$1.status" || -f "$1.#1.out" || -f "$1.#1.status" || -f "$1.sleep" ]]; }

stub_answer() {
  local base="$STUB_DIR/$name" arg step=0
  for arg in "$@"; do
    if stub_has "$STUB_DIR/$name.$arg"; then
      base="$STUB_DIR/$name.$arg"
      break
    fi
  done
  if [[ -f "$base.sleep" ]]; then sleep "$(cat "$base.sleep")"; fi
  if [[ -f "$base.#1.out" || -f "$base.#1.status" ]]; then
    step=$(($(cat "$base.calls" 2> /dev/null || echo 0) + 1))
    echo "$step" > "$base.calls"
    while ((step > 1)) && [[ ! -f "$base.#$step.out" && ! -f "$base.#$step.status" ]]; do step=$((step - 1)); done
    base="$base.#$step"
  fi
  if [[ -f "$base.out" ]]; then cat "$base.out"; fi
  if [[ -f "$base.status" ]]; then return "$(cat "$base.status")"; fi
  return 0
}
