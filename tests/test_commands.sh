#!/usr/bin/env bash
# Tests bin/homerunner end to end with stubs: up, down, status, logs, update, uninstall.
# shellcheck disable=SC2016 # the code given to bash -c expands in the child shell, on purpose
set -uo pipefail
. "$(dirname "$0")/helpers.sh"

TOKEN="tok-SECRET789"
IMAGE=ghcr.io/actions/actions-runner:latest
CMD="$REPO/bin/homerunner"
# Short waits, so the suite stays fast.
export HOMERUNNER_POLL_SECONDS=0.05 HOMERUNNER_UP_WATCH_SECONDS=0 HOMERUNNER_UP_FIRST_RUNNER_SECONDS=0 \
  HOMERUNNER_FORCE_IDLE_SECONDS=1 HOMERUNNER_FORCE_STOP_SECONDS=1 HOMERUNNER_UPDATE_WATCH_SECONDS=0

log() { cat "$STUB_LOG"; }
# make_config [NAME=value...]: the configuration install writes, with these settings changed.
make_config() {
  lib_run "export HOMERUNNER_TARGET=acme/web HOMERUNNER_TOKEN=$TOKEN HOMERUNNER_SLOTS=2 HOMERUNNER_CPUS=4 \
    HOMERUNNER_MEMORY_GIB=7 HOMERUNNER_LABELS=homerunner HOMERUNNER_RUNNER_GROUP=Default HOMERUNNER_IMAGE=$IMAGE \
    HOMERUNNER_CGROUP_PARENT= HOMERUNNER_DASHBOARD_PORT=4780 $*; save_config"
}
# out <docker argument> <text>: what the docker call carrying that argument prints.
out() { printf '%s\n' "$2" > "$STUB_DIR/docker.$1.out"; }
# steps <docker argument> <text>...: the first call prints the first text, the second the second; the last repeats.
steps() {
  local arg="$1" n=1 text
  shift
  for text in "$@"; do
    printf '%s' "${text:+$text$'\n'}" > "$STUB_DIR/docker.$arg.#$n.out"
    n=$((n + 1))
  done
}
# A sandbox with a configuration; job_log adds a worker log that holds a job.
sandbox() { new_sandbox; make_config; }
# The manager's real line when GitHub refuses its token (GitHub.request in manager/manager.py).
REFUSED="GitHub runner API rejected request (HTTP 401); check manager credential/access."
mark() { [[ -e "$HOMERUNNER_DATA_DIR/draining" ]] && echo yes || echo no; }
job_log() { out homerunner-2 "2026-12-10 10:00:00Z: Running job: Node 26 tests"; }
lines() { grep -c -- "$1" <<< "$(log)" || true; }
# line_of <pattern>: the number of the last log line holding the pattern.
line_of() { grep -n -- "$1" "$STUB_LOG" | tail -1 | cut -d: -f1; }
# try <command...>: run, then check that this call's traffic is safe (tests/helpers.sh).
TRIES=0
try() {
  TRIES=$((TRIES + 1))
  run "$@"
  safe "call $TRIES"
}

# --- up
new_sandbox
try "$CMD" up
assert_eq "up no config: status" 1 "$STATUS"
assert_eq "up no config: message" "Run ./install first." "$ERR"
assert_not_contains "up no config: no compose" "$(log)" "docker compose"

sandbox
printf '1\n' > "$STUB_DIR/docker.info.status"
try "$CMD" up
assert_eq "up no docker: status" 1 "$STATUS"
assert_contains "up no docker: message" "$ERR" "Docker is not running, or you cannot use it."
assert_not_contains "up no docker: no compose" "$(log)" "docker compose"

sandbox
steps "$MANAGER" "" running
out "$WORKERS" "homerunner-1 running"
try "$CMD" up
assert_eq "up: status" 0 "$STATUS"
assert_eq "up: output" "Pulling the runner image…
Up: 2 runners. Dashboard: http://127.0.0.1:4780" "$OUT"
assert_contains "up: compose up" "$(log)" "-f $REPO/compose.yml up -d manager dashboard"
assert_contains "up: image pulled" "$(log)" "docker pull --quiet $IMAGE"
assert_eq "up: the image is pulled before anything starts" yes \
  "$( (($(line_of 'docker pull ') < $(line_of 'up -d manager dashboard'))) && echo yes || echo no)"
assert_not_contains "up: pulled, so no local copy looked for" "$(log)" "docker image ls"
assert_contains "up: inhibitor" "$(log)" "systemd-run --user --quiet --collect --unit=homerunner-inhibit systemd-inhibit --what=sleep --who=homerunner --why=CI runners are up sleep infinity"
assert_contains "up: configured slots" "$(log)" "docker: HOMERUNNER_SLOTS=2"
assert_not_contains "up: no drain setting" "$(log)" "docker: HOMERUNNER_SLOTS=0"
safe "up"

sandbox
make_config HOMERUNNER_SLOTS=1
steps "$MANAGER" "" running
out "$WORKERS" "homerunner-1 running"
try "$CMD" up
assert_eq "up, one runner: output" "Up: 1 runner. Dashboard: http://127.0.0.1:4780" "$(tail -n 1 <<< "$OUT")"

# The second run finds the manager running
: > "$STUB_LOG"
try "$CMD" up
assert_eq "up twice: status" 0 "$STATUS"
assert_eq "up twice: output" "Already up." "$OUT"
assert_eq "up twice: no second start" 0 "$(lines 'up -d manager dashboard')"
assert_eq "up twice: the inhibitor is made sure of" 1 "$(lines 'systemd-run --user')"
assert_eq "up twice: the dashboard is made sure of, alone" 1 "$(lines 'up -d --no-deps dashboard$')"
assert_not_contains "up twice: no pull" "$(log)" "docker pull"

# The dashboard cannot start again: said, and the runners are still up
printf '1\n' > "$STUB_DIR/docker.up.status"
try "$CMD" up
assert_eq "up twice, dashboard will not start: status" 0 "$STATUS"
assert_eq "up twice, dashboard will not start: output" "Already up." "$OUT"
assert_eq "up twice, dashboard will not start: says so" "The dashboard could not start. Run homerunner down, then homerunner up." "$ERR"
rm "$STUB_DIR/docker.up.status"

# A drain left by Ctrl-C in down is not "up"
mkdir -p "$HOMERUNNER_DATA_DIR"
: > "$HOMERUNNER_DATA_DIR/draining"
try "$CMD" up
assert_eq "up after a stopped down: starts again" 1 "$(lines 'up -d manager dashboard')"
assert_eq "up after a stopped down: drain mark removed" no "$(mark)"

# The runner image has moved and the pull is slow: up waits for it with no deadline, so it never eats the wait for the
# first runner (that wait starts after compose up; a 2 s wait set before a 3 s pull would be over at its first poll)
sandbox
steps "$MANAGER" "" running
steps "$WORKERS" "" "homerunner-1 running"
printf '3\n' > "$STUB_DIR/docker.pull.sleep"
HOMERUNNER_UP_FIRST_RUNNER_SECONDS=2 try timeout 20 "$CMD" up
assert_eq "up, slow pull: status" 0 "$STATUS"
assert_eq "up, slow pull: said first" "Pulling the runner image…" "$(head -n 1 <<< "$OUT")"
assert_contains "up, slow pull: pulled" "$(log)" "docker pull --quiet $IMAGE"
assert_eq "up, slow pull: before compose up" yes \
  "$( (($(line_of 'docker pull ') < $(line_of 'up -d manager dashboard'))) && echo yes || echo no)"
assert_contains "up, slow pull: up" "$OUT" "Up: 2 runners."

# The pull fails but the image is on this PC: up says so, and starts with that copy
sandbox
make_config HOMERUNNER_IMAGE=example.invalid/runner:1
steps "$MANAGER" "" running
out "$WORKERS" "homerunner-1 running"
printf '1\n' > "$STUB_DIR/docker.pull.status"
out ls "sha256:0123456789ab"
try "$CMD" up
assert_eq "up, pull fails, local copy: status" 0 "$STATUS"
assert_eq "up, pull fails, local copy: says so, once" "Could not pull the runner image example.invalid/runner:1; using the copy on this PC." "$ERR"
assert_contains "up, pull fails, local copy: looked for that image" "$(log)" "docker image ls --quiet example.invalid/runner:1"
assert_contains "up, pull fails, local copy: started" "$(log)" "up -d manager dashboard"
assert_contains "up, pull fails, local copy: up" "$OUT" "Up: 2 runners."
safe "up, pull fails, local copy"

