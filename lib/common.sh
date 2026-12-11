#!/usr/bin/env bash
# Shared by install and bin/homerunner: paths, messages, the lock, configuration, target and label
# checks, sizing checks, compose wrapper, image pull.
set -euo pipefail

# The checkout, found from this file's real location so a symlink to bin/homerunner still works.
HOMERUNNER_REPO_DIR="${HOMERUNNER_REPO_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}"
HOMERUNNER_CONFIG_DIR="${HOMERUNNER_CONFIG_DIR:-$HOME/.config/homerunner}"
HOMERUNNER_CONFIG_FILE="${HOMERUNNER_CONFIG_FILE:-$HOMERUNNER_CONFIG_DIR/env}"
HOMERUNNER_DATA_DIR="${HOMERUNNER_DATA_DIR:-$HOME/.local/share/homerunner}"
# Used by install and bin/homerunner, not here.
# shellcheck disable=SC2034
HOMERUNNER_LINK="$HOME/.local/bin/homerunner"
# shellcheck disable=SC2034
SLICE_FILE="${HOMERUNNER_SLICE_FILE:-/etc/systemd/system/homerunner.slice}"
# Present while a drain is under way, so that up does not mistake a manager with zero slots for a running one,
# and install knows a drain that cannot finish.
# shellcheck disable=SC2034
DRAIN_MARK="$HOMERUNNER_DATA_DIR/draining"
# The runner image when HOMERUNNER_IMAGE is empty, as in manager/manager.py.
DEFAULT_IMAGE=ghcr.io/actions/actions-runner:latest

CONFIG_KEYS=(
  HOMERUNNER_TARGET HOMERUNNER_TOKEN HOMERUNNER_SLOTS HOMERUNNER_CPUS HOMERUNNER_MEMORY_GIB
  HOMERUNNER_LABELS HOMERUNNER_RUNNER_GROUP HOMERUNNER_IMAGE HOMERUNNER_CGROUP_PARENT HOMERUNNER_DASHBOARD_PORT
)

say() { printf '%s\n' "$*"; }
fail() { printf '%s\n' "$*" >&2; exit 1; }

# Ends the prompt's line, then stops: the input ran out.
no_answer() {
  printf '\n' >&2
  fail "No answer given."
}

# ask <prompt> <default>: prompts on stderr, prints the answer (or the default) on stdout.
# An empty default is not shown.
ask() {
  local answer
  printf '%s%s: ' "$1" "${2:+ [$2]}" >&2
  read -r answer || [[ -n "$answer" ]] || no_answer
  printf '%s\n' "${answer:-$2}"
}

# confirm <prompt> <default y|n>: asks until the answer is y or n; returns 0 for yes.
confirm() {
  local answer
  while true; do
    answer="$(ask "$1" "$2")" || exit 1
    case "$answer" in
      y | Y | yes) return 0 ;;
      n | N | no) return 1 ;;
    esac
  done
}

require_docker() {
  docker info > /dev/null 2>&1 \
    || fail "Docker is not running, or you cannot use it. Start Docker and check that you are in the docker group."
}

# One at a time: install, up, down, update and uninstall would defeat each other. Taken once the arguments
# and the configuration are known good, so a refused command leaves nothing behind; held until the process ends.
lock_commands() {
  if [[ -n "${LOCK_HELD:-}" ]]; then return 0; fi
  command -v flock > /dev/null || fail "Install flock first."
  mkdir -p "$HOMERUNNER_DATA_DIR"
  exec 9> "$HOMERUNNER_DATA_DIR/lock"
  flock -n 9 || fail "Another homerunner command is running."
  LOCK_HELD=1
}

