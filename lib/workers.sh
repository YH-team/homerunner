#!/usr/bin/env bash
# Shared by install and bin/homerunner: what Docker says about the manager and its workers, and the dashboard's
# numbers. It never reads a worker's command or environment (the command line holds a secret); only states,
# the runner's own log and the manager's log.
# A Docker failure stops the script (fail exits the subshell, so callers assign the result first and
# use it afterwards): a failed `docker ps` must never read as "nothing is there".

POOL_LABEL=io.github.yh-team.homerunner.pool
DOCKER_SILENT="Docker stopped answering. Run the command again, or homerunner down."

# workers: "<name> <state>" per worker container, whatever its state. The manager sets the pool label to the
# target; every value counts, so a worker left from an earlier target is never missed.
workers() {
  docker ps -a --filter "label=$POOL_LABEL" --format '{{.Names}} {{.State}}' \
    || fail "$DOCKER_SILENT"
}

# service_state <compose service>: the container's state, or nothing when there is none.
service_state() {
  docker ps -a --filter label=com.docker.compose.project=homerunner \
    --filter "label=com.docker.compose.service=$1" --format '{{.State}}' \
    || fail "$DOCKER_SILENT"
}

# manager_state: running, exited or absent.
manager_state() {
  local state
  state="$(service_state manager)" || exit 1
  # A manager being recreated can show two containers: running wins.
  if [[ -z "$state" ]]; then
    echo absent
  elif grep -qx running <<< "$state"; then
    echo running
  else
    echo exited
  fi
}

# worker_job <name>: the job a running worker holds, or nothing. The runner's last "<time>Z: Running job: <name>"
# line in the log tail holds it unless a later "<time>Z: Job <name> completed with result: <word>" line closed it;
# dashboard/state.py reads the same two lines the same way. The job controls its name and can write its own log,
# so only printable ASCII is kept (no escape sequence reaches the terminal), cut at 120 characters as the
# dashboard cuts it; a name with nothing printable is "(unnamed job)".
worker_job() {
  docker logs --tail 200 "$1" 2>&1 | LC_ALL=C awk '
    BEGIN { stamp = "^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z: " }
    $0 ~ stamp "Running job: " { job = $0; sub(stamp "Running job: ", "", job) }
    $0 ~ stamp "Job .+ completed with result: [^[:space:]]+$" { job = "" }
    END {
      if (job == "") exit
      gsub(/[^[:print:]]/, "", job)
      print (job == "" ? "(unnamed job)" : substr(job, 1, 120))
    }'
}

# describe_workers: reads workers' output; prints "<name> TAB <state> TAB <job>" per worker (job empty when none).
describe_workers() {
  local name state job
  while read -r name state; do
    if [[ -z "$name" ]]; then continue; fi
    job=""
    if [[ "$state" == running ]]; then job="$(worker_job "$name")"; fi
    printf '%s\t%s\t%s\n' "$name" "$state" "$job"
  done
}

# waiting_lines: reads describe_workers' output; says what each remaining worker waits for.
waiting_lines() {
  local name state job
  while IFS=$'\t' read -r name state job; do
    if [[ -n "$job" ]]; then
      say "Waiting for $name: $job"
    else
      say "Waiting for GitHub to release $name"
    fi
  done
}

# manager_says [since]: the manager's last log line, of those logged after <since> (a Unix time) when given.
# The manager only logs fixed messages of its own, never a secret.
manager_says() {
  local since=()
  if [[ -n "${1:-}" ]]; then since=(--since "$1"); fi
  compose logs "${since[@]}" --tail 1 --no-log-prefix manager 2> /dev/null || true
}

# token_refused <line>: whether the line is the manager's report that GitHub refused its token. The manager
# keeps running and retries every minute, so nothing else would ever say so.
token_refused() { [[ "$1" =~ "rejected request (HTTP 40"[13]")" ]]; }