# The pull fails and the image is not on this PC: the pull advice, and nothing starts
sandbox
steps "$MANAGER" "" running
printf '1\n' > "$STUB_DIR/docker.pull.status"
try "$CMD" up
assert_eq "up, pull fails, no local copy: status" 1 "$STATUS"
assert_eq "up, pull fails, no local copy: advice" "Could not pull the runner image $IMAGE. Check the network and the name (HOMERUNNER_IMAGE in $HOMERUNNER_CONFIG_FILE), then try again." "$ERR"
assert_contains "up, pull fails, no local copy: looked for a local copy" "$(log)" "docker image ls --quiet $IMAGE"
assert_not_contains "up, pull fails, no local copy: nothing started" "$(log)" "docker compose"
assert_not_contains "up, pull fails, no local copy: no inhibitor" "$(log)" "systemd-run"
assert_eq "up, pull fails, no local copy: no drain mark" no "$(mark)"

# The manager stops right after the start
sandbox
steps "$MANAGER" "" exited
out --no-log-prefix "Set HOMERUNNER_TARGET to an organization, or owner/repository."
try "$CMD" up
assert_eq "up exited: status" 1 "$STATUS"
assert_contains "up exited: heading" "$OUT$ERR" "The manager stopped:"
assert_contains "up exited: last log line" "$OUT$ERR" "Set HOMERUNNER_TARGET to an organization, or owner/repository."
assert_contains "up exited: asked for one log line" "$(log)" "logs --tail 1 --no-log-prefix manager"
assert_eq "up exited: compose down" 1 "$(lines ' down$')"
assert_contains "up exited: inhibitor stopped" "$(log)" "systemctl --user stop homerunner-inhibit"
assert_not_contains "up exited: no success line" "$OUT" "Up: "
safe "up exited"

# It stops a second after the start
sandbox
steps "$MANAGER" "" running exited
out --no-log-prefix "Error: crashed"
HOMERUNNER_UP_WATCH_SECONDS=2 try "$CMD" up
assert_eq "up exited later: status" 1 "$STATUS"
assert_contains "up exited later: last log line" "$OUT$ERR" "Error: crashed"

# The manager runs, but GitHub refuses its token: it retries for ever and no runner starts
sandbox
steps "$MANAGER" "" running
out --no-log-prefix "$REFUSED"
HOMERUNNER_UP_FIRST_RUNNER_SECONDS=30 try timeout 10 "$CMD" up
assert_eq "up, token refused: status" 1 "$STATUS"
assert_not_contains "up, token refused: no wait for a runner" "$OUT" "Waiting for the first runner."
assert_eq "up, token refused: says why" "No runner has started yet. The manager says:
$REFUSED
GitHub refused the token. Run ./install again." "$ERR"
assert_not_contains "up, token refused: no success line" "$OUT" "Up: "
assert_eq "up, token refused: compose down" 1 "$(lines ' down$')"
assert_contains "up, token refused: inhibitor stopped" "$(log)" "systemctl --user stop homerunner-inhibit"
assert_eq "up, token refused: no drain" 0 "$(lines 'up -d --no-deps')"
safe "up, token refused"

sandbox
steps "$MANAGER" "" running
out --no-log-prefix "${REFUSED/401/403}"
try "$CMD" up
assert_eq "up, token forbidden: status" 1 "$STATUS"
assert_eq "up, token forbidden: says it needs read and write" \
  "GitHub refused the token (HTTP 403): it lacks the permission Administration: read and write on acme/web (it needs read and write, not read-only). Run ./install again." \
  "$(tail -n 1 <<< "$ERR")"
sandbox
make_config HOMERUNNER_TARGET=acme
steps "$MANAGER" "" running
out --no-log-prefix "${REFUSED/401/403}"
try "$CMD" up
assert_eq "up, token forbidden, organization: names its permission" \
  "GitHub refused the token (HTTP 403): it lacks the permission Self-hosted runners: read and write on acme (it needs read and write, not read-only). Run ./install again." \
  "$(tail -n 1 <<< "$ERR")"

# After a reboot the manager removes the workers left over and starts new ones a minute later: up waits for the first
sandbox
steps "$MANAGER" "" running
steps "$WORKERS" "homerunner-1 exited" "" "homerunner-1 running"
HOMERUNNER_UP_FIRST_RUNNER_SECONDS=5 try timeout 10 "$CMD" up
assert_eq "up after a reboot: status" 0 "$STATUS"
assert_eq "up after a reboot: waits, said once" 1 "$(grep -c '^Waiting for the first runner.$' <<< "$OUT")"
assert_contains "up after a reboot: up" "$OUT" "Up: 2 runners."

# No runner by the end of that wait: the manager's line, no token advice. (2 s: SECONDS ticks on the clock's second,
# so a 1 s wait can be over before its first poll.)
sandbox
steps "$MANAGER" "" running
out --no-log-prefix "Slots: 2 (4 CPUs, 7 GiB each, X64)."
HOMERUNNER_UP_FIRST_RUNNER_SECONDS=2 try timeout 10 "$CMD" up
assert_eq "up, first runner never comes: status" 1 "$STATUS"
assert_eq "up, first runner never comes: waited, said once" 1 "$(grep -c '^Waiting for the first runner.$' <<< "$OUT")"
assert_contains "up, first runner never comes: says why" "$ERR" "No runner has started yet. The manager says:
Slots: 2 (4 CPUs, 7 GiB each, X64)."

# The manager stops during that wait: a failure at once, as during the watch
sandbox
steps "$MANAGER" "" running running exited
HOMERUNNER_UP_FIRST_RUNNER_SECONDS=30 try timeout 10 "$CMD" up
assert_eq "up, manager stops while waiting: status" 1 "$STATUS"
assert_contains "up, manager stops while waiting: heading" "$ERR" "The manager stopped:"

# The manager cannot pull the runner image (offline, registry down, a wrong HOMERUNNER_IMAGE) and stops: up names
# the image, stops the manager, finds no worker left and cleans up as for a refused token
PULL_FAILED="Worker image pull failed."
for when in "during the watch" "while waiting for the first runner"; do
  sandbox
  make_config HOMERUNNER_IMAGE=example.invalid/runner:1
  if [[ "$when" == "during the watch" ]]; then
    steps "$MANAGER" "" exited
    out --no-log-prefix "$PULL_FAILED"
  else
    steps "$MANAGER" "" running running exited
    steps --no-log-prefix "Slots: 2 (4 CPUs, 7 GiB each, X64)." "$PULL_FAILED"
  fi
  HOMERUNNER_UP_FIRST_RUNNER_SECONDS=30 try timeout 10 "$CMD" up
  assert_eq "up, image pull fails $when: status" 1 "$STATUS"
  assert_eq "up, image pull fails $when: names the image" "The manager stopped:
$PULL_FAILED
Could not pull the runner image example.invalid/runner:1. Check the network and the name (HOMERUNNER_IMAGE in $HOMERUNNER_CONFIG_FILE), then try again." "$ERR"
  assert_eq "up, image pull fails $when: the manager stopped before the workers are looked at" yes \
    "$( (($(line_of 'stop manager$') < $(line_of "ps -a --filter $POOL"))) && echo yes || echo no)"
  assert_eq "up, image pull fails $when: then cleaned up" yes \
    "$( (($(line_of "ps -a --filter $POOL") < $(line_of ' down$'))) && echo yes || echo no)"
  assert_eq "up, image pull fails $when: no worker left, so no drain" 0 "$(lines 'up -d --no-deps')"
  assert_eq "up, image pull fails $when: one compose down" 1 "$(lines ' down$')"
  assert_contains "up, image pull fails $when: inhibitor stopped" "$(log)" "systemctl --user stop homerunner-inhibit"
  assert_eq "up, image pull fails $when: no drain mark" no "$(mark)"
  assert_not_contains "up, image pull fails $when: no success line" "$OUT" "Up: "
done

# Another stop of the manager gets no image advice
sandbox
steps "$MANAGER" "" exited
out --no-log-prefix "Set HOMERUNNER_TARGET to an organization, or owner/repository."
try "$CMD" up
assert_not_contains "up exited, another reason: no image advice" "$ERR" "Could not pull"

# A leftover the manager cannot remove (GitHub unreachable) is still there after the wait: drained
sandbox
steps "$MANAGER" "" running
out --no-log-prefix "GitHub runner API unavailable or malformed; no replacement launched."
steps "$WORKERS" "homerunner-1 exited" "homerunner-1 exited" ""
try timeout 10 "$CMD" up
assert_eq "up, no runner yet: status" 1 "$STATUS"
assert_eq "up, no runner yet: says why" "No runner has started yet. The manager says:
GitHub runner API unavailable or malformed; no replacement launched." "$(head -n 2 <<< "$ERR")"
assert_not_contains "up, no runner yet: not the token" "$ERR" "GitHub refused the token."
assert_line "up, no runner yet: leftover drained" "$OUT" "Some runners had started. Stopping them."

