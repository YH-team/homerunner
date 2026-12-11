#!/usr/bin/env bash
# shellcheck disable=SC2016 # the code given to lib_run expands in the child shell, on purpose
# Tests lib/common.sh: target and labels, sizing checks, configuration file, docker check, compose wrapper.
set -uo pipefail
. "$(dirname "$0")/helpers.sh"

# A setting a developer exported does not reach the code under test
export HOMERUNNER_SLOTS=3 HOMERUNNER_TARGET=acme/from-the-shell
new_sandbox
assert_eq "new_sandbox: no exported setting kept" "" "${HOMERUNNER_SLOTS-}${HOMERUNNER_TARGET-}"

# normalized <function> <text> <expected status> <expected output>
normalized() {
  lib_run "$1 $(printf %q "$2")"
  assert_eq "$1 [$2]: status" "$3" "$STATUS"
  assert_eq "$1 [$2]: output" "$4" "$OUT"
}

# Targets: an organization, owner/repo, or the repository's address; what the manager refuses is refused here
normalized normalize_target Acme 0 acme
normalized normalize_target Acme/Web.App 0 acme/web.app
normalized normalize_target https://github.com/Acme/Web.git 0 acme/web
normalized normalize_target git@github.com:Acme/Web.git 0 acme/web
normalized normalize_target acme/web/ 0 acme/web
normalized normalize_target " acme/web " 0 acme/web
for bad in acme/web/issues "a b" "" -acme acme/.. "$(printf 'x%.0s' {1..40})" $'Kcme'; do
  normalized normalize_target "$bad" 1 ""
done

# Labels: cleaned as the manager cleans them
normalized normalize_labels " gpu, ,gpu,self-hosted" 0 gpu
normalized normalize_labels "" 0 homerunner
normalized normalize_labels "Linux,X64" 0 homerunner
normalized normalize_labels "GPU, fast_1,gpu" 0 GPU,fast_1
normalized normalize_labels "a b" 1 ""
assert_contains "normalize_labels [a b]: names the label" "$ERR" '"a b"'
normalized normalize_labels "$(printf 'l%s,' {1..11})" 1 ""
assert_eq "normalize_labels, eleven: message" "Use at most 10 labels." "$ERR"

# shellcheck disable=SC2153
sizing() { # name expected-status expected-message args...
  local name="$1" status="$2" message="$3"
  shift 3
  lib_run "check_sizing $*"
  assert_eq "$name: status" "$status" "$STATUS"
  assert_eq "$name: output" "$message" "$OUT$ERR"
}
sizing "sizing default" 0 "" 1 4 7 16 30
sizing "sizing too many runners" 1 "Choose 1 to 8 runners." 9 1 1 16 30
sizing "sizing zero runners" 1 "Choose 1 to 8 runners." 0 4 7 16 30
sizing "sizing too many CPUs" 1 "5 runners with 4 CPUs each need 20 CPUs; this PC has 16." 5 4 4 16 30
sizing "sizing too much memory" 1 "4 runners with 7 GiB each need 28 GiB; this PC allows 22 (75 % of 30)." 4 4 7 16 30
sizing "sizing not a number" 1 "Use whole numbers." 2 x 7 16 30
sizing "sizing leading zero, bad octal" 1 "Use whole numbers from 1 up." 2 08 7 16 30
sizing "sizing leading zero, octal ten" 1 "Use whole numbers from 1 up." 2 4 010 16 30
sizing "sizing leading zero on runners" 1 "Use whole numbers from 1 up." 02 4 7 16 30
sizing "sizing too many digits" 1 "Use whole numbers from 1 up." 2 4 1000000 16 30
sizing "sizing zero CPUs" 1 "Use whole numbers from 1 up." 2 0 7 16 30
sizing "sizing zero GiB" 1 "Use whole numbers from 1 up." 2 4 0 16 30
sizing "sizing text runners" 1 "Use whole numbers." x 4 7 16 30
sizing "sizing negative" 1 "Use whole numbers." 2 -4 7 16 30

# Runner group names the configuration file can hold (Compose reads quotes, backslashes and $ in it, cuts an
# unquoted value at " #"; a newline ends a line)
for name in Default "My group" ops-2_x.y; do
  lib_run "usable_group_name $(printf %q "$name")"
  assert_eq "group name [$name]: usable" 0 "$STATUS"
done
for name in '"Ops' "it's" 'a`b' 'a\b' 'co$t' 'Team #2' $'two\nlines'; do
  lib_run "usable_group_name $(printf %q "$name")"
  assert_eq "group name [${name//$'\n'/\\n}]: refused" 1 "$STATUS"
done

# Round trip with the ten settings
SETTINGS="HOMERUNNER_TARGET HOMERUNNER_TOKEN HOMERUNNER_SLOTS HOMERUNNER_CPUS HOMERUNNER_MEMORY_GIB HOMERUNNER_LABELS HOMERUNNER_RUNNER_GROUP HOMERUNNER_IMAGE HOMERUNNER_CGROUP_PARENT HOMERUNNER_DASHBOARD_PORT"
export HOMERUNNER_TARGET=acme/web HOMERUNNER_TOKEN=tok-SECRET123 HOMERUNNER_SLOTS=3 HOMERUNNER_CPUS=2 \
  HOMERUNNER_MEMORY_GIB=5 HOMERUNNER_LABELS=gpu,fast HOMERUNNER_RUNNER_GROUP="My group" \
  HOMERUNNER_IMAGE=example.invalid/runner:1 HOMERUNNER_CGROUP_PARENT=homerunner.slice HOMERUNNER_DASHBOARD_PORT=4999
