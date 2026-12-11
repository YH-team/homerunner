#!/usr/bin/env bash
# Tests ./install end to end with stubs: answers on stdin, nothing real touched.
set -uo pipefail
. "$(dirname "$0")/helpers.sh"

TOKEN="good-SECRET123"
IMAGE=ghcr.io/actions/actions-runner:latest
PUBLIC='{"private":false,"visibility":"public"}'
# The answers for a repository with every default: target, token, runners, CPUs, memory.
REPOSITORY="acme/web\n$TOKEN\n\n\n\n"

# install <stdin text>: runs ./install with the answers, then checks that nothing leaked (safe, tests/helpers.sh).
INSTALLS=0
install() {
  INSTALLS=$((INSTALLS + 1))
  run bash -c 'printf "%b" "$1" | timeout 30 "$2/install"' _ "$1" "$REPO"
  safe "install $INSTALLS"
  # No temporary file is left behind that could hold the token.
  assert_eq "install $INSTALLS: TMPDIR left empty" "" "$(files_in "$TMPDIR")"
}
config_value() { grep "^$1=" "$HOMERUNNER_CONFIG_FILE" | cut -d= -f2-; }
saved() { [[ -e "$HOMERUNNER_CONFIG_FILE" ]] && echo yes || echo no; }
log() { cat "$STUB_LOG"; }
# asked <url>: how many times curl was called for this address.
asked() { awk -v url="$1" '$NF == url { n++ } END { print n + 0 }' "$STUB_LOG"; }
# github <kind> <code> [body]: how GitHub answers that kind of request (tests/stubs/curl).
github() {
  echo "$2" > "$STUB_DIR/curl.$1.code"
  if [[ -n "${3:-}" ]]; then echo "$3" > "$STUB_DIR/curl.$1.body"; fi
}

# A private repository, every default; no slice question (the cgroup driver is not systemd)
new_sandbox
install "$REPOSITORY"
assert_eq "repository: status" 0 "$STATUS"
assert_eq "repository: target" acme/web "$(config_value HOMERUNNER_TARGET)"
assert_eq "repository: token stored" "$TOKEN" "$(config_value HOMERUNNER_TOKEN)"
assert_eq "repository: slots" 1 "$(config_value HOMERUNNER_SLOTS)"
assert_eq "repository: cpus" 4 "$(config_value HOMERUNNER_CPUS)"
assert_eq "repository: memory" 7 "$(config_value HOMERUNNER_MEMORY_GIB)"
assert_eq "repository: labels" homerunner "$(config_value HOMERUNNER_LABELS)"
assert_eq "repository: group" Default "$(config_value HOMERUNNER_RUNNER_GROUP)"
assert_eq "repository: image" "$IMAGE" "$(config_value HOMERUNNER_IMAGE)"
assert_eq "repository: cgroup parent empty" "" "$(config_value HOMERUNNER_CGROUP_PARENT)"
assert_eq "repository: dashboard port" 4780 "$(config_value HOMERUNNER_DASHBOARD_PORT)"
assert_eq "repository: config mode" 600 "$(stat -c %a "$HOMERUNNER_CONFIG_FILE")"
assert_contains "repository: token page" "$OUT" "https://github.com/settings/personal-access-tokens/new"
assert_contains "repository: resource owner" "$OUT" "Resource owner: acme"
assert_contains "repository: permission" "$OUT" "Administration: read and write"
assert_not_contains "repository: no organization permission" "$OUT" "Self-hosted runners"
assert_not_contains "repository: no runner group question" "$ERR" "Runner group"
assert_not_contains "repository: private, no warning" "$OUT" "can run code on this PC"
assert_eq "repository: visibility read" 1 "$(asked https://api.github.com/repos/acme/web)"
assert_eq "repository: runners read" 1 "$(asked 'https://api.github.com/repos/acme/web/actions/runners?per_page=1')"
# Write access, proved by asking for a registration token (it registers no runner); its body is never kept
assert_eq "repository: write access checked" 1 "$(asked https://api.github.com/repos/acme/web/actions/runners/registration-token)"
assert_contains "repository: write access checked with a POST" "$(log)" " -X POST "
assert_line "repository: the registration token went to /dev/null" "$(log)" "curl: registration body to /dev/null"
assert_not_contains "repository: the registration token is nowhere" "$OUT$ERR$(cat "$HOMERUNNER_CONFIG_FILE")" "REGISTRATION-SECRET"
assert_contains "curl: ~/.curlrc ignored, token on stdin" "$(log)" "curl -q -sS --connect-timeout 10 --max-time 30 --config - "
assert_contains "curl: user agent" "$(log)" " -A homerunner "
assert_contains "repository: image pulled" "$(log)" "docker pull --quiet $IMAGE"
assert_line "repository: pull said" "$OUT" "Pulling the runner image $IMAGE. This can take a few minutes."
assert_eq "repository: link" "$REPO/bin/homerunner" "$(readlink "$HOME/.local/bin/homerunner")"
assert_not_contains "repository: no sudo" "$(log)" "sudo "
assert_contains "repository: hard limits message" "$OUT" "Runners keep their own hard limits, without low priority."
assert_not_contains "repository: no slice question" "$OUT$ERR" "low priority? "
assert_line "repository: PATH warning" "$OUT" "Add $HOME/.local/bin to your PATH to run homerunner."
assert_line "repository: last line" "$(tail -n 1 <<< "$OUT")" "Installed. Start the runners with: homerunner up"
FIRST_CONFIG="$(cat "$HOMERUNNER_CONFIG_FILE")"