# A failed up drains the runners that had started (here: the dashboard's port was taken), so none stays registered
sandbox
printf '1\n' > "$STUB_DIR/docker.up.#1.status"
printf '0\n' > "$STUB_DIR/docker.up.#2.status"
steps "$MANAGER" "" running
steps "$WORKERS" "homerunner-1 running" "homerunner-1 running" ""
try timeout 10 "$CMD" up
assert_eq "up fails with a runner: status" 1 "$STATUS"
assert_contains "up fails with a runner: says so" "$ERR" "Could not start the runners."
assert_line "up fails with a runner: stops it" "$OUT" "Some runners had started. Stopping them."
assert_contains "up fails with a runner: drain start" "$(grep -A3 'up -d --no-deps manager$' "$STUB_LOG")" "docker: HOMERUNNER_SLOTS=0"
assert_eq "up fails with a runner: compose down after the last worker went" yes \
  "$( (($(line_of "ps -a --filter $POOL") < $(line_of ' down$'))) && echo yes || echo no)"
assert_eq "up fails with a runner: one compose down" 1 "$(lines ' down$')"
assert_eq "up fails with a runner: drain mark removed" no "$(mark)"
assert_not_contains "up fails with a runner: no success line" "$OUT" "Up: "
safe "up fails with a runner"

# A failed up stops the manager before it looks for runners: one the manager was still registering is drained
sandbox
printf '1\n' > "$STUB_DIR/docker.up.#1.status"
printf '0\n' > "$STUB_DIR/docker.up.#2.status"
steps "$MANAGER" "" running
out inspect "acme/web"
mkdir "$STUB_DIR/stopping.1" "$STUB_DIR/stopping.2"
STUB_DIR="$STUB_DIR/stopping.1" steps "$WORKERS" "homerunner-1 running" "homerunner-1 running" ""
printf '1\n' > "$STUB_DIR/stopping.1/docker.rm.status"
printf '0\n' > "$STUB_DIR/stopping.2/docker.rm.status"
try timeout 10 "$CMD" up
assert_eq "up fails while a runner registers: status" 1 "$STATUS"
assert_eq "up fails while a runner registers: the manager stopped first" yes \
  "$( (($(line_of 'stop manager$') < $(grep -n -- "ps -a --filter $POOL" "$STUB_LOG" | head -1 | cut -d: -f1))) && echo yes || echo no)"
assert_line "up fails while a runner registers: drained" "$OUT" "Some runners had started. Stopping them."
assert_eq "up fails while a runner registers: compose down after the last worker went" yes \
  "$( (($(line_of "ps -a --filter $POOL") < $(line_of ' down$'))) && echo yes || echo no)"
assert_not_contains "up fails while a runner registers: no network hint" "$ERR" "docker network rm"

# The manager stops during the watch and leaves a runner: drained the same way
sandbox
steps "$MANAGER" "" exited running
steps "$WORKERS" "homerunner-1 running" "homerunner-1 running" ""
try timeout 10 "$CMD" up
assert_eq "up exited with a runner: status" 1 "$STATUS"
assert_contains "up exited with a runner: heading" "$ERR" "The manager stopped:"
assert_line "up exited with a runner: stops it" "$OUT" "Some runners had started. Stopping them."
assert_eq "up exited with a runner: drained" 1 "$(lines 'up -d --no-deps manager$')"
assert_eq "up exited with a runner: compose down" 1 "$(lines ' down$')"

# That drain cannot finish: the drain mark (and a sleep inhibitor) stay, and up says what to run
sandbox
printf '1\n' > "$STUB_DIR/docker.up.#1.status"
printf '0\n' > "$STUB_DIR/docker.up.#2.status"
steps "$MANAGER" "" running exited
out "$WORKERS" "homerunner-1 running"
out --no-log-prefix "Error: the daemon went away"
# The network is ours, and cannot go while the worker is on it
out inspect "acme/web"
printf '1\n' > "$STUB_DIR/docker.rm.status"
try timeout 10 "$CMD" up
assert_eq "up, drain cannot finish: status" 1 "$STATUS"
assert_eq "up, drain cannot finish: what to run" "Run homerunner down." "$(tail -n 1 <<< "$ERR")"
assert_eq "up, drain cannot finish: drain marked" yes "$(mark)"
assert_not_contains "up, drain cannot finish: inhibitor kept" "$(log)" "systemctl --user stop"
assert_eq "up, drain cannot finish: no compose down" 0 "$(lines ' down$')"
assert_not_contains "up, drain cannot finish: no network hint" "$ERR" "docker network rm"

# Ctrl-C during the watch says what may be running
sandbox
out "$MANAGER" ""
HOMERUNNER_UP_WATCH_SECONDS=5 try timeout 10 timeout --foreground --preserve-status -s INT 1 "$CMD" up
assert_eq "up Ctrl-C: status" 130 "$STATUS"
assert_line "up Ctrl-C: message" "$OUT" "Interrupted. The runners may be starting; run homerunner status, or homerunner down."
assert_eq "up Ctrl-C: no compose down" 0 "$(lines ' down$')"

# --- down
sandbox
try "$CMD" down
assert_eq "down nothing: status" 0 "$STATUS"
assert_eq "down nothing: output" "Already down." "$OUT"
assert_not_contains "down nothing: no compose" "$(log)" "docker compose"

sandbox
out "$MANAGER" running
out "$DASHBOARD" running
steps "$WORKERS" "homerunner-2 running" "homerunner-2 running" "homerunner-2 running" ""
job_log
out inspect "acme/web"
try "$CMD" down
assert_eq "down: status" 0 "$STATUS"
assert_eq "down: waiting line once" 1 "$(grep -c '^Waiting for homerunner-2: Node 26 tests$' <<< "$OUT")"
assert_contains "down: final line" "$OUT" "Down. Nothing is left running."
assert_contains "down: drain start" "$(grep -A3 'up -d --no-deps manager$' "$STUB_LOG")" "docker: HOMERUNNER_SLOTS=0"
assert_eq "down: dashboard not started again" 0 "$(lines 'up -d manager dashboard')"
assert_eq "down: one compose down" 1 "$(lines ' down$')"
last_ps="$(line_of "ps -a --filter $POOL")"
assert_eq "down: compose down after the last worker vanished" yes "$( ((last_ps < $(line_of ' down$'))) && echo yes || echo no)"
assert_eq "down: four worker polls" 4 "$(lines "ps -a --filter $POOL")"
assert_contains "down: inhibitor stopped" "$(log)" "systemctl --user stop homerunner-inhibit"
assert_contains "down: network removed" "$(log)" "docker network rm homerunner"
assert_eq "down: drain mark removed" no "$(mark)"
safe "down"

# A network without the pool label is another owner's: it stays
sandbox
out "$MANAGER" running
out inspect ""
try "$CMD" down
assert_eq "down foreign network: status" 0 "$STATUS"
assert_not_contains "down foreign network: kept" "$(log)" "docker network rm"
assert_contains "down foreign network: label asked" "$(log)" "docker network inspect --format {{index .Labels \"io.github.yh-team.homerunner.pool\"}} homerunner"

# The manager labels the network with its target: one left from an earlier target is ours too, so it goes
sandbox
out "$MANAGER" running
out inspect "acme/old"
try "$CMD" down
assert_eq "down, network of an earlier target: status" 0 "$STATUS"
assert_contains "down, network of an earlier target: removed" "$(log)" "docker network rm homerunner"

# Two busy runners
sandbox
out "$MANAGER" running
steps "$WORKERS" $'homerunner-1 running\nhomerunner-2 running' $'homerunner-2 running' ""
out homerunner-1 "2026-12-10 10:00:00Z: Running job: Lint"
out homerunner-2 $'2026-12-10 10:00:00Z: Running job: Old\n2026-12-10 10:01:00Z: Job Old completed with result: Succeeded\n2026-12-10 10:02:00Z: Running job: Node 26 tests'
try "$CMD" down
assert_contains "down two busy: first" "$OUT" "Waiting for homerunner-1: Lint"
assert_contains "down two busy: second" "$OUT" "Waiting for homerunner-2: Node 26 tests"
assert_not_contains "down two busy: closed job ignored" "$OUT" "Old"
assert_eq "down two busy: the set changed, so homerunner-2 is listed again" 2 "$(grep -c 'Waiting for homerunner-2' <<< "$OUT")"

