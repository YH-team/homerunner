"""Pure helpers for the dashboard: log parsing, stats arithmetic, host figures and the job history. No I/O."""
import re
from datetime import datetime, timezone

# The only fields kept from Docker's container list. `Command` is left out on purpose: a worker's holds a secret.
LIST_FIELDS = ("Id", "Names", "State", "Status", "Created")

_STAMP = r"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})Z: "
# The job controls its name: it is cut here, as lib/workers.sh cuts it.
JOB_NAME_MAX = 120
_LISTENING = re.compile(_STAMP + r"Listening for Jobs$")
_RUNNING = re.compile(_STAMP + r"Running job: (.+)$")
_COMPLETED = re.compile(_STAMP + r"Job (.+) completed with result: (\S+)$")


def trim_container(container: dict) -> dict:
    return {field: container[field] for field in LIST_FIELDS if field in container}


def log_lines(body: bytes) -> list[str]:
    """Text lines of a Docker log response, which is framed (8-byte header per chunk) unless the container has a tty."""
    chunks = []
    position = 0
    while position + 8 <= len(body) and body[position] in (0, 1, 2) and body[position + 1:position + 4] == b"\0\0\0":
        size = int.from_bytes(body[position + 4:position + 8], "big")
        chunks.append(body[position + 8:position + 8 + size])
        position += 8 + size
    if position != len(body):
        chunks = [body]
    return b"".join(chunks).decode("utf-8", "replace").splitlines()


def _stamp(text: str) -> datetime:
    return datetime.strptime(text, "%Y-%m-%d %H:%M:%S").replace(tzinfo=timezone.utc)


def parse_log(lines: list[str]) -> dict:
    parsed = {"phase": "starting", "job": None, "started": None, "result": None}
    for line in lines:
        if _LISTENING.match(line):
            parsed = {"phase": "idle", "job": None, "started": None, "result": None}
        elif match := _RUNNING.match(line):
            parsed = {"phase": "busy", "job": match.group(2)[:JOB_NAME_MAX], "started": _stamp(match.group(1)),
                      "result": None}
        elif match := _COMPLETED.match(line):
            if parsed["phase"] == "busy":
                parsed["result"] = match.group(3)
    return parsed


def slots_line(manager_lines: list[str]) -> str | None:
    """The manager's last "Slots:" line (it prints one when it starts), or None when these lines hold none."""
    return next((line for line in reversed(manager_lines) if line.startswith("Slots:")), None)


def is_draining(slots: str | None) -> bool:
    return slots is not None and slots.startswith("Slots: 0 ")


def manager_health(containers: list[dict]) -> str:
    for container in containers:
        if container.get("State") != "running":
            continue
        status = container.get("Status", "")
        if "(unhealthy)" in status:
            return "unhealthy"
        if "(health: starting)" in status:
            return "starting"
        if "(healthy)" in status:
            return "healthy"
        return "starting"  # running, no health marker yet
    return "stopped"


def manager_up_seconds(containers: list[dict], now: datetime) -> int | None:
    for container in containers:
        if container.get("State") == "running":
            return max(0, int(now.timestamp()) - int(container["Created"]))
    return None


def slot_name(container: dict) -> str:
    name = container["Names"][0].lstrip("/")
    return "runner-" + name.removeprefix("homerunner-")


def cpu_cores(stats: dict) -> float:
    cpu, before = stats.get("cpu_stats", {}), stats.get("precpu_stats", {})
    try:
        used = cpu["cpu_usage"]["total_usage"] - before["cpu_usage"]["total_usage"]
        system = cpu["system_cpu_usage"] - before["system_cpu_usage"]
    except KeyError:
        return 0.0
    online = cpu.get("online_cpus") or len(cpu.get("cpu_usage", {}).get("percpu_usage") or []) or 1
    if used <= 0 or system <= 0:
        return 0.0
    return used / system * online


def memory_bytes(stats: dict) -> int:
    memory = stats.get("memory_stats", {})
    return max(0, memory.get("usage", 0) - memory.get("stats", {}).get("inactive_file", 0))


def host_cpu_percent(previous: str, current: str) -> float:
    def totals(line: str) -> tuple[int, int]:
        fields = [int(value) for value in line.split()[1:9]]
        return sum(fields), fields[3] + fields[4]  # idle + iowait

    total_before, idle_before = totals(previous)
    total_after, idle_after = totals(current)
    elapsed = total_after - total_before
    if elapsed <= 0:
        return 0.0
    return round((1 - (idle_after - idle_before) / elapsed) * 100, 1)


def host_cpu_count(stat: str) -> int:
    return sum(1 for line in stat.splitlines() if re.match(r"cpu\d+ ", line))


def host_memory(meminfo: str) -> tuple[int, int]:
    kilobytes = {}
    for line in meminfo.splitlines():
        name, _, rest = line.partition(":")
        if name in ("MemTotal", "MemAvailable"):
            kilobytes[name] = int(rest.split()[0])
    return (kilobytes["MemTotal"] - kilobytes["MemAvailable"]) * 1024, kilobytes["MemTotal"] * 1024


class History:
    """The last jobs seen finish, kept in memory. `observe(slot, None, now)` says the slot's container is gone."""

    KEEP = 10

    def __init__(self):
        self._open = {}      # slot -> (job, started) of a job seen running and not yet recorded
        self._recorded = {}  # slot -> (job, started) of the last job recorded, so it is never recorded twice
        self._items = []

    def observe(self, slot: str, parsed: dict | None, now: datetime) -> None:
        if parsed is not None and parsed["phase"] == "busy":
            key = (parsed["job"], parsed["started"])
            if parsed["result"] is not None:
                self._record(slot, key, parsed["result"], now)
            elif self._recorded.get(slot) != key:
                self._open[slot] = key
        elif slot in self._open:
            self._record(slot, self._open[slot], "unknown", now)

    def _record(self, slot: str, key: tuple, result: str, now: datetime) -> None:
        self._open.pop(slot, None)
        if self._recorded.get(slot) == key:
            return
        self._recorded[slot] = key
        job, started = key
        self._items.insert(0, {"slot": slot, "job": job, "result": result,
                               "seconds": max(0, int((now - started).total_seconds()))})
        del self._items[self.KEEP:]

    def items(self) -> list[dict]:
        return list(self._items)