# A rerun keeps every value on Enter; the stored token is not shown, and is the one GitHub is asked with
: > "$STUB_LOG"
printf '%s' "$TOKEN" > "$STUB_DIR/curl.token"
install "\n\n\n\n\n"
assert_eq "rerun: status" 0 "$STATUS"
assert_eq "rerun: config unchanged" "$FIRST_CONFIG" "$(cat "$HOMERUNNER_CONFIG_FILE")"
assert_contains "rerun: target offered" "$ERR" "GitHub repository (owner/repo) or organization [acme/web]: "
assert_contains "rerun: token kept on Enter, hidden" "$ERR" "GitHub token (Enter keeps the stored one): "
assert_eq "rerun: GitHub asked with the stored token" 1 "$(asked 'https://api.github.com/repos/acme/web/actions/runners?per_page=1')"

# ~/.local/bin on PATH: no warning
PATH="$HOME/.local/bin:$PATH" install "\n\n\n\n\n"
assert_not_contains "PATH ok: no warning" "$OUT" "to your PATH"

# Labels and image are not asked: a rerun keeps the ones in the file, labels cleaned
sed -i -e 's/^HOMERUNNER_LABELS=.*/HOMERUNNER_LABELS= gpu, fast/' -e 's|^HOMERUNNER_IMAGE=.*|HOMERUNNER_IMAGE=example.invalid/runner:1|' "$HOMERUNNER_CONFIG_FILE"
install "\n\n\n\n\n"
assert_eq "labels and image kept: status" 0 "$STATUS"
assert_eq "labels and image kept: labels" gpu,fast "$(config_value HOMERUNNER_LABELS)"
assert_eq "labels and image kept: image" example.invalid/runner:1 "$(config_value HOMERUNNER_IMAGE)"
assert_contains "labels and image kept: that image pulled" "$(log)" "docker pull --quiet example.invalid/runner:1"
assert_eq "labels and image kept: neither asked" 0 "$(grep -ci -e label -e image <<< "$ERR")"

