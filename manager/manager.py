"""Disposable one-job runners; the trusted manager never executes job code."""
import http.client
import json
import os
import re
import signal
import socket
import time
import urllib.error
import urllib.parse
import urllib.request
import platform
import uuid
from pathlib import Path

ARCH = {"x86_64": "X64", "aarch64": "ARM64", "arm64": "ARM64"}.get(platform.machine(), "X64")
HEARTBEAT = Path("/tmp/runner-manager-heartbeat")
REPULL_SECONDS = 6 * 60 * 60  # Fresh runner images keep in-job runner updates rare.
DEFAULT_IMAGE = "ghcr.io/actions/actions-runner:latest"
RUNNER_HOME = "/home/runner"
# What a worker runs. GitHub's image lists only the sudo group in /etc/sudoers, so root itself may not use
# sudo there; the first line allows it, then run.sh takes over with the arguments (--jitconfig <config>).
# run.sh, not the image's entrypoint: it applies a runner update and restarts in place.
ENTRYPOINT = ["/bin/sh", "-c",
              'grep -qs "^root " /etc/sudoers || printf "root ALL=(ALL:ALL) NOPASSWD:ALL\\n" >> /etc/sudoers 2> /dev/null\n'
              'exec ' + RUNNER_HOME + '/run.sh "$@"',
              "run.sh"]
# GitHub's image prints the runner's whole debug log to the container log (about 1,500 lines per job). Off, the
# container log holds only the runner's own lines ("Listening for Jobs", "Running job: ..."), which status,
# down and the dashboard read from its tail.
WORKER_ENV = ["RUNNER_ALLOW_RUNASROOT=1", "ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=0"]
POOL_LABEL = "io.github.yh-team.homerunner.pool"
NAME_LABEL = "io.github.yh-team.homerunner.runner-name"
IMAGE_LABEL = "io.github.yh-team.homerunner.runner-image"
RESERVED_LABELS = {"self-hosted", "linux", "x64", "arm64"}


class Failure(Exception):
    """Only fixed, non-secret messages may leave this process."""


class Slot:
    """One fixed container name, re-created for every job; setting names the variable that counts it."""

    def __init__(self, name, owner_key, owner, network, labels, user, env,
                 cpus, memory_gib, pids, setting):
        self.name, self.owner_key, self.owner, self.network = name, owner_key, owner, network
        self.labels, self.user, self.env = labels, user, env
        self.cpus, self.memory_gib, self.pids, self.setting = cpus, memory_gib, pids, setting


# The most slots; the ones above HOMERUNNER_SLOTS are retired.
MAX_SLOTS = 8


def parse_target(text):
    """(owner, repository or None), lower case, from `owner` or `owner/repo`."""
    if not text.isascii():
        raise Failure("Set HOMERUNNER_TARGET to an organization, or owner/repository.")
    owner, _, repo = text.strip().lower().partition("/")
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,38}", owner):
        raise Failure("Set HOMERUNNER_TARGET to an organization, or owner/repository.")
    if "/" in text.strip():
        if not re.fullmatch(r"[a-z0-9_.-]{1,100}", repo) or repo in (".", ".."):
            raise Failure("Set HOMERUNNER_TARGET to an organization, or owner/repository.")
        return owner, repo
    return owner, None


def api_base(owner, repo):
    if repo is None:
        return f"https://api.github.com/orgs/{owner}/actions"
    return f"https://api.github.com/repos/{owner}/{repo}/actions"


def parse_labels(text):
    """The extra runner labels: cleaned, without the ones every runner has; never named in a message."""
    labels = []
    for label in (item.strip() for item in text.split(",")):
        if not label or label.lower() in RESERVED_LABELS:
            continue
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", label):
            raise Failure("Set HOMERUNNER_LABELS to comma-separated labels of letters, digits, _ . - (up to 64 each).")
        if label.lower() not in (seen.lower() for seen in labels):
            labels.append(label)
    if len(labels) > 10:
        raise Failure("Set HOMERUNNER_LABELS to at most 10 labels.")
    return labels or ["homerunner"]