# Ctrl-C
sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-2 running"
job_log
try timeout 10 timeout --foreground --preserve-status -s INT 1 "$CMD" down
assert_eq "down Ctrl-C: status" 130 "$STATUS"
assert_contains "down Ctrl-C: message" "$OUT" "Still draining. Run homerunner down again to finish."
assert_not_contains "down Ctrl-C: no compose down" "$(log)" " down"
assert_not_contains "down Ctrl-C: inhibitor kept" "$(log)" "systemctl"
assert_not_contains "down Ctrl-C: network kept" "$(log)" "docker network"
assert_eq "down Ctrl-C: drain marked" yes "$(mark)"
safe "down Ctrl-C"

# --force
sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-2 running"
job_log
try timeout 10 "$CMD" down --force
assert_eq "force never goes: status" 1 "$STATUS"
assert_contains "force never goes: names it" "$OUT$ERR" "homerunner-2"
assert_contains "force never goes: message" "$OUT$ERR" "GitHub has not released these yet. Run homerunner down again in a few minutes."
assert_contains "force never goes: stopped" "$(log)" "docker stop homerunner-2"
assert_not_contains "force never goes: no compose down" "$(log)" " down"
assert_not_contains "force never goes: no network removal" "$(log)" "docker network rm"
assert_contains "force never goes: drain started" "$(grep -A3 'up -d --no-deps manager$' "$STUB_LOG")" "docker: HOMERUNNER_SLOTS=0"
safe "force never goes"

sandbox
out "$MANAGER" running
steps "$WORKERS" "homerunner-2 running" "homerunner-2 running" "homerunner-2 running" ""
job_log
# 1 s polls, so the 1 s idle wait polls once or twice and the worker is still there to stop. The wait after the stop
# ends when the worker goes; 10 s, as a 1 s one can be over before its second poll (SECONDS ticks on the clock's second).
HOMERUNNER_POLL_SECONDS=1 HOMERUNNER_FORCE_STOP_SECONDS=10 try "$CMD" down --force
assert_eq "force: status" 0 "$STATUS"
assert_contains "force: stopped the busy worker" "$(log)" "docker stop homerunner-2"
assert_contains "force: down" "$OUT" "Down. Nothing is left running."
assert_eq "force: compose down" 1 "$(lines ' down$')"
safe "force"

# --- status
new_sandbox
out "$MANAGER" running
out "$WORKERS" $'homerunner-1 running\nhomerunner-2 running'
out homerunner-2 "2026-12-10 10:00:00Z: Running job: Node 26 tests"
try "$CMD" status
assert_eq "status: status" 0 "$STATUS"
assert_line "status: manager" "$OUT" "Manager: running"
assert_line "status: busy worker" "$OUT" "  homerunner-2 running: Node 26 tests"
assert_line "status: idle worker" "$OUT" "  homerunner-1 running: waiting for a job"
assert_not_contains "status: no compose" "$(log)" "docker compose"
assert_not_contains "status: running manager, no leftover advice" "$OUT" "Left over"
safe "status"

new_sandbox
out "$WORKERS" "homerunner-1 exited"
try "$CMD" status
assert_line "status left over: manager" "$OUT" "Manager: absent"
assert_line "status left over: worker" "$OUT" "  homerunner-1 exited"
assert_line "status left over: advice" "$OUT" "Left over from a restart. Run homerunner up or down to clean up."

new_sandbox
try "$CMD" status
assert_eq "status down: output" "The runners are down." "$OUT"

# Once installed: the target, and the runs-on line a workflow needs, from HOMERUNNER_LABELS as the manager cleans them
sandbox
try "$CMD" status
assert_eq "status down, installed: output" "Target: acme/web
In a workflow: runs-on: [self-hosted, homerunner]
The runners are down." "$OUT"
assert_not_contains "status down, installed: no compose" "$(log)" "docker compose"

sandbox
make_config "HOMERUNNER_TARGET=acme 'HOMERUNNER_LABELS= gpu, fast,self-hosted,GPU'"
out "$MANAGER" running
out "$WORKERS" "homerunner-1 running"
try "$CMD" status
assert_eq "status, labels: status" 0 "$STATUS"
assert_line "status, labels: target" "$OUT" "Target: acme"
assert_line "status, labels: runs-on" "$OUT" "In a workflow: runs-on: [self-hosted, gpu, fast]"
assert_line "status, labels: then the manager" "$(sed -n 3p <<< "$OUT")" "Manager: running"

# A label the manager would refuse: named, and no runs-on line that would not work
sandbox
make_config "'HOMERUNNER_LABELS=gpu,a;b'"
try "$CMD" status
assert_eq "status, refused label: status" 0 "$STATUS"
assert_contains "status, refused label: named" "$ERR" '"a;b"'
assert_not_contains "status, refused label: no runs-on line" "$OUT" "runs-on"
assert_line "status, refused label: still the state" "$OUT" "The runners are down."

# A job whose name holds the parsers' words is still running (dashboard/state.py reads it the same way)
new_sandbox
out "$MANAGER" running
out "$WORKERS" $'homerunner-1 running\nhomerunner-2 running'
out homerunner-1 "2026-12-10 10:00:00Z: Running job: Lint completed with result: ok"
out homerunner-2 "2026-12-10 10:00:00Z: Running job: a: Running job: b"
try "$CMD" status
assert_line "status, job named with the completion words" "$OUT" "  homerunner-1 running: Lint completed with result: ok"
assert_line "status, job named with the start words" "$OUT" "  homerunner-2 running: a: Running job: b"

# A job controls its name (and can write its own log): only printable characters reach the terminal, at most 120
LONG_JOB="$(printf 'x%.0s' {1..500})"
new_sandbox
out "$MANAGER" running
out "$WORKERS" $'homerunner-1 running\nhomerunner-2 running\nhomerunner-3 running'
printf '2026-12-10 10:00:00Z: Running job: evil\e[2J\e]0;owned\a\tname\r\n' > "$STUB_DIR/docker.homerunner-1.out"
out homerunner-2 "2026-12-10 10:00:00Z: Running job: $LONG_JOB"
printf '2026-12-10 10:00:00Z: Running job: \e\a\r\n' > "$STUB_DIR/docker.homerunner-3.out"
try "$CMD" status
assert_line "status, job name with escape sequences: printable characters only" "$OUT" "  homerunner-1 running: evil[2J]0;ownedname"
assert_not_contains "status, job name with escape sequences: no escape character" "$OUT" $'\e'
assert_not_contains "status, job name with escape sequences: no bell" "$OUT" $'\a'
assert_line "status, a 500-character job name: cut at 120" "$OUT" "  homerunner-2 running: ${LONG_JOB:0:120}"
assert_line "status, a job name with nothing printable: still a job" "$OUT" "  homerunner-3 running: (unnamed job)"
sandbox
out "$MANAGER" running
steps "$WORKERS" "homerunner-1 running" ""
printf '2026-12-10 10:00:00Z: Running job: evil\e[2J name\n' > "$STUB_DIR/docker.homerunner-1.out"
try "$CMD" down
assert_line "down, job name with an escape sequence: printable characters only" "$OUT" "Waiting for homerunner-1: evil[2J name"

# The dashboard's numbers, when it answers (dashboard/server.py's /api/state); it names homerunner-<n> runner-<n>
DASHBOARD_STATE='{"manager": "healthy", "manager_up_seconds": 600, "stale": false, "draining": false,
 "limits": {"cpus": 4, "memory_bytes": 7516192768},
 "runners": [{"slot": "runner-1", "phase": "idle", "job": null, "job_seconds": null, "cpu_cores": 0.04, "memory_bytes": 322122547},
  {"slot": "runner-2", "phase": "busy", "job": "Node 26 tests", "job_seconds": 365, "cpu_cores": 3.1, "memory_bytes": 3650722201},
  {"slot": "runner-3", "phase": "busy", "job": "PHP 8.4 tests", "job_seconds": 4325, "cpu_cores": 4, "memory_bytes": 7516192768}],
 "host": {"cpu_percent": 21.4, "cpus": 16, "memory_used_bytes": 18468359782, "memory_total_bytes": 32212254720}, "recent": []}'