# A label in the file the manager would refuse: named, before any question, and the file is left as it is
sed -i 's/^HOMERUNNER_LABELS=.*/HOMERUNNER_LABELS=gpu,a;b/' "$HOMERUNNER_CONFIG_FILE"
BEFORE="$(cat "$HOMERUNNER_CONFIG_FILE")"
install "\n\n\n\n\n"
assert_eq "bad label: status" 1 "$STATUS"
assert_contains "bad label: named" "$ERR" '"a;b"'
assert_contains "bad label: where to fix it" "$ERR" "Fix HOMERUNNER_LABELS in $HOMERUNNER_CONFIG_FILE, then run ./install again."
assert_not_contains "bad label: nothing asked" "$ERR" "GitHub repository"
assert_eq "bad label: config unchanged" "$BEFORE" "$(cat "$HOMERUNNER_CONFIG_FILE")"

# An organization: its permission, the runner group question, and the public-repository warning without a question
new_sandbox
install "acme\n$TOKEN\n\n\n\n\n"
assert_eq "organization: status" 0 "$STATUS"
assert_eq "organization: target" acme "$(config_value HOMERUNNER_TARGET)"
assert_contains "organization: permission" "$OUT" "Self-hosted runners: read and write"
assert_not_contains "organization: no repository permission" "$OUT" "Administration"
assert_contains "organization: groups listed" "$OUT" "Runner groups: Default Other"
assert_contains "organization: group question" "$ERR" "Runner group [Default]: "
assert_eq "organization: group" Default "$(config_value HOMERUNNER_RUNNER_GROUP)"
assert_contains "organization: warning" "$OUT" "can run code on this PC"
assert_contains "organization: the option" "$OUT" "Require approval for all external contributors"
assert_contains "organization: warning's setting" "$OUT" "https://github.com/organizations/acme/settings/actions"
assert_not_contains "organization: no yes question" "$ERR" "Type yes"
assert_contains "organization: groups read" "$(log)" "https://api.github.com/orgs/acme/actions/runner-groups?per_page=100"
assert_eq "organization: write access checked" 1 "$(asked https://api.github.com/orgs/acme/actions/runners/registration-token)"
assert_line "organization: the registration token went to /dev/null" "$(log)" "curl: registration body to /dev/null"
assert_not_contains "organization: no repository read" "$(log)" "/repos/"
install "\n\nOther\n\n\n\n"
install "\n\n\n\n\n\n"
assert_eq "organization rerun: status" 0 "$STATUS"
assert_contains "organization rerun: stored group offered" "$ERR" "Runner group [Other]: "
assert_eq "organization rerun: group kept" Other "$(config_value HOMERUNNER_RUNNER_GROUP)"

# A target given as the repository's address, after one that is not a target
new_sandbox
install "acme/web/issues\nhttps://github.com/Acme/Web.git\n$TOKEN\n\n\n\n"
assert_eq "address: status" 0 "$STATUS"
assert_eq "address: refusal said once" 1 "$(grep -c "Use owner/repo for a repository" <<< "$OUT")"
assert_eq "address: reduced to owner/repo" acme/web "$(config_value HOMERUNNER_TARGET)"

# GitHub refuses: a message for each reason, and nothing saved
for refusal in "repo 401 token was refused" "runners 403 lacks the permission" "repo 404 not found or not visible"; do
  read -r kind code phrase <<< "$refusal"
  new_sandbox
  github "$kind" "$code"
  install "$REPOSITORY"
  assert_eq "HTTP $code: status" 1 "$STATUS"
  assert_contains "HTTP $code: message" "$ERR" "$phrase"
  assert_eq "HTTP $code: nothing saved" no "$(saved)"
  assert_not_contains "HTTP $code: no pull" "$(log)" "docker pull"
  if [[ "$code" == 403 ]]; then
    assert_contains "HTTP 403, repository: names the permission" "$ERR" "lacks the permission Administration: read and write"
    assert_contains "HTTP 403, repository: names the other causes" "$ERR" "or its repository access or SSO authorization does not cover the target"
  fi