def whole(name, default, low, high):
    """A whole number from the environment; the message names the variable, never its value."""
    raw = os.environ.get(name, "").strip() or str(default)
    if not (raw.isascii() and raw.isdigit()) or not low <= int(raw) <= high:
        raise Failure(f"Set {name} to a whole number from {low} to {high}.")
    return int(raw)


def cpus(name, default):
    """A slot's CPUs, at most the host's: Docker refuses a container with more."""
    wanted, host = whole(name, default, 1, 256), os.cpu_count() or 1
    if wanted > host:
        print(f"{name} is above this host's {host} CPUs; using {host}.", flush=True)
    return min(wanted, host)


def build_slots(target):
    """The slots that take jobs, then the retired ones above HOMERUNNER_SLOTS. Prints the slots that take jobs."""
    setting = "HOMERUNNER_SLOTS"
    count = whole(setting, 1, 0, MAX_SLOTS)
    slot_cpus = cpus("HOMERUNNER_CPUS", 2)
    memory = whole("HOMERUNNER_MEMORY_GIB", 4, 1, 1024)
    labels = ["self-hosted", "Linux", ARCH] + parse_labels(os.environ.get("HOMERUNNER_LABELS", ""))
    owner = "/".join(part for part in target if part)
    # Root inside the container: jobs need sudo (for example sudo apt-get install), which no-new-privileges
    # blocks for any other user.
    slots = [Slot(f"homerunner-{index}", POOL_LABEL, owner, "homerunner", labels, "root",
                  WORKER_ENV, slot_cpus, memory, 4096, setting)
             for index in range(1, MAX_SLOTS + 1)]
    print(f"Slots: {count} ({slot_cpus if count else 0} CPUs, "
          f"{memory if count else 0} GiB each, {ARCH}).", flush=True)
    return slots[:count], slots[count:]


def cgroup_parent():
    """The systemd slice every worker runs in, or None for Docker's default; the message never names the value."""
    parent = os.environ.get("HOMERUNNER_CGROUP_PARENT", "")
    if parent and not re.fullmatch(r"[A-Za-z0-9_.-]{1,128}\.slice", parent):
        raise Failure("Set HOMERUNNER_CGROUP_PARENT to a systemd slice name, such as homerunner.slice.")
    return parent or None