sandbox
out "$MANAGER" running
out "$DASHBOARD" running
out "$WORKERS" $'homerunner-1 running\nhomerunner-2 running\nhomerunner-3 running'
out homerunner-2 "2026-12-10 10:00:00Z: Running job: Node 26 tests"
out homerunner-3 "2026-12-10 10:00:00Z: Running job: PHP 8.4 tests"
printf '%s\n' "$DASHBOARD_STATE" > "$STUB_DIR/curl.out"
try "$CMD" status
assert_eq "status with numbers: status" 0 "$STATUS"
assert_eq "status with numbers: output" "Target: acme/web
In a workflow: runs-on: [self-hosted, homerunner]
Manager: running
Dashboard: running
  homerunner-1 running: waiting for a job, CPU 0.0 / 4, memory 0.3 / 7.0 GiB
  homerunner-2 running: Node 26 tests (6 m 05 s), CPU 3.1 / 4, memory 3.4 / 7.0 GiB
  homerunner-3 running: PHP 8.4 tests (1 h 12 m), CPU 4.0 / 4, memory 7.0 / 7.0 GiB
This PC: CPU 21 % of 16 cores, memory 17.2 / 30.0 GiB" "$OUT"
assert_contains "status with numbers: 2 s limit" "$(log)" "curl -sf --max-time 2 http://127.0.0.1:4780/api/state"
safe "status with numbers"

jq '.limits = {"cpus": null, "memory_bytes": null}' <<< "$DASHBOARD_STATE" > "$STUB_DIR/curl.out"
try "$CMD" status
assert_line "status with numbers, no caps known" "$OUT" "  homerunner-2 running: Node 26 tests (6 m 05 s), CPU 3.1 cores, memory 3.4 GiB"

# The dashboard does not answer: what Docker says, as before
printf '28\n' > "$STUB_DIR/curl.status"
: > "$STUB_DIR/curl.out"
try "$CMD" status
assert_eq "status, dashboard silent: status" 0 "$STATUS"
assert_eq "status, dashboard silent: output" "Target: acme/web
In a workflow: runs-on: [self-hosted, homerunner]
Manager: running
Dashboard: running
  homerunner-1 running: waiting for a job
  homerunner-2 running: Node 26 tests
  homerunner-3 running: PHP 8.4 tests" "$OUT"

# No dashboard: it is not asked
sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-1 running"
printf '%s\n' "$DASHBOARD_STATE" > "$STUB_DIR/curl.out"
try "$CMD" status
assert_not_contains "status, no dashboard: not asked" "$(log)" "curl "
assert_no_line "status, no dashboard: no numbers" "$OUT" "This PC: CPU 21 % of 16 cores, memory 17.2 / 30.0 GiB"

# --- logs
sandbox
try "$CMD" logs
assert_eq "logs: status" 0 "$STATUS"
assert_contains "logs: compose logs" "$(log)" "-f $REPO/compose.yml logs --tail 100 -f manager"

# --- update
sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-2 running"
job_log
try "$CMD" update
assert_eq "update busy: status" 1 "$STATUS"
assert_eq "update busy: message" "A job is running. Try again when it is done." "$ERR"
assert_not_contains "update busy: no git" "$(log)" "git "
safe "update busy"

# update pulls this checkout (the manager is in it), then the runner image, then restarts the runners that were up
sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-2 running"
out homerunner-2 $'2026-12-10 10:00:00Z: Running job: Old\n2026-12-10 10:01:00Z: Job Old completed with result: Failed'
try "$CMD" update
assert_eq "update idle worker: status" 0 "$STATUS"
assert_contains "update: pull" "$(log)" "git -C $REPO pull --ff-only"
assert_contains "update: image pulled" "$(log)" "docker pull --quiet $IMAGE"
assert_contains "update: restarted" "$(log)" "-f $REPO/compose.yml up -d --force-recreate manager dashboard"
assert_contains "update: restarted with the configured slots" \
  "$(grep -A2 'up -d --force-recreate manager dashboard$' "$STUB_LOG")" "docker: HOMERUNNER_SLOTS=2"
pull_at="$(line_of ' pull --ff-only')" image_at="$(line_of 'docker pull ')" restart_at="$(line_of ' --force-recreate ')"
assert_eq "update: pull, then the image, then the restart" yes \
  "$( ((pull_at < image_at && image_at < restart_at)) && echo yes || echo no)"
assert_eq "update: no other repository fetched, every git call is on this checkout" "" \
  "$(grep '^git ' "$STUB_LOG" | grep -v "^git -C $REPO ")"
assert_line "update: says so" "$OUT" "Updated. The runners restarted to use it."
assert_eq "update: the manager is looked at again after the restart" yes \
  "$( ((restart_at < $(line_of 'service=manager --format'))) && echo yes || echo no)"
safe "update"

# The new manager stops at once (a bad setting, say): update says so instead of "restarted"
sandbox
steps "$MANAGER" running exited
out "$WORKERS" ""
out --no-log-prefix "Set HOMERUNNER_TARGET to an organization, or owner/repository."
try "$CMD" update
assert_eq "update, new manager stops: status" 1 "$STATUS"
assert_not_contains "update, new manager stops: no false claim" "$OUT" "restarted"
assert_eq "update, new manager stops: says why" "The manager stopped:
Set HOMERUNNER_TARGET to an organization, or owner/repository.
Updated, but the runners could not restart. Run homerunner down, then homerunner up." "$ERR"

sandbox
try "$CMD" update
assert_eq "update down: status" 0 "$STATUS"
assert_contains "update down: pull" "$(log)" "git -C $REPO pull --ff-only"
assert_contains "update down: image pulled" "$(log)" "docker pull --quiet $IMAGE"
assert_not_contains "update down: nothing restarted" "$(log)" " up -d"
assert_eq "update down: output" "Pulling the runner image $IMAGE. This can take a few minutes.
Updated." "$OUT"

# A manager left from a reboot, or one draining (a down was interrupted), is not up: it is not restarted
sandbox
out "$MANAGER" exited
try "$CMD" update
assert_eq "update, manager exited: status" 0 "$STATUS"
assert_not_contains "update, manager exited: not restarted" "$(log)" " up -d"
sandbox
out "$MANAGER" running
mkdir -p "$HOMERUNNER_DATA_DIR"
: > "$HOMERUNNER_DATA_DIR/draining"
try "$CMD" update
assert_eq "update while draining: status" 0 "$STATUS"
assert_not_contains "update while draining: the drain goes on" "$(log)" " up -d"
assert_line "update while draining: output" "$OUT" "Updated."

# A checkout without an upstream branch has nothing to pull from
sandbox
out "$MANAGER" running
printf '1\n' > "$STUB_DIR/git.rev-parse.status"
try "$CMD" update
assert_eq "update, no upstream: status" 1 "$STATUS"
assert_eq "update, no upstream: message" "This checkout ($REPO) has no upstream branch to pull from. Set one with git branch --set-upstream-to, then run homerunner update again." "$ERR"
assert_contains "update, no upstream: asked git" "$(log)" "git -C $REPO rev-parse --verify --quiet @{upstream}"
assert_not_contains "update, no upstream: no pull" "$(log)" " pull "
assert_not_contains "update, no upstream: nothing restarted" "$(log)" " up -d"

# git cannot pull (the branch went its own way, or no network): stops before the image and the restart
sandbox
out "$MANAGER" running
printf '1\n' > "$STUB_DIR/git.pull.status"
try "$CMD" update
assert_eq "update, git pull fails: status" 1 "$STATUS"
assert_line "update, git pull fails: message" "$ERR" "Could not update $REPO; git says why above."
assert_not_contains "update, git pull fails: no image pull" "$(log)" "docker pull"
assert_not_contains "update, git pull fails: nothing restarted" "$(log)" " up -d"

# The image cannot be pulled: named, and the runners still restart, since the new code is on disk (the manager uses
# the image already on this PC)
sandbox
out "$MANAGER" running
printf '1\n' > "$STUB_DIR/docker.pull.status"
try "$CMD" update
assert_eq "update, image pull fails: status" 1 "$STATUS"
assert_eq "update, image pull fails: names the image" "Could not pull the runner image $IMAGE. Check the network and the name (HOMERUNNER_IMAGE in $HOMERUNNER_CONFIG_FILE), then try again." "$ERR"
assert_contains "update, image pull fails: restarted on the new code" "$(log)" "up -d --force-recreate manager dashboard"
assert_eq "update, image pull fails: output" "Pulling the runner image $IMAGE. This can take a few minutes.
Updated. The runners restarted to use it." "$OUT"
sandbox
printf '1\n' > "$STUB_DIR/docker.pull.status"
try "$CMD" update
assert_eq "update down, image pull fails: status" 1 "$STATUS"
assert_line "update down, image pull fails: the code is updated" "$OUT" "Updated."
assert_not_contains "update down, image pull fails: nothing restarted" "$(log)" " up -d"