done
new_sandbox
github groups 403
install "acme\n$TOKEN\n\n\n\n\n"
assert_eq "HTTP 403, organization: status" 1 "$STATUS"
assert_contains "HTTP 403, organization: names the permission" "$ERR" "lacks the permission Self-hosted runners: read and write"

# A read-only token reads the target but may not register runners: refused at install, not at the first up
for target in acme/web acme; do
  new_sandbox
  github registration 403
  if [[ "$target" == */* ]]; then install "$REPOSITORY"; else install "acme\n$TOKEN\n\n\n\n\n"; fi
  assert_eq "read-only token, $target: status" 1 "$STATUS"
  assert_contains "read-only token, $target: says read and write" "$ERR" "(it needs read and write, not read-only)"
  assert_eq "read-only token, $target: nothing saved" no "$(saved)"
  assert_not_contains "read-only token, $target: no pull" "$(log)" "docker pull"
  assert_line "read-only token, $target: the registration answer went to /dev/null" "$(log)" "curl: registration body to /dev/null"
done
assert_contains "read-only token: names the permission" "$ERR" \
  "The token lacks the permission Self-hosted runners: read and write on acme (it needs read and write, not read-only), or its repository access or SSO authorization does not cover the target (HTTP 403)."
# Any other answer to the probe is not taken as write access
new_sandbox
github registration 200
install "$REPOSITORY"
assert_eq "write probe answered 200: status" 1 "$STATUS"
assert_contains "write probe answered 200: message" "$ERR" "GitHub gave an unexpected answer."
assert_eq "write probe answered 200: nothing saved" no "$(saved)"
new_sandbox
github repo 500
install "$REPOSITORY"
assert_eq "HTTP 500: status" 1 "$STATUS"
assert_contains "HTTP 500: message" "$ERR" "GitHub gave an unexpected answer."
assert_eq "HTTP 500: nothing saved" no "$(saved)"
new_sandbox
: > "$STUB_DIR/curl.repo.body"
install "$REPOSITORY"
assert_eq "empty answer: status" 1 "$STATUS"
assert_contains "empty answer: message" "$ERR" "GitHub gave an unexpected answer."

# A public repository: a warning, and only "yes" goes on
new_sandbox
github repo 200 "$PUBLIC"
install "acme/web\n$TOKEN\ny\n\n\n\n"
assert_eq "public, not yes: status" 1 "$STATUS"
assert_contains "public, not yes: warning" "$OUT" "acme/web is public"
assert_contains "public, not yes: what it means" "$OUT" "can run code on this PC"
assert_contains "public, not yes: the option" "$OUT" "Require approval for all external contributors"
assert_contains "public, not yes: default not enough" "$OUT" "first-time contributors only, is not enough"
assert_contains "public, not yes: the setting" "$OUT" "https://github.com/acme/web/settings/actions"
assert_contains "public, not yes: asked" "$ERR" "Type yes"
assert_contains "public, not yes: message" "$ERR" "Stopped. Nothing was saved."
assert_eq "public, not yes: nothing saved" no "$(saved)"
install "acme/web\n$TOKEN\nyes\n\n\n\n"
assert_eq "public, yes: status" 0 "$STATUS"
assert_eq "public, yes: saved" acme/web "$(config_value HOMERUNNER_TARGET)"
# A repository GitHub does not say is private gets the warning too
new_sandbox
github repo 200 '{"full_name":"acme/web"}'
install "acme/web\n$TOKEN\n\n"
assert_eq "visibility unknown: status" 1 "$STATUS"
assert_contains "visibility unknown: warning" "$OUT" "acme/web is public"

# A rerun while a worker exists is refused, whatever it would change; the configuration stays as it is
for change in target labels image; do
  new_sandbox
  install "$REPOSITORY"
  echo "homerunner-1 running" > "$STUB_DIR/docker.$WORKERS.out"
  answers="\n\n\n\n\n"
  case "$change" in
    target) answers="acme/other\n\n\n\n\n" ;;
    labels) sed -i 's/^HOMERUNNER_LABELS=.*/HOMERUNNER_LABELS=gpu/' "$HOMERUNNER_CONFIG_FILE" ;;
    image) sed -i 's|^HOMERUNNER_IMAGE=.*|HOMERUNNER_IMAGE=example.invalid/runner:1|' "$HOMERUNNER_CONFIG_FILE" ;;
  esac
  BEFORE="$(cat "$HOMERUNNER_CONFIG_FILE")"
  : > "$STUB_LOG"
  install "$answers"
  assert_eq "worker left, new $change: status" 1 "$STATUS"
  assert_contains "worker left, new $change: message" "$ERR" "homerunner down"
  assert_eq "worker left, new $change: config unchanged" "$BEFORE" "$(cat "$HOMERUNNER_CONFIG_FILE")"
  assert_not_contains "worker left, new $change: GitHub not asked" "$(log)" "curl "
  assert_contains "worker left, new $change: any target's workers count" "$(log)" "docker ps -a --filter $POOL --format"
done

# The image cannot be pulled
new_sandbox
echo 1 > "$STUB_DIR/docker.pull.status"
install "$REPOSITORY"
assert_eq "pull fails: status" 1 "$STATUS"
assert_contains "pull fails: names the image" "$ERR" "Could not pull the runner image $IMAGE."

# Slice accepted
new_sandbox
echo systemd > "$STUB_DIR/docker.info.out"
install "acme/web\n$TOKEN\n2\n\n\ny\n"
assert_eq "slice y: status" 0 "$STATUS"
assert_contains "slice y: write" "$(log)" "sudo tee $HOMERUNNER_SLICE_FILE"
assert_contains "slice y: daemon-reload" "$(log)" "sudo systemctl daemon-reload"
slice="$(cat "$STUB_DIR/sudo.tee.stdin")"
for line in "Description=homerunner, low priority" CPUWeight=20 IOWeight=20 CPUQuota=800% MemoryMax=14G; do
  assert_line "slice y: $line" "$slice" "$line"
done
assert_eq "slice y: cgroup parent" homerunner.slice "$(config_value HOMERUNNER_CGROUP_PARENT)"

# Slice write refused by sudo: carries on without it
new_sandbox
echo systemd > "$STUB_DIR/docker.info.out"
echo 1 > "$STUB_DIR/sudo.status"
install "$REPOSITORY""y\n"
assert_eq "slice sudo refused: status" 0 "$STATUS"
assert_line "slice sudo refused: message" "$OUT" "Could not install the low-priority group. Runners keep their own hard limits, without low priority."
assert_eq "slice sudo refused: cgroup parent empty" "" "$(config_value HOMERUNNER_CGROUP_PARENT)"
assert_contains "slice sudo refused: install finished" "$OUT" "Installed."

# Slice: only daemon-reload refused
new_sandbox
echo systemd > "$STUB_DIR/docker.info.out"
echo 1 > "$STUB_DIR/sudo.systemctl.status"
install "$REPOSITORY""y\n"
assert_eq "slice reload refused: status" 0 "$STATUS"
assert_line "slice reload refused: message" "$OUT" "Could not install the low-priority group. Runners keep their own hard limits, without low priority."
assert_eq "slice reload refused: cgroup parent empty" "" "$(config_value HOMERUNNER_CGROUP_PARENT)"

# Slice declined
new_sandbox
echo systemd > "$STUB_DIR/docker.info.out"
install "$REPOSITORY""n\n"
assert_eq "slice n: status" 0 "$STATUS"
assert_not_contains "slice n: no sudo" "$(log)" "sudo "
assert_eq "slice n: cgroup parent empty" "" "$(config_value HOMERUNNER_CGROUP_PARENT)"
assert_contains "slice n: message" "$OUT" "Runners keep their own hard limits, without low priority."

# cgroupfs: the question is not asked
new_sandbox
echo cgroupfs > "$STUB_DIR/docker.info.out"
install "$REPOSITORY"
assert_eq "cgroupfs: status" 0 "$STATUS"
assert_not_contains "cgroupfs: not asked" "$OUT$ERR" "low priority? "
assert_not_contains "cgroupfs: no sudo" "$(log)" "sudo "

# Sizing refused, asked again
new_sandbox
install "acme/web\n$TOKEN\n5\n4\n7\n2\n4\n7\n"
assert_eq "sizing: status" 0 "$STATUS"
assert_contains "sizing: reason" "$OUT" "5 runners with 4 CPUs each need 20 CPUs; this PC has 16."
assert_eq "sizing: second answer stored" 2 "$(config_value HOMERUNNER_SLOTS)"

# Sizing is re-asked with the last accepted values, not the refused ones
new_sandbox
install "acme/web\n$TOKEN\n5\n4\n7\n\n\n\n"
assert_eq "sizing default after refusal: status" 0 "$STATUS"
assert_eq "sizing default after refusal: slots" 1 "$(config_value HOMERUNNER_SLOTS)"

# Leading zeros are refused
new_sandbox
install "acme/web\n$TOKEN\n2\n4\n010\n2\n4\n7\n"
assert_line "leading zero: refused" "$OUT" "Use whole numbers from 1 up."
assert_eq "leading zero: stored memory" 7 "$(config_value HOMERUNNER_MEMORY_GIB)"

# Unknown runner group
new_sandbox
install "acme\n$TOKEN\nNope\nOther\n\n\n\n"
assert_line "group: refused" "$OUT" "No runner group has that name."
assert_eq "group: second answer stored" Other "$(config_value HOMERUNNER_RUNNER_GROUP)"

# A listed group whose name the configuration file cannot hold (tests/test_config.sh covers each character)
new_sandbox
install "acme\n$TOKEN\n\"Ops\nOther\n\n\n\n"
assert_eq "group with a quote: status" 0 "$STATUS"
assert_line "group with a quote: refused" "$OUT" "This runner group's name cannot be used here."
assert_eq "group with a quote: second answer stored" Other "$(config_value HOMERUNNER_RUNNER_GROUP)"

# The runners are up (a manager, or only a worker left from a reboot): install stops before any prompt
for what in manager worker; do
  new_sandbox
  if [[ "$what" == manager ]]; then
    echo running > "$STUB_DIR/docker.$MANAGER.out"
  else
    echo "homerunner-1 exited" > "$STUB_DIR/docker.$WORKERS.out"
  fi
  install "$REPOSITORY"
  assert_eq "up, $what: status" 1 "$STATUS"
  assert_eq "up, $what: message" "The runners are up. Run homerunner down first." "$ERR"
  assert_eq "up, $what: no prompt" "" "$OUT"
  assert_not_contains "up, $what: GitHub not asked" "$(log)" "curl "
done

# One command at a time: install takes the commands' lock
new_sandbox
mkdir -p "$HOMERUNNER_DATA_DIR"
exec 8> "$HOMERUNNER_DATA_DIR/lock"
flock -n 8
install "$REPOSITORY"
exec 8>&-
assert_eq "locked: status" 1 "$STATUS"
assert_eq "locked: message" "Another homerunner command is running." "$ERR"
assert_not_contains "locked: GitHub not asked" "$(log)" "curl "

# Without flock there is no lock to take: install says what is missing
new_sandbox
PATH="$(path_without flock)" install "$REPOSITORY"
assert_eq "no flock: status" 1 "$STATUS"
assert_eq "no flock: message" "Install flock first." "$ERR"
assert_not_contains "no flock: GitHub not asked" "$(log)" "curl "

# A drain that cannot finish (down said GitHub refused the token): install only replaces the token and the group
new_sandbox
echo systemd > "$STUB_DIR/docker.info.out"
install "acme\n$TOKEN\n\n3\n4\n7\ny\n"
: > "$HOMERUNNER_DATA_DIR/draining"
echo running > "$STUB_DIR/docker.$MANAGER.out"
: > "$STUB_LOG"
install "new-SECRET456\nOther\n"
assert_eq "drain: status" 0 "$STATUS"
assert_line "drain: what changes" "$OUT" "The runners are stopping: only the token and the runner group change now."
assert_eq "drain: new token stored" new-SECRET456 "$(config_value HOMERUNNER_TOKEN)"
assert_eq "drain: group stored" Other "$(config_value HOMERUNNER_RUNNER_GROUP)"
assert_eq "drain: target kept" acme "$(config_value HOMERUNNER_TARGET)"
assert_eq "drain: runners kept" 3 "$(config_value HOMERUNNER_SLOTS)"
assert_eq "drain: slice kept" homerunner.slice "$(config_value HOMERUNNER_CGROUP_PARENT)"
assert_not_contains "drain: target not asked" "$ERR" "GitHub repository"
assert_not_contains "drain: slice not rewritten" "$(log)" "sudo "
assert_not_contains "drain: no pull" "$(log)" "docker pull"
assert_line "drain: next step" "$OUT" "Saved. Run homerunner down to finish stopping the runners."

# A drain, but the stored settings cannot be read: install stops rather than save empty ones
sed -i '/^HOMERUNNER_SLOTS=/d' "$HOMERUNNER_CONFIG_FILE"
: > "$STUB_LOG"
install "new-SECRET456\nOther\n"
assert_eq "drain, unreadable settings: status" 1 "$STATUS"
assert_eq "drain, unreadable settings: message" "The stored settings cannot be read ($HOMERUNNER_CONFIG_FILE): it must be mode 600 and hold every setting. Restore it, then run ./install again." "$ERR"
assert_not_contains "drain, unreadable settings: nothing asked" "$(log)" "curl "
assert_eq "drain, unreadable settings: file left as it was" 0 "$(grep -c '^HOMERUNNER_SLOTS=' "$HOMERUNNER_CONFIG_FILE")"

# A drain for a repository: only the token
new_sandbox
install "$REPOSITORY"
: > "$HOMERUNNER_DATA_DIR/draining"
echo "homerunner-1 running" > "$STUB_DIR/docker.$WORKERS.out"
install "new-SECRET456\n"
assert_eq "drain, repository: status" 0 "$STATUS"
assert_line "drain, repository: what changes" "$OUT" "The runners are stopping: only the token changes now."
assert_eq "drain, repository: new token stored" new-SECRET456 "$(config_value HOMERUNNER_TOKEN)"
assert_not_contains "drain, repository: no group question" "$ERR" "Runner group"

# GitHub unreachable, then reachable
new_sandbox
install "acme/web\noffline\n$TOKEN\n\n\n\n"
assert_eq "offline: status" 0 "$STATUS"
assert_line "offline: message" "$OUT" "Could not reach GitHub."
assert_eq "offline: target kept" acme/web "$(config_value HOMERUNNER_TARGET)"

# An empty token is asked again, without asking GitHub
new_sandbox
install "acme/web\n\n$TOKEN\n\n\n\n"
assert_eq "empty token: status" 0 "$STATUS"
assert_eq "empty token: asked again" 2 "$(grep -o 'GitHub token: ' <<< "$ERR" | wc -l)"
assert_eq "empty token: GitHub asked once" 1 "$(asked https://api.github.com/repos/acme/web)"

# Compose plugin missing
new_sandbox
echo 1 > "$STUB_DIR/docker.version.status"
install "$REPOSITORY"
assert_eq "no compose: status" 1 "$STATUS"
assert_line "no compose: message" "$ERR" "Install the Docker Compose plugin first."

# cgroup v2 is needed for the caps: without it install stops before any question
new_sandbox
HOMERUNNER_CGROUP_CONTROLLERS="$SANDBOX/no-such-file" install "$REPOSITORY"
assert_eq "cgroup v1: status" 1 "$STATUS"
assert_eq "cgroup v1: message" "homerunner needs cgroup v2 to cap the runners, and this PC does not use it. Switch to cgroup v2 (the default on current Linux distributions), then run ./install again." "$ERR"
assert_eq "cgroup v1: nothing asked" "" "$OUT"
assert_not_contains "cgroup v1: GitHub not asked" "$(log)" "curl "

# Docker Engine 26 or newer (API 1.45, which the manager uses): an older or unreadable one stops install
for api in 1.44 1.9 "" "not a version"; do
  new_sandbox
  printf '%s\n' "$api" > "$STUB_DIR/docker.$API_VERSION.out"
  install "$REPOSITORY"
  assert_eq "Docker API [$api]: status" 1 "$STATUS"
  assert_eq "Docker API [$api]: message" "homerunner needs Docker Engine 26 or newer (Docker API 1.45). Update Docker, then run ./install again." "$ERR"
  assert_not_contains "Docker API [$api]: GitHub not asked" "$(log)" "curl "
done
assert_contains "Docker API: asked the server" "$(log)" "docker version --format $API_VERSION"
for api in 1.45 1.100 2.0; do
  new_sandbox
  printf '%s\n' "$api" > "$STUB_DIR/docker.$API_VERSION.out"
  install "$REPOSITORY"
  assert_eq "Docker API $api: accepted" 0 "$STATUS"
done

# Input ends: no loop, a message
new_sandbox
install ""
assert_eq "end of input at target: status" 1 "$STATUS"
assert_line "end of input at target: message" "$ERR" "No answer given."
new_sandbox
install "acme/web\n"
assert_eq "end of input at token: status" 1 "$STATUS"
assert_line "end of input at token: message" "$ERR" "No answer given."
new_sandbox
install "acme\n$TOKEN\n"
assert_eq "end of input at group: status" 1 "$STATUS"
assert_line "end of input at group: message" "$ERR" "No answer given."
new_sandbox
echo systemd > "$STUB_DIR/docker.info.out"
install "$REPOSITORY"
assert_eq "end of input at slice question: status" 1 "$STATUS"
assert_line "end of input at slice question: message" "$ERR" "No answer given."

# Unreachable GitHub does not forget the stored token
new_sandbox
install "$REPOSITORY"
install "\noffline\n\n\n\n\n"
assert_eq "stored token after unreachable: status" 0 "$STATUS"
assert_line "stored token after unreachable: message" "$OUT" "Could not reach GitHub."
assert_eq "stored token after unreachable: kept" "$TOKEN" "$(config_value HOMERUNNER_TOKEN)"

# A token exported by the caller is never inherited by a child (safe checks the stubs' environment), not even
# by the first ones, which find the checkout
new_sandbox
watch_for_token readlink dirname
HOMERUNNER_TOKEN=from-the-caller install "$REPOSITORY"
assert_eq "exported token: status" 0 "$STATUS"
assert_eq "exported token: the typed one is stored" "$TOKEN" "$(config_value HOMERUNNER_TOKEN)"

# A last answer without a newline counts
new_sandbox
install "acme/web\n$TOKEN\n\n\n6"
assert_eq "last answer without newline: status" 0 "$STATUS"
assert_eq "last answer without newline: stored" 6 "$(config_value HOMERUNNER_MEMORY_GIB)"
new_sandbox
install "acme\n$TOKEN"
assert_contains "token without newline: accepted" "$OUT" "Runner groups:"

# git missing
new_sandbox
PATH="$(path_without git)" install "$REPOSITORY"
assert_eq "no git: status" 1 "$STATUS"
assert_contains "no git: message" "$ERR" "Install git first."

exit "$FAILED"