lib_run 'save_config'
assert_eq "save_config: status" 0 "$STATUS"
assert_eq "save_config: file mode" 600 "$(stat -c %a "$HOMERUNNER_CONFIG_FILE")"
assert_eq "save_config: directory mode" 700 "$(stat -c %a "$HOMERUNNER_CONFIG_DIR")"
assert_eq "save_config: the ten settings, in order" "$SETTINGS" "$(cut -d= -f1 "$HOMERUNNER_CONFIG_FILE" | tr '\n' ' ' | sed 's/ $//')"
# shellcheck disable=SC2086 # the names, one by one
unset $SETTINGS
lib_run "load_config; env | grep -E '^(${SETTINGS// /|})=' | sort"
assert_eq "load_config: round trip" "HOMERUNNER_CGROUP_PARENT=homerunner.slice
HOMERUNNER_CPUS=2
HOMERUNNER_DASHBOARD_PORT=4999
HOMERUNNER_IMAGE=example.invalid/runner:1
HOMERUNNER_LABELS=gpu,fast
HOMERUNNER_MEMORY_GIB=5
HOMERUNNER_RUNNER_GROUP=My group
HOMERUNNER_SLOTS=3
HOMERUNNER_TARGET=acme/web" "$OUT"
# The token is a shell variable, not part of the environment any child inherits
lib_run 'load_config; [[ "$HOMERUNNER_TOKEN" == tok-SECRET123 ]] && echo readable; env'
assert_line "load_config: token readable in the shell" "$OUT" readable
safe "load_config: env of a child"
HOMERUNNER_TOKEN=tok-old lib_run 'load_config; env'
assert_not_contains "load_config: an exported token is taken out of the environment" "$OUT" "HOMERUNNER_TOKEN="
safe "load_config: env of a child, token exported before"

# An empty HOMERUNNER_CGROUP_PARENT survives
lib_run 'HOMERUNNER_CGROUP_PARENT=; save_config; load_config; echo "[$HOMERUNNER_CGROUP_PARENT]"'
assert_eq "load_config: empty cgroup parent" "[]" "$OUT"

lib_run 'save_config; chmod 644 "$HOMERUNNER_CONFIG_FILE"; load_config'
assert_eq "load_config: mode 644 status" 1 "$STATUS"
assert_eq "load_config: mode 644 message" "Run ./install first." "$ERR"

new_sandbox
lib_run 'load_config'
assert_eq "load_config: no file status" 1 "$STATUS"
assert_eq "load_config: no file message" "Run ./install first." "$ERR"

lib_run 'save_config; grep -v "^HOMERUNNER_RUNNER_GROUP=" "$HOMERUNNER_CONFIG_FILE" > "$HOMERUNNER_CONFIG_FILE.new"; mv "$HOMERUNNER_CONFIG_FILE.new" "$HOMERUNNER_CONFIG_FILE"; chmod 600 "$HOMERUNNER_CONFIG_FILE"; load_config'
assert_eq "load_config: missing key status" 1 "$STATUS"
assert_eq "load_config: missing key message" "Run ./install first." "$ERR"

# Docker
new_sandbox
echo 1 > "$STUB_DIR/docker.status"
lib_run 'require_docker'
assert_eq "require_docker: status" 1 "$STATUS"
assert_eq "require_docker: message" "Docker is not running, or you cannot use it. Start Docker and check that you are in the docker group." "$ERR"
assert_eq "require_docker: nothing on stdout" "" "$OUT"
rm "$STUB_DIR/docker.status"
lib_run 'require_docker'
assert_eq "require_docker: running" 0 "$STATUS"

# GitHub calls: the token reaches curl on stdin, quotes and backslashes escaped for curl's --config syntax
new_sandbox
printf '%s' 'tok"SECRET\x' > "$STUB_DIR/curl.token"
lib_run 'HOMERUNNER_TOKEN='\''tok"SECRET\x'\''; github_check acme/web'
assert_eq "github_check: escaped token accepted" 0 "$STATUS"
assert_eq "github_check: private repository" private "$OUT"
safe "github_check"
lib_run 'HOMERUNNER_TOKEN=tok-SECRET-other; github_check acme/web'
assert_eq "github_check: another token refused" 3 "$STATUS"

# compose wrapper
LIB_UNSET=HOMERUNNER_REPO_DIR lib_run 'compose up -d'
unset LIB_UNSET
assert_contains "compose: HOMERUNNER_REPO_DIR exported to the call" "$(cat "$STUB_LOG")" "docker: HOMERUNNER_REPO_DIR=$REPO"
assert_contains "compose: arguments" "$(cat "$STUB_LOG")" "docker compose -p homerunner --env-file $HOMERUNNER_CONFIG_FILE -f $REPO/compose.yml up -d"

# The slice file's own path when no test points it elsewhere (only the name is read, the file is never touched)
LIB_UNSET=HOMERUNNER_SLICE_FILE lib_run 'echo "$SLICE_FILE"'
unset LIB_UNSET
assert_eq "slice file: default path" /etc/systemd/system/homerunner.slice "$OUT"

# The checkout is found through a symlink to a file in lib/ (bin/homerunner is linked the same way)
mkdir "$SANDBOX/link"
ln -s "$REPO/lib/common.sh" "$SANDBOX/link/common.sh"
run env -u HOMERUNNER_REPO_DIR bash -c '. "$1"; echo "$HOMERUNNER_REPO_DIR"' _ "$SANDBOX/link/common.sh"
assert_eq "HOMERUNNER_REPO_DIR resolved through a symlink" "$REPO" "$OUT"

exit "$FAILED"