# The restart fails
sandbox
out "$MANAGER" running
printf '1\n' > "$STUB_DIR/docker.up.status"
try "$CMD" update
assert_eq "update, restart fails: status" 1 "$STATUS"
assert_eq "update, restart fails: message" "Updated, but the runners could not restart. Run homerunner down, then homerunner up." "$ERR"

# --- uninstall
sandbox
mkdir -p "$HOME/.local/bin"
ln -s "$REPO/bin/homerunner" "$HOME/.local/bin/homerunner"
export HOMERUNNER_SLICE_FILE="$SANDBOX/homerunner.slice"
: > "$HOMERUNNER_SLICE_FILE"
printf 'y\ny\n' > "$SANDBOX/answers"
try bash -c '"$1" uninstall < "$2"' _ "$CMD" "$SANDBOX/answers"
assert_eq "uninstall: status" 0 "$STATUS"
assert_eq "uninstall: link gone" no "$([[ -L "$HOME/.local/bin/homerunner" ]] && echo yes || echo no)"
assert_contains "uninstall: slice removed with sudo" "$(log)" "sudo rm -f $HOMERUNNER_SLICE_FILE"
assert_contains "uninstall: systemd reloaded" "$(log)" "sudo systemctl daemon-reload"
assert_eq "uninstall: config gone" no "$([[ -e "$HOMERUNNER_CONFIG_DIR" ]] && echo yes || echo no)"
assert_contains "uninstall: asked about the slice" "$ERR" "Remove the low-priority group ($HOMERUNNER_SLICE_FILE, needs sudo)? (y/n)"
assert_contains "uninstall: asked about the configuration" "$ERR" "Remove the configuration, which holds the GitHub token ($HOMERUNNER_CONFIG_DIR)? (y/n)"
# Every path it asks about or acts on is in this sandbox (or is this checkout, which it only names)
assert_eq "uninstall: no path outside the sandbox" "" \
  "$(grep -oE '(^|[ (=])/[^ ,)]+' <<< "$(log)"$'\n'"$ERR" | sed 's/^[ (=]//' | grep -v -e "^$SANDBOX/" -e "^$REPO\$" -e "^$REPO/")"
assert_eq "uninstall: the last line names what is left" \
  "Uninstalled. Delete $REPO to remove the rest; docker image rm $IMAGE frees the runner image's space." "$(tail -n 1 <<< "$OUT")"
safe "uninstall"

sandbox
export HOMERUNNER_SLICE_FILE="$SANDBOX/homerunner.slice"
: > "$HOMERUNNER_SLICE_FILE"
printf 'n\nn\n' > "$SANDBOX/answers"
try bash -c '"$1" uninstall < "$2"' _ "$CMD" "$SANDBOX/answers"
assert_eq "uninstall no: status" 0 "$STATUS"
assert_not_contains "uninstall no: slice kept" "$(log)" "sudo"
assert_eq "uninstall no: config kept" yes "$([[ -f "$HOMERUNNER_CONFIG_FILE" ]] && echo yes || echo no)"

# The configuration was deleted first, and nothing is running: no drain (it would need the configuration), and the
# rest still goes
new_sandbox
mkdir -p "$HOME/.local/bin"
ln -s "$REPO/bin/homerunner" "$HOME/.local/bin/homerunner"
export HOMERUNNER_SLICE_FILE="$SANDBOX/homerunner.slice"
: > "$HOMERUNNER_SLICE_FILE"
printf 'y\n' > "$SANDBOX/answers"
try bash -c '"$1" uninstall < "$2"' _ "$CMD" "$SANDBOX/answers"
assert_eq "uninstall without configuration: status" 0 "$STATUS"
assert_not_contains "uninstall without configuration: no install advice" "$ERR" "Run ./install first."
assert_eq "uninstall without configuration: link gone" no "$([[ -L "$HOME/.local/bin/homerunner" ]] && echo yes || echo no)"
assert_contains "uninstall without configuration: asked about the slice" "$ERR" "Remove the low-priority group"
assert_contains "uninstall without configuration: slice removed" "$(log)" "sudo rm -f $HOMERUNNER_SLICE_FILE"
assert_not_contains "uninstall without configuration: no question about a configuration that is not there" "$ERR" "Remove the configuration"
assert_contains "uninstall without configuration: looked for workers" "$(log)" "docker ps -a --filter $POOL"
assert_not_contains "uninstall without configuration: no compose" "$(log)" "docker compose"
assert_contains "uninstall without configuration: done" "$(tail -n 1 <<< "$OUT")" "Uninstalled."
safe "uninstall without configuration"

# Without the configuration but with something still running, it cannot drain: it says so and removes nothing
for what in manager worker dashboard; do
  new_sandbox
  mkdir -p "$HOME/.local/bin"
  ln -s "$REPO/bin/homerunner" "$HOME/.local/bin/homerunner"
  case "$what" in
    manager) out "$MANAGER" running ;;
    worker) out "$WORKERS" "homerunner-1 running" ;;
    dashboard) out "$DASHBOARD" running ;;
  esac
  try bash -c '"$1" uninstall < /dev/null' _ "$CMD"
  assert_eq "uninstall without configuration, $what running: status" 1 "$STATUS"
  assert_eq "uninstall without configuration, $what running: message" "Run ./install first." "$ERR"
  assert_eq "uninstall without configuration, $what running: link kept" yes "$([[ -L "$HOME/.local/bin/homerunner" ]] && echo yes || echo no)"
done

# No slice file (new_sandbox points HOMERUNNER_SLICE_FILE at a path that never exists, never at this machine's own)
sandbox
printf 'n\n' > "$SANDBOX/answers"
try bash -c '"$1" uninstall < "$2"' _ "$CMD" "$SANDBOX/answers"
assert_not_contains "uninstall no slice: no question about it" "$OUT$ERR" "low-priority"

# --- the token is in no child's environment (safe() checks every call above); the library keeps it as a plain variable
# (tests/test_config.sh covers load_config itself). One the caller exported reaches no child, not even the first
# ones, which find the checkout.
sandbox
steps "$MANAGER" "" running
out "$WORKERS" "homerunner-1 running"
watch_for_token readlink dirname
HOMERUNNER_TOKEN=tok-from-the-caller try "$CMD" up
assert_eq "up, token exported by the caller: status" 0 "$STATUS"

# --- Docker stops answering
sandbox
out "$MANAGER" running
printf '1\n' > "$STUB_DIR/docker.$WORKERS.status"
try "$CMD" down
assert_eq "down, docker fails on workers: status" 1 "$STATUS"
assert_contains "down, docker fails on workers: message" "$ERR" "Docker stopped answering."
assert_not_contains "down, docker fails on workers: no compose down" "$(log)" " down"
assert_not_contains "down, docker fails on workers: not done" "$OUT" "Down. Nothing is left running."

sandbox
printf '1\n' > "$STUB_DIR/docker.$MANAGER.status"
try "$CMD" down
assert_eq "down, docker fails on the manager: status" 1 "$STATUS"
assert_not_contains "down, docker fails on the manager: not already down" "$OUT" "Already down."
try "$CMD" up
assert_eq "up, docker fails on the manager: status" 1 "$STATUS"
assert_not_contains "up, docker fails on the manager: nothing started" "$(log)" "up -d"
try "$CMD" status
assert_eq "status, docker fails: status" 1 "$STATUS"
assert_not_contains "status, docker fails: no guess" "$OUT" "Manager: absent"

# --- the manager stops during the drain
sandbox
steps "$MANAGER" running running exited
out "$WORKERS" "homerunner-2 running"
job_log
out --no-log-prefix "Error: the daemon went away"
try timeout 10 "$CMD" down
assert_eq "down, manager stopped: status" 1 "$STATUS"
assert_contains "down, manager stopped: heading" "$ERR" "The manager stopped:"
assert_contains "down, manager stopped: last log line" "$ERR" "Error: the daemon went away"
assert_not_contains "down, manager stopped: no compose down" "$(log)" " down"
assert_not_contains "down, manager stopped: not done" "$OUT" "Down. Nothing is left running."
assert_eq "down, manager stopped: drain stays marked" yes "$(mark)"

# The drain manager's own line is shown whenever it changes
sandbox
out "$MANAGER" running
steps "$WORKERS" "homerunner-1 running" "homerunner-1 running" "homerunner-1 running" ""
steps --no-log-prefix "Slots: 0 (0 CPUs, 0 GiB each, X64)." \
  "Slots: 0 (0 CPUs, 0 GiB each, X64)." \
  "homerunner-1: removed its worker; HOMERUNNER_SLOTS no longer includes this slot."