# image_pull_failed <line>: whether the line is the manager's report that it could not pull the runner image. It
# pulls when it starts, before any worker, and stops when that pull fails.
image_pull_failed() { [[ "$1" == "Worker image pull failed." ]]; }

# report_manager_stopped: the manager's last log line, on stderr; when it could not pull the runner image, which
# image and what to check.
report_manager_stopped() {
  local last
  last="$(manager_says)"
  printf 'The manager stopped:\n%s\n' "$last" >&2
  if image_pull_failed "$last"; then image_pull_advice >&2; fi
}

# wait_drained <timeout_seconds|0> <since>: polls until no worker container is left (0 waits for ever). Says
# what each remaining worker waits for, and the manager's last log line since the drain started (<since>, from
# start_drain), whenever they change. Returns 1 on timeout, 2 (after saying why) when the manager is not
# running while workers remain: nothing would ever remove them. Stops the script when GitHub refuses the
# manager's token: no worker can go until it changes; the drain stays marked.
wait_drained() {
  local deadline=$((SECONDS + $1)) poll="${HOMERUNNER_POLL_SECONDS:-5}" list state waiting shown="" said="" last advised=""
  while true; do
    list="$(workers)" || exit 1
    if [[ -z "$list" ]]; then return 0; fi
    state="$(manager_state)" || exit 1
    if [[ "$state" != running ]]; then
      report_manager_stopped
      return 2
    fi
    waiting="$(describe_workers <<< "$list" | waiting_lines)"
    if [[ "$waiting" != "$shown" ]]; then
      say "$waiting"
      shown="$waiting"
    fi
    last="$(manager_says "$2")"
    if [[ -n "$last" && "$last" != "$said" ]]; then
      say "The manager says: $last"
      said="$last"
      # The manager keeps a runner or network it no longer recognises as its own: the settings were edited while up.
      if [[ "$last" == *conflict* && -z "$advised" ]]; then
        say "The settings changed while the runners were up: put the old HOMERUNNER_TARGET and HOMERUNNER_LABELS back in $HOMERUNNER_CONFIG_FILE, then run homerunner down."
        advised=1
      fi
    fi
    if token_refused "$last"; then fail "GitHub refused the token. Run ./install again, then homerunner down."; fi
    if (($1 > 0 && SECONDS >= deadline)); then return 1; fi
    sleep "$poll"
  done
}

# The dashboard's /api/state as text: "<runner> TAB <its job's time, CPU and memory against the caps>" per
# running runner, then "This PC: ..."; the same numbers and formats as dashboard/index.html.
# shellcheck disable=SC2016 # jq's own \( ) and $l
DASHBOARD_TEXT='
def tenths: (. * 10 | round) as $t | "\($t / 10 | floor).\($t % 10)";
def gib: . / 1073741824 | tenths;
def duration: (. / 3600 | floor) as $h | (. % 3600 / 60 | floor) as $m | (. % 60) as $s
  | if $h > 0 then "\($h) h \($m) m" elif $m > 0 then "\($m) m \(if $s < 10 then "0" else "" end)\($s) s" else "\($s) s" end;
.limits as $l
| (.runners[] | "\(.slot)\t\(if .job_seconds == null then "" else " (\(.job_seconds | duration))" end)"
    + ", CPU \(.cpu_cores | tenths)\(if $l.cpus == null then " cores" else " / \($l.cpus)" end)"
    + ", memory \(.memory_bytes | gib)\(if $l.memory_bytes == null then "" else " / \($l.memory_bytes | gib)" end) GiB"),
  (.host | "This PC: CPU \(.cpu_percent | round) % of \(.cpus) cores, memory \(.memory_used_bytes | gib) / \(.memory_total_bytes | gib) GiB")'

# dashboard_numbers <port>: DASHBOARD_TEXT from the dashboard, when it answers within 2 s; else nothing.
dashboard_numbers() {
  curl -sf --max-time 2 "http://127.0.0.1:$1/api/state" 2> /dev/null | jq -r "$DASHBOARD_TEXT" 2> /dev/null || true
}