class UnixHTTP(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect("/var/run/docker.sock")


class Docker:
    def request(self, method, path, data=None, missing=False, stream=False):
        connection = UnixHTTP("localhost", timeout=300 if stream else 30)
        try:
            connection.request(method, "/v1.45" + path,
                               None if data is None else json.dumps(data),
                               {"Content-Type": "application/json"})
            response = connection.getresponse()
            if response.status == 404 and missing:
                return None
            if not 200 <= response.status < 300:
                raise Failure(f"Docker request failed (HTTP {response.status}); no replacement launched.")
            if stream:
                while line := response.readline(1024 * 1024):
                    HEARTBEAT.touch()
                    if json.loads(line).get("error"):
                        raise Failure("Worker image pull failed.")
                return None
            body = response.read(4 * 1024 * 1024 + 1)
            if len(body) > 4 * 1024 * 1024:
                raise Failure("Docker response exceeded its limit.")
            return json.loads(body) if body else {}
        except (OSError, ValueError, http.client.HTTPException):
            raise Failure("Docker request unavailable or malformed; retry will inspect current state.") from None
        finally:
            connection.close()


class GitHub:
    def __init__(self, token, base, group_name):
        self.token, self.base, self.group_name = token, base, group_name
        self.group_id = None

    def request(self, method, path, data=None):
        request = urllib.request.Request(
            self.base + path,
            method=method,
            data=None if data is None else json.dumps(data).encode(),
            headers={"Authorization": "Bearer " + self.token,
                     "Accept": "application/vnd.github+json",
                     "Content-Type": "application/json",
                     "X-GitHub-Api-Version": "2022-11-28",
                     "User-Agent": "homerunner"})
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                body = response.read(4 * 1024 * 1024 + 1)
                if len(body) > 4 * 1024 * 1024:
                    raise Failure("GitHub response exceeded its limit.")
                return json.loads(body) if body else {}
        except urllib.error.HTTPError as error:
            if method == "DELETE" and error.code == 404:
                return {}
            if method == "DELETE" and error.code == 422:
                raise Failure("GitHub refused to delete a runner (HTTP 422), usually one running a job; retrying.") from None
            raise Failure(f"GitHub runner API rejected request (HTTP {error.code}); check manager credential/access.") from None
        except (OSError, ValueError):
            raise Failure("GitHub runner API unavailable or malformed; no replacement launched.") from None

    def runner_group(self):
        if self.group_name is None:
            return 1  # A repository's runners all belong to its default group.
        if self.group_id is None:
            groups = self.request("GET", "/runner-groups?per_page=100").get("runner_groups")
            if not isinstance(groups, list):
                raise Failure("Malformed GitHub runner group list.")
            ids = [g.get("id") for g in groups if g.get("name") == self.group_name]
            if len(ids) != 1 or type(ids[0]) is not int:
                raise Failure("HOMERUNNER_RUNNER_GROUP does not name exactly one organization runner group.")
            self.group_id = ids[0]
        return self.group_id

    def jit_config(self, slot, name):
        # Registers exactly this ephemeral runner, with exactly these labels.
        result = self.request("POST", "/runners/generate-jitconfig", {
            "name": name, "runner_group_id": self.runner_group(),
            "labels": slot.labels, "work_folder": "_work"})
        config, runner = result.get("encoded_jit_config"), result.get("runner", {})
        if (not isinstance(config, str) or not config or len(config) > 65536 or not config.isascii()
                or any(c.isspace() for c in config) or type(runner.get("id")) is not int):
            raise Failure("GitHub returned invalid just-in-time runner material.")
        return config, runner["id"]

    def delete(self, runner_id):
        self.request("DELETE", "/runners/" + str(runner_id))

    def remove(self, slot, name, idle_only=False):
        # Exact UUID name from Docker-owned metadata, not from the worker filesystem.
        # With idle_only, a runner that is running a job is kept and None is returned.
        matches = []
        for page in range(1, 101):
            result = self.request("GET", f"/runners?per_page=100&page={page}")
            runners = result.get("runners")
            if not isinstance(runners, list):
                raise Failure("Malformed GitHub runner inventory.")
            matches.extend(r for r in runners if r.get("name") == name)
            if len(runners) < 100:
                break
        else:
            raise Failure("GitHub runner inventory exceeded its page limit.")
        if len(matches) > 1:
            raise Failure("Duplicate owned runner names; operator review required.")
        if idle_only and any(runner.get("busy") is not False for runner in matches):
            return None
        # GitHub deletes an ephemeral runner after its job, so a remaining one never ran a job.
        for runner in matches:
            # GitHub's labels ignore case, and it may return an existing label's casing.
            if label_names(runner.get("labels", [])) != {label.lower() for label in slot.labels}:
                raise Failure("Runner ownership/configuration conflict: unexpected labels; registration retained.")
            # GitHub may omit ephemeral; a just-in-time runner is always ephemeral.
            if "ephemeral" in runner and runner["ephemeral"] is not True:
                raise Failure("Runner ownership/configuration conflict: invalid ephemeral metadata; registration retained.")
            if type(runner.get("id")) is not int:
                raise Failure("Runner ownership/configuration conflict: invalid runner ID; registration retained.")
            self.delete(runner["id"])
        return bool(matches)


def label_names(labels):
    """A runner's label names from GitHub, lower-cased; None stands for one without a name."""
    return {item["name"].lower() if isinstance(item, dict) and isinstance(item.get("name"), str) else None
            for item in labels}


def isolation_problems(slot, worker):
    """The names of the isolation checks a worker fails; never their values."""
    host, config = worker["HostConfig"], worker["Config"]
    env = config.get("Env") or []
    command = config.get("Cmd") or []
    checks = {
        "entrypoint": config.get("Entrypoint") == ENTRYPOINT,
        "command": len(command) == 2 and command[0] == "--jitconfig",
        "user": config.get("User") == slot.user,
        "env": set(slot.env).issubset(set(env)),
        "no-new-privileges": "no-new-privileges:true" in (host.get("SecurityOpt") or []),
        "mounts": not worker.get("Mounts"),
        "privileged": not host.get("Privileged"),
        "network": host.get("NetworkMode") == slot.network,
        "pid": not host.get("PidMode"),
        "ipc": host.get("IpcMode") != "host",
        "restart": (host.get("RestartPolicy") or {}).get("Name") == "no",
        "credential env": not any(v.startswith(("HOMERUNNER_TOKEN=", "ACCESS_TOKEN=", "RUNNER_TOKEN=", "APP_PRIVATE_KEY=")) for v in env),
    }
    return [name for name, passed in checks.items() if not passed]


def owned_runner_name(slot, worker):
    """The runner name the manager gave the slot's worker; a container it didn't make is never touched."""
    labels = worker.get("Config", {}).get("Labels", {})
    runner_name = labels.get(NAME_LABEL, "")
    suffix = runner_name.removeprefix(slot.name + "-")
    if labels.get(slot.owner_key) != slot.owner or len(suffix) != 32 or any(c not in "0123456789abcdef" for c in suffix):
        raise Failure(f"{slot.name}: ownership conflict; container retained.")
    return runner_name


def worker_config(slot, image, jit_config, runner_name, parent):
    config = {
        "Image": image,
        "Entrypoint": ENTRYPOINT,
        "Cmd": ["--jitconfig", jit_config],
        "User": slot.user,
        "WorkingDir": RUNNER_HOME,
        # The image ID, as the manager resolved it, marks which image a worker came from.
        "Labels": {slot.owner_key: slot.owner, NAME_LABEL: runner_name,
                   IMAGE_LABEL: image},
        "Env": list(slot.env),
        "HostConfig": {"NetworkMode": slot.network, "RestartPolicy": {"Name": "no"},
                       "SecurityOpt": ["no-new-privileges:true"], "CapDrop": ["NET_RAW"],
                       "Memory": slot.memory_gib * 1024 ** 3, "MemorySwap": slot.memory_gib * 1024 ** 3,
                       "NanoCpus": slot.cpus * 10 ** 9, "PidsLimit": slot.pids,
                       "LogConfig": {"Type": "json-file", "Config": {"max-size": "10m", "max-file": "2"}}}}
    # Without HOMERUNNER_CGROUP_PARENT, Docker's default parent.
    if parent is not None:
        config["HostConfig"]["CgroupParent"] = parent
    return config


class Pool:
    def __init__(self, docker, github, image, parent):
        self.docker, self.github, self.image, self.parent = docker, github, image, parent
        self.started = {}

    def network(self, slot):
        network = self.docker.request("GET", "/networks/" + slot.network, missing=True)
        if network is None:
            self.docker.request("POST", "/networks/create", {
                "Name": slot.network, "Driver": "bridge", "Labels": {slot.owner_key: slot.owner},
                "Options": {"com.docker.network.bridge.enable_icc": "false"}})
        elif network.get("Labels", {}).get(slot.owner_key) != slot.owner or network.get("Driver") != "bridge" or network.get("Internal") is True or network.get("Options", {}).get("com.docker.network.bridge.enable_icc") != "false":
            raise Failure(f"{slot.network} network ownership/configuration conflict; operator review required.")

    def step(self, slot):
        worker = self.docker.request("GET", "/containers/" + slot.name + "/json", missing=True)
        if worker is None:
            runner_name = slot.name + "-" + uuid.uuid4().hex
            jit_config, runner_id = self.github.jit_config(slot, runner_name)
            try:
                created = self.docker.request("POST", "/containers/create?name=" + slot.name,
                                              worker_config(slot, self.image, jit_config, runner_name, self.parent))
            except Failure:
                self.github.delete(runner_id)  # Never leave a registration without its container.
                raise
            # Start at once, so the runner is ready for the next queued job. A failed start
            # leaves a created container, which the next pass starts. The time is taken
            # first, so a start that timed out but happened still counts for a quick exit.
            self.started[slot.name] = time.monotonic()
            self.docker.request("POST", "/containers/" + created["Id"] + "/start")
            print(f"{slot.name}: started a fresh one-job worker.", flush=True)
            return
        labels = worker.get("Config", {}).get("Labels", {})
        runner_name = owned_runner_name(slot, worker)
        state = worker["State"]["Status"]
        container = "/containers/" + worker["Id"]
        problems = isolation_problems(slot, worker)
        if problems:
            raise Failure(f"{slot.name}: isolation configuration changed ({', '.join(problems)}); operator review required.")
        # A worker from an earlier image (a deploy or the refresh changed it) is replaced while
        # it waits, unregistered first so it cannot take a job; one running a job finishes it.
        # The manager's own label says which image, whatever format Docker reports its Image in.
        outdated = labels.get(IMAGE_LABEL) != self.image
        if state == "created" and outdated:
            self.github.remove(slot, runner_name)
            self.docker.request("DELETE", container + "?v=true")
            print(f"{slot.name}: removed a worker from an earlier image before it started.", flush=True)
            return 0
        if state == "created":
            self.started[slot.name] = time.monotonic()
            self.docker.request("POST", container + "/start")
            print(f"{slot.name}: started a one-job worker.", flush=True)
        elif state == "running":
            # Includes adoption after manager restart; never interrupt an active job. Only one
            # idle registration (True) is proof of waiting: a busy, unknown or unlisted one
            # (None, False) is left, and an unlisted worker goes once it exits.
            if outdated and self.github.remove(slot, runner_name, idle_only=True) is True:
                self.docker.request("DELETE", container + "?v=true&force=true")
                self.started.pop(slot.name, None)
                print(f"{slot.name}: replaced a waiting worker from an earlier image.", flush=True)
                return 0
            return
        elif state in ("exited", "dead"):
            registered = self.github.remove(slot, runner_name)
            self.docker.request("DELETE", container + "?v=true")
            print(f"{slot.name}: removed the finished worker (exit {worker['State'].get('ExitCode')}) and its registration.", flush=True)
            # run.sh exits 0 even when the runner could not start. A worker that exits within
            # 30 seconds still registered never ran a job, so back off like a failure instead
            # of minting a new runner on every pass.
            quick = time.monotonic() - self.started.pop(slot.name, float("-inf")) < 30
            # Otherwise replace it at the next tick, ready for the next queued job.
            return 60 if worker["State"].get("ExitCode", 0) != 0 or (quick and registered) else 0
        else:
            raise Failure(f"{slot.name}: unexpected worker state; container retained for operator review.")


    def retire(self, slot):
        """A slot its setting leaves out (above HOMERUNNER_SLOTS): no worker
        starts there, and the one left from a larger setting goes, unregistered first, once it isn't
        running a job."""
        worker = self.docker.request("GET", "/containers/" + slot.name + "/json", missing=True)
        if worker is None:
            return 300
        runner_name = owned_runner_name(slot, worker)
        state = worker["State"]["Status"]
        container = "/containers/" + worker["Id"]
        if state == "running":
            # As in step: only one idle registration (True) proves it's waiting, not running a job.
            if self.github.remove(slot, runner_name, idle_only=True) is not True:
                return 60
            self.docker.request("DELETE", container + "?v=true&force=true")
        elif state in ("created", "exited", "dead"):
            self.github.remove(slot, runner_name)
            self.docker.request("DELETE", container + "?v=true")
        else:
            raise Failure(f"{slot.name}: unexpected worker state; container retained for operator review.")
        self.started.pop(slot.name, None)
        print(f"{slot.name}: removed its worker; {slot.setting} no longer includes this slot.", flush=True)
        return 300


def image_reference(text):
    """The image name with a tag: `:latest` is added when it has neither a tag nor a digest."""
    if not re.fullmatch(r"[A-Za-z0-9_.:/@-]+", text):
        raise Failure("Set HOMERUNNER_IMAGE to an image name.")
    if "@" in text or ":" in text.rpartition("/")[2]:
        return text
    return text + ":latest"


def resolve_image(docker, image, pulling, fallback=True):
    """The image ID. With pulling, pulls first; a failed pull uses the local copy (if fallback) or fails."""
    quoted = urllib.parse.quote(image, safe="")
    try:
        if pulling:
            try:
                docker.request("POST", "/images/create?fromImage=" + quoted, stream=True)
            except Failure as error:
                # Why (a fixed text), on its own line before the shell's exact last line; never twice.
                if str(error) != "Worker image pull failed.":
                    print(str(error), flush=True)
                if not fallback:
                    raise
                image_id = docker.request("GET", "/images/" + quoted + "/json")["Id"]
                print("Worker image pull failed; using the local copy.", flush=True)
                return image_id
        return docker.request("GET", "/images/" + quoted + "/json")["Id"]
    except (Failure, KeyError, TypeError):
        raise Failure("Worker image pull failed.") from None


def startup_image(docker, image, slots):
    """The image ID the pool starts with; None, with no request, when no slot takes jobs."""
    return resolve_image(docker, image, True) if slots else None


def main():
    token = os.environ.pop("HOMERUNNER_TOKEN", "")
    if not token:
        raise Failure("Set HOMERUNNER_TOKEN.")
    target = parse_target(os.environ.get("HOMERUNNER_TARGET", ""))
    slots, retired = build_slots(target)
    parent = cgroup_parent()
    if parent is not None:
        print(f"Workers run in {parent}.", flush=True)
    image = os.environ.get("HOMERUNNER_IMAGE", "").strip() or DEFAULT_IMAGE
    # A drain (no slot takes jobs) never uses the image, so a bad name cannot block it.
    image = image_reference(image) if slots else None
    group_name = None if target[1] else os.environ.get("HOMERUNNER_RUNNER_GROUP", "").strip() or "Default"
    docker = Docker()

    pool = Pool(docker, GitHub(token, api_base(*target), group_name),
                startup_image(docker, image, slots), parent)
    pulled = time.monotonic()
    stopping = False

    def stop(*_):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    # Each slot keeps its own schedule, so a failing slot's 60-second wait never pushes back the
    # others' (requests are sequential, so a slow one still holds the loop up to its timeout).
    due = {slot.name: 0.0 for slot in [*slots, *retired]}
    while not stopping:
        HEARTBEAT.touch()
        if slots and time.monotonic() - pulled > REPULL_SECONDS:
            try:
                previous, pool.image = pool.image, resolve_image(docker, image, True, fallback=False)
                if previous != pool.image:
                    try:
                        docker.request("DELETE", "/images/" + previous)
                    except Failure:
                        pass  # Still used by a running worker; Docker's own cleanup can prune it.
            except Failure as error:
                print(str(error), flush=True)  # Keep the current image; retry next period.
            pulled = time.monotonic()
        for slot in [*slots, *retired]:
            if stopping or time.monotonic() < due[slot.name]:
                continue
            try:
                if slot in retired:
                    delay = pool.retire(slot)
                else:
                    pool.network(slot)
                    delay = pool.step(slot)
                    delay = 5 if delay is None else delay  # 0: act again at the next tick.
            except Failure as error:
                print(str(error), flush=True)
                delay = 60  # No tight token/register/delete retry loop.
            due[slot.name] = time.monotonic() + delay
        time.sleep(1)
    print("Manager stopped; active one-job workers finish, then exit. Restart adopts/cleans them.", flush=True)


if __name__ == "__main__":
    try:
        main()
    except Failure as error:
        print(str(error), flush=True)
        raise SystemExit(1)