try "$CMD" down
assert_eq "down, manager's line: status" 0 "$STATUS"
assert_eq "down, manager's line: each once" "The manager says: Slots: 0 (0 CPUs, 0 GiB each, X64).
The manager says: homerunner-1: removed its worker; HOMERUNNER_SLOTS no longer includes this slot." \
  "$(grep '^The manager says: ' <<< "$OUT")"
assert_not_contains "down, manager's line: no settings advice" "$OUT$ERR" "The settings changed"

# The settings were edited while the runners were up: the manager refuses the runners it no longer recognises, and
# down says how to get out (once, however many conflicts the manager reports)
sandbox
SETTINGS_ADVICE="The settings changed while the runners were up: put the old HOMERUNNER_TARGET and HOMERUNNER_LABELS back in $HOMERUNNER_CONFIG_FILE, then run homerunner down."
out "$MANAGER" running
steps "$WORKERS" "homerunner-1 running" "homerunner-1 running" "homerunner-1 running" "homerunner-1 running" ""
steps --no-log-prefix "Runner ownership/configuration conflict: unexpected labels; registration retained." \
  "homerunner-1: ownership conflict; container retained." \
  "Runner ownership/configuration conflict: unexpected labels; registration retained." \
  "homerunner-1: removed its worker; HOMERUNNER_SLOTS no longer includes this slot."
try "$CMD" down
assert_eq "down, settings changed: status" 0 "$STATUS"
assert_eq "down, settings changed: advice said once" 1 "$(grep -Fxc -- "$SETTINGS_ADVICE" <<< "$OUT")"
assert_eq "down, settings changed: after the manager's line" "The manager says: Runner ownership/configuration conflict: unexpected labels; registration retained." \
  "$(grep -Fx -B1 -- "$SETTINGS_ADVICE" <<< "$OUT" | head -n 1)"

# GitHub refuses the drain manager's token: no worker can go, so down stops and says what cures it
sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-1 running"
out --no-log-prefix "$REFUSED"
try timeout 10 "$CMD" down
assert_eq "down, token refused: status" 1 "$STATUS"
assert_line "down, token refused: the manager's line" "$OUT" "The manager says: $REFUSED"
assert_eq "down, token refused: what cures it" "GitHub refused the token. Run ./install again, then homerunner down." "$ERR"
assert_eq "down, token refused: drain marked" yes "$(mark)"
assert_eq "down, token refused: no compose down" 0 "$(lines ' down$')"
assert_not_contains "down, token refused: inhibitor kept" "$(log)" "systemctl --user stop"
safe "down, token refused"

sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-1 running"
out --no-log-prefix "${REFUSED/401/403}"
try timeout 10 "$CMD" down --force
assert_eq "down --force, token forbidden: status" 1 "$STATUS"
assert_eq "down --force, token forbidden: what cures it" "GitHub refused the token. Run ./install again, then homerunner down." "$ERR"
assert_not_contains "down --force, token forbidden: no worker stopped" "$(log)" "docker stop"

sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-1 running"
out --no-log-prefix "$REFUSED"
try bash -c 'timeout 10 "$1" uninstall < /dev/null' _ "$CMD"
assert_eq "uninstall, token refused: status" 1 "$STATUS"
assert_contains "uninstall, token refused: what cures it" "$ERR" "GitHub refused the token. Run ./install again, then homerunner down."
assert_eq "uninstall, token refused: configuration kept" yes "$([[ -f "$HOMERUNNER_CONFIG_FILE" ]] && echo yes || echo no)"

# A second down does not act on a refusal logged before its drain started
sandbox
out "$MANAGER" running
steps "$WORKERS" "homerunner-1 running" ""
out --no-log-prefix "$REFUSED"
: > "$STUB_DIR/docker.--since.out"
try timeout 10 "$CMD" down
assert_eq "down after an old refusal: status" 0 "$STATUS"
assert_contains "down after an old refusal: done" "$OUT" "Down. Nothing is left running."
assert_contains "down after an old refusal: only new lines asked" "$(log)" "logs --since "

# A worker without a job
sandbox
out "$MANAGER" running
steps "$WORKERS" "homerunner-2 running" "homerunner-2 running" ""
try "$CMD" down
assert_eq "down, idle worker: said once" 1 "$(grep -c '^Waiting for GitHub to release homerunner-2$' <<< "$OUT")"

# --- the sleep inhibitor
sandbox
printf '3\n' > "$STUB_DIR/systemctl.is-active.status"
steps "$MANAGER" "" running
out "$WORKERS" "homerunner-1 running"
try "$CMD" up
assert_eq "up, inhibitor not active: still up" 0 "$STATUS"
assert_contains "up, inhibitor not active: warns" "$ERR" "Could not block sleep. If this PC sleeps while the runners are up, a running job fails."
assert_contains "up, inhibitor not active: asked" "$(log)" "systemctl --user is-active --quiet homerunner-inhibit"
assert_contains "up: collects a failed unit" "$(log)" "systemd-run --user --quiet --collect --unit=homerunner-inhibit"
try "$CMD" up
assert_eq "already up, inhibitor not active: still says so" "Already up." "$OUT"
assert_contains "already up, inhibitor not active: warns again" "$ERR" "Could not block sleep."

sandbox
printf '1\n' > "$STUB_DIR/systemd-run.status"
steps "$MANAGER" "" running
out "$WORKERS" "homerunner-1 running"
try "$CMD" up
assert_eq "up, systemd-run refuses but the unit runs: status" 0 "$STATUS"
assert_not_contains "up, systemd-run refuses but the unit runs: no warning" "$ERR" "Could not block sleep."

# compose up fails after part of it started
sandbox
steps "$MANAGER" "" running
printf '1\n' > "$STUB_DIR/docker.up.status"
try "$CMD" up
assert_eq "up, compose up fails: status" 1 "$STATUS"
assert_contains "up, compose up fails: says so" "$ERR" "Could not start the runners."
assert_eq "up, compose up fails: compose down" 1 "$(lines ' down$')"
assert_contains "up, compose up fails: inhibitor stopped" "$(log)" "systemctl --user stop homerunner-inhibit"
assert_not_contains "up, compose up fails: inhibitor never started" "$(log)" "systemd-run"

# --- leftover and status wording
sandbox
out "$MANAGER" exited
out "$WORKERS" "homerunner-1 exited"
try "$CMD" status
assert_line "status after a reboot: manager" "$OUT" "Manager: exited"
assert_line "status after a reboot: advice" "$OUT" "Left over from a restart. Run homerunner up or down to clean up."

sandbox
out "$MANAGER" exited
try "$CMD" status
assert_line "status exited manager, no workers: manager" "$OUT" "Manager: exited"
assert_not_contains "status exited manager, no workers: no advice" "$OUT" "Left over"

sandbox
mkdir -p "$HOMERUNNER_DATA_DIR"
: > "$HOMERUNNER_DATA_DIR/draining"
out "$MANAGER" running
out "$WORKERS" "homerunner-2 running"
job_log
try "$CMD" status
assert_eq "status while draining: first line after the target" "Stopping: waiting for running jobs." "$(sed -n 3p <<< "$OUT")"

sandbox
out "$MANAGER" running
out "$WORKERS" "homerunner-2 running"
printf '1\n' > "$STUB_DIR/docker.homerunner-2.status"
try "$CMD" status
assert_eq "status, worker vanished before its log: status" 0 "$STATUS"
assert_line "status, worker vanished before its log: line" "$OUT" "  homerunner-2 running: waiting for a job"

# --- Already down needs all three absent
sandbox
out "$DASHBOARD" running
try "$CMD" down
assert_not_contains "down, only the dashboard left: not already down" "$OUT" "Already down."
assert_contains "down, only the dashboard left: compose down" "$(log)" " down"

sandbox
out "$WORKERS" "homerunner-1 exited"
try "$CMD" down
assert_not_contains "down, only a worker left: not already down" "$OUT" "Already down."

sandbox
out "$MANAGER" exited
try "$CMD" down
assert_not_contains "down, only an exited manager left: not already down" "$OUT" "Already down."

# --- force: only running workers are stopped, a vanished one is tolerated
sandbox
out "$MANAGER" running
steps "$WORKERS" $'homerunner-1 exited\nhomerunner-2 running' $'homerunner-1 exited\nhomerunner-2 running' $'homerunner-1 exited\nhomerunner-2 running' ""
job_log
printf '1\n' > "$STUB_DIR/docker.stop.status"
HOMERUNNER_POLL_SECONDS=1 HOMERUNNER_FORCE_STOP_SECONDS=10 try "$CMD" down --force
assert_eq "force, stop fails: still finishes" 0 "$STATUS"
assert_eq "force: stops only the running worker" 1 "$(lines 'docker stop')"
assert_contains "force: it is homerunner-2" "$(log)" "docker stop homerunner-2"