# usable_group_name <name>: whether the configuration file can hold this runner group's name. Compose reads
# quotes, backslashes and $ in that file itself, cuts an unquoted value at " #", and a newline would end the line.
usable_group_name() { [[ "$1" != *[\"\'\`\\\$#]* && "$1" != *$'\n'* ]]; }

# normalize_target <text>: prints owner, or owner/repo, in lower case, from either or from the repository's
# address on GitHub (https or ssh, with or without .git or a last /). Returns 1 for anything else, so it
# never gives a value manager/manager.py refuses (same rules: ASCII only, owner up to 39, repository up to 100).
normalize_target() {
  local LC_ALL=C target="$1"
  target="${target#"${target%%[![:space:]]*}"}"
  target="${target%"${target##*[![:space:]]}"}"
  target="${target,,}"
  case "$target" in
    https://github.com/* | http://github.com/* | ssh://git@github.com/*) target="${target#*github.com/}" ;;
    git@github.com:*) target="${target#git@github.com:}" ;;
  esac
  target="${target%/}"
  target="${target%.git}"
  if [[ ! "$target" =~ ^[a-z0-9][a-z0-9-]{0,38}(/[a-z0-9_.-]{1,100})?$ || "$target" == */. || "$target" == */.. ]]; then
    return 1
  fi
  printf '%s\n' "$target"
}

# normalize_labels <text>: prints the extra runner labels as manager/manager.py cleans them, as a comma list:
# spaces trimmed; empty, repeated (in any case) and built-in labels dropped; homerunner when none is left.
# Returns 1, naming the label on stderr, for a label the manager refuses, or when more than 10 are left.
normalize_labels() {
  local LC_ALL=C label lower joined seen="," items=() kept=()
  IFS=, read -ra items <<< "$1"
  for label in "${items[@]}"; do
    label="${label#"${label%%[![:space:]]*}"}"
    label="${label%"${label##*[![:space:]]}"}"
    lower="${label,,}"
    case "$lower" in "" | self-hosted | linux | x64 | arm64) continue ;; esac
    if [[ ! "$label" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
      say "The label \"$label\" cannot be used: use letters, digits, _ . and - (up to 64)." >&2
      return 1
    fi
    if [[ "$seen" == *",$lower,"* ]]; then continue; fi
    seen+="$lower,"
    kept+=("$label")
  done
  if ((${#kept[@]} > 10)); then
    say "Use at most 10 labels." >&2
    return 1
  fi
  if ((${#kept[@]} == 0)); then kept=(homerunner); fi
  printf -v joined '%s,' "${kept[@]}"
  say "${joined%,}"
}

# token_permission <target>: the fine-grained token permission homerunner needs on the target (owner/repo, or an
# organization), as GitHub's token page names it.
token_permission() {
  if [[ "$1" == */* ]]; then say "Administration: read and write"; else say "Self-hosted runners: read and write"; fi
}

# Reads the configuration file into the shell. It holds the token, so it must be mode 600. Every key
# except the token is exported; the token stays a plain variable, so no child process inherits it
# (compose reads it from --env-file).
load_config() {
  local key line
  if [[ ! -f "$HOMERUNNER_CONFIG_FILE" || "$(stat -c %a "$HOMERUNNER_CONFIG_FILE")" != 600 ]]; then
    fail "Run ./install first."
  fi
  for key in "${CONFIG_KEYS[@]}"; do
    grep -q "^$key=" "$HOMERUNNER_CONFIG_FILE" || fail "Run ./install first."
  done
  while IFS= read -r line; do
    key="${line%%=*}"
    if [[ "$key" == HOMERUNNER_TOKEN ]]; then
      printf -v "$key" '%s' "${line#*=}"
      export -n "${key?}"
    elif [[ " ${CONFIG_KEYS[*]} " == *" $key "* ]]; then
      export "$key=${line#*=}"
    fi
  done < "$HOMERUNNER_CONFIG_FILE"
}

# Writes every key from the environment, atomically, so the token is never in a file that is readable.
save_config() {
  local key tmp
  (
    umask 077
    mkdir -p "$HOMERUNNER_CONFIG_DIR"
    chmod 700 "$HOMERUNNER_CONFIG_DIR"
    tmp="$(mktemp "$HOMERUNNER_CONFIG_DIR/env.XXXXXX")"
    for key in "${CONFIG_KEYS[@]}"; do
      printf '%s=%s\n' "$key" "${!key:-}"
    done > "$tmp"
    mv "$tmp" "$HOMERUNNER_CONFIG_FILE"
  )
}

host_cpus() { printf '%s\n' "${HOMERUNNER_HOST_CPUS:-$(nproc)}"; }
# host_has_cgroup_v2: whether this PC uses cgroup v2 (the unified hierarchy), which the runners' caps need.
host_has_cgroup_v2() { [[ -f "${HOMERUNNER_CGROUP_CONTROLLERS:-/sys/fs/cgroup/cgroup.controllers}" ]]; }
# docker_api_ok: whether the Docker server speaks API 1.45 (Docker Engine 26) or newer, which the manager uses.
docker_api_ok() {
  local api
  api="$(docker version --format '{{.Server.APIVersion}}' 2> /dev/null)" || return 1
  [[ "$api" =~ ^([0-9]+)\.([0-9]+)$ ]] || return 1
  ((10#${BASH_REMATCH[1]} > 1 || (10#${BASH_REMATCH[1]} == 1 && 10#${BASH_REMATCH[2]} >= 45)))
}
host_memory_gib() {
  printf '%s\n' "${HOMERUNNER_HOST_MEMORY_GIB:-$(awk '/^MemTotal:/ { print int($2 / 1048576) }' /proc/meminfo)}"
}

# check_sizing <slots> <cpus> <memory_gib> <host_cpus> <host_memory_gib>: 0, or prints the reason and returns 1.
check_sizing() {
  local slots="$1" cpus="$2" memory="$3" host_cpus="$4" host_memory="$5"
  local number='^[1-9][0-9]{0,5}$' allowed=$((host_memory * 75 / 100))
  # No leading zeros (bash reads 08 as bad octal, the manager reads 010 as ten) and few enough digits to never overflow.
  if [[ ! "$slots$cpus$memory" =~ ^[0-9]+$ ]]; then
    say "Use whole numbers."
    return 1
  fi
  if [[ ! "$cpus" =~ $number || ! "$memory" =~ $number || ! "$slots" =~ ^(0|$number)$ ]]; then
    say "Use whole numbers from 1 up."
    return 1
  fi
  if ((slots < 1 || slots > 8)); then
    say "Choose 1 to 8 runners."
    return 1
  fi
  if ((slots * cpus > host_cpus)); then
    say "$slots runners with $cpus CPUs each need $((slots * cpus)) CPUs; this PC has $host_cpus."
    return 1
  fi
  if ((slots * memory > allowed)); then
    say "$slots runners with $memory GiB each need $((slots * memory)) GiB; this PC allows $allowed (75 % of $host_memory)."
    return 1
  fi
}

# Compose with this checkout's compose.yml. It mounts manager/ and dashboard/ from HOMERUNNER_REPO_DIR,
# so that is exported; the settings, the token included, come from the configuration file.
compose() {
  export HOMERUNNER_REPO_DIR
  docker compose -p homerunner --env-file "$HOMERUNNER_CONFIG_FILE" -f "$HOMERUNNER_REPO_DIR/compose.yml" "$@"
}

# image_pull_advice: which runner image could not be pulled, and what to check.
image_pull_advice() {
  say "Could not pull the runner image ${HOMERUNNER_IMAGE:-$DEFAULT_IMAGE}. Check the network and the name (HOMERUNNER_IMAGE in $HOMERUNNER_CONFIG_FILE), then try again."
}

# pull_image <image>: pulls it, with no deadline; Docker says why on stderr when it cannot.
pull_image() { docker pull --quiet "$1" > /dev/null; }

# image_on_this_pc <image>: whether Docker has a copy of the image (asks for image IDs only, never inspects).
image_on_this_pc() {
  local ids
  ids="$(docker image ls --quiet "$1" 2> /dev/null)" || return 1
  [[ -n "$ids" ]]
}

# pull_runner_image: pulls the runner image (HOMERUNNER_IMAGE, or the default), so the first up does not wait for it.
pull_runner_image() {
  local image="${HOMERUNNER_IMAGE:-$DEFAULT_IMAGE}"
  say "Pulling the runner image $image. This can take a few minutes."
  pull_image "$image" || fail "$(image_pull_advice)"
}