# --- uninstall keeps a link that points elsewhere
sandbox
mkdir -p "$HOME/.local/bin"
ln -s /somewhere/else "$HOME/.local/bin/homerunner"
printf 'n\n' > "$SANDBOX/answers"
try bash -c '"$1" uninstall < "$2"' _ "$CMD" "$SANDBOX/answers"
assert_eq "uninstall: foreign link kept" /somewhere/else "$(readlink "$HOME/.local/bin/homerunner")"

# an answer that is not y or n is asked again
sandbox
printf 'maybe\ny\n' > "$SANDBOX/answers"
try bash -c '"$1" uninstall < "$2"' _ "$CMD" "$SANDBOX/answers"
assert_eq "uninstall: asked again, then removed the config" no "$([[ -e "$HOMERUNNER_CONFIG_DIR" ]] && echo yes || echo no)"

# a network that will not go
sandbox
out "$MANAGER" running
out inspect "acme/web"
printf '1\n' > "$STUB_DIR/docker.rm.status"
try "$CMD" down
assert_eq "down, network stays: status" 1 "$STATUS"
assert_not_contains "down, network stays: no false claim" "$OUT" "Nothing is left running."
assert_contains "down, network stays: says what remains" "$OUT$ERR" "The network homerunner is still there."

# --- one command at a time
sandbox
mkdir -p "$HOMERUNNER_DATA_DIR"
exec 8> "$HOMERUNNER_DATA_DIR/lock"
flock -n 8
for command in up down update uninstall; do
  try "$CMD" "$command"
  assert_eq "$command while locked: status" 1 "$STATUS"
  assert_eq "$command while locked: message" "Another homerunner command is running." "$ERR"
  assert_not_contains "$command while locked: nothing called" "$(log)" "docker compose"
done
out "$MANAGER" running
try "$CMD" status
assert_eq "status while locked: runs" 0 "$STATUS"
try "$CMD" logs
assert_eq "logs while locked: runs" 0 "$STATUS"
exec 8>&-

# Without flock there is no lock to take: the commands that change things say what is missing
for command in up down update uninstall; do
  sandbox
  PATH="$(path_without flock)" try "$CMD" "$command"
  assert_eq "$command without flock: status" 1 "$STATUS"
  assert_eq "$command without flock: message" "Install flock first." "$ERR"
  assert_not_contains "$command without flock: nothing called" "$(log)" "docker compose"
done

# --- the inhibitor is checked again after the watch
sandbox
printf '0\n' > "$STUB_DIR/systemctl.is-active.#1.status"
printf '3\n' > "$STUB_DIR/systemctl.is-active.#2.status"
steps "$MANAGER" "" running
out "$WORKERS" "homerunner-1 running"
try "$CMD" up
assert_eq "up, inhibitor dies during the watch: still up" 0 "$STATUS"
assert_eq "up, inhibitor dies during the watch: warned once" 1 "$(grep -c 'Could not block sleep.' <<< "$ERR")"
assert_eq "up, inhibitor dies during the watch: checked twice" 2 "$(lines 'is-active')"

# the watch deadline starts after compose up: a deadline set before it would have passed, one poll only. Set after,
# a 2 s watch polls 2 or 3 times (SECONDS ticks on the clock's second, so the exact count varies).
sandbox
steps "$MANAGER" "" running running running
out "$WORKERS" "homerunner-1 running"
printf '2\n' > "$STUB_DIR/docker.up.sleep"
HOMERUNNER_UP_WATCH_SECONDS=2 try "$CMD" up
assert_eq "up, slow compose up: the watch still polls" yes \
  "$( (($(lines "service=manager --format") >= 3)) && echo yes || echo no)"

# --- stopping the inhibitor that is not loaded
sandbox
out "$MANAGER" running
printf '5\n' > "$STUB_DIR/systemctl.stop.status"
try "$CMD" down
assert_eq "down, inhibitor not loaded: status" 0 "$STATUS"
assert_contains "down, inhibitor not loaded: done" "$OUT" "Down. Nothing is left running."

# --- Already down clears a stale drain mark and the inhibitor
sandbox
mkdir -p "$HOMERUNNER_DATA_DIR"
: > "$HOMERUNNER_DATA_DIR/draining"
try "$CMD" down
assert_eq "already down, stale mark: said so" "Already down." "$OUT"
assert_contains "already down, stale mark: inhibitor stopped" "$(log)" "systemctl --user stop homerunner-inhibit"
try "$CMD" status
assert_eq "already down, stale mark: status after" "The runners are down." "$(tail -n 1 <<< "$OUT")"
assert_not_contains "already down, stale mark: not stopping" "$OUT" "Stopping"

sandbox
printf '5\n' > "$STUB_DIR/systemctl.stop.status"
try "$CMD" down
assert_eq "already down, inhibitor not loaded: status" 0 "$STATUS"
assert_eq "already down, inhibitor not loaded: output" "Already down." "$OUT"

# --- Ctrl-C during the cleanup
sandbox
out "$MANAGER" running
printf '3\n' > "$STUB_DIR/docker.down.sleep"
try timeout 10 timeout --foreground --preserve-status -s INT 1 "$CMD" down
assert_eq "down Ctrl-C in cleanup: status" 130 "$STATUS"
assert_contains "down Ctrl-C in cleanup: message" "$OUT" "Interrupted while cleaning up. Run homerunner down again."
assert_not_contains "down Ctrl-C in cleanup: no false claim" "$OUT" "Down. Nothing is left running."
assert_eq "down Ctrl-C in cleanup: drain stays marked" yes "$(mark)"

# --- the lock comes after the arguments and the configuration
new_sandbox
try "$CMD" up
assert_eq "up before install: no data directory" no "$([[ -e "$HOMERUNNER_DATA_DIR" ]] && echo yes || echo no)"
new_sandbox
make_config
try "$CMD" down --bogus
assert_eq "down --bogus: status" 2 "$STATUS"
assert_eq "down --bogus: no data directory" no "$([[ -e "$HOMERUNNER_DATA_DIR" ]] && echo yes || echo no)"
try "$CMD" up now
assert_eq "up now: no data directory" no "$([[ -e "$HOMERUNNER_DATA_DIR" ]] && echo yes || echo no)"

# uninstall keeps its lock through the prompts
sandbox
mkdir -p "$HOMERUNNER_DATA_DIR"
printf 'n\nn\n' > "$SANDBOX/answers"
try bash -c '"$1" uninstall < "$2"' _ "$CMD" "$SANDBOX/answers"
assert_eq "uninstall: data directory gone at the end" no "$([[ -e "$HOMERUNNER_DATA_DIR" ]] && echo yes || echo no)"
sandbox
mkdir -p "$HOMERUNNER_DATA_DIR"
mkfifo "$SANDBOX/fifo"
( "$CMD" uninstall < "$SANDBOX/fifo" > "$SANDBOX/fifo.out" 2>&1 & echo $! > "$SANDBOX/fifo.pid" )
exec 7> "$SANDBOX/fifo"
for _ in $(seq 100); do grep -q "Remove the configuration" "$SANDBOX/fifo.out" 2> /dev/null && break; sleep 0.1; done
exec 8> "$HOMERUNNER_DATA_DIR/lock"
LOCKED_DURING_PROMPT=$(flock -n 8 && echo no || echo yes)
exec 8>&-
printf 'n\n' >&7
exec 7>&-
assert_eq "uninstall: still holds the lock while it asks" yes "$LOCKED_DURING_PROMPT"
for _ in $(seq 100); do kill -0 "$(cat "$SANDBOX/fifo.pid")" 2> /dev/null || break; sleep 0.1; done

# --- status lists what is still there; the manager during a recreate
sandbox
out "$DASHBOARD" running
try "$CMD" status
assert_not_contains "status, dashboard left: not down" "$OUT" "The runners are down."
assert_line "status, dashboard left: manager" "$OUT" "Manager: absent"
assert_line "status, dashboard left: dashboard" "$OUT" "Dashboard: running"

sandbox
out "$MANAGER" $'exited\nrunning'
try "$CMD" status
assert_line "status, two manager containers: running wins" "$OUT" "Manager: running"

# --- usage
new_sandbox
for args in "" "frobnicate" "down --bogus" "up now"; do
  # shellcheck disable=SC2086
  run "$CMD" $args
  assert_eq "usage [$args]: status" 2 "$STATUS"
  assert_contains "usage [$args]: text" "$ERR" "Usage: homerunner up | down [--force] | status | logs | update | uninstall"
done
assert_not_contains "usage: no docker call" "$(log)" "docker"

exit "$FAILED"
