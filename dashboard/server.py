"""Read-only local dashboard: polls Docker every 2 s, serves /api/state and the page. Standard library only."""
import http.client
import json
import os
import re
import socket
import sys
import threading
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import state

DOCKER_SOCKET = "/var/run/docker.sock"
POLL_SECONDS = 2
WORKER_LABELS = ["io.github.yh-team.homerunner.pool"]
MANAGER_LABELS = ["com.docker.compose.project=homerunner", "com.docker.compose.service=manager"]
HERE = os.path.dirname(os.path.abspath(__file__))

# Every Docker call this program may make. `/containers/<id>/json` is not here: it returns a command and environment.
_ID = "[0-9a-f]{12,64}"
ALLOWED = [
    re.compile(r"/containers/json\?all=true&filters=[^&]+"),
    re.compile(rf"/containers/{_ID}/stats\?stream=false"),
    re.compile(rf"/containers/{_ID}/logs\?stdout=1&stderr=1&tail=200&timestamps=0"),
]


class DockerError(Exception):
    def __init__(self, message: str, status: int | None = None):
        super().__init__(message)
        self.status = status  # Docker's HTTP status, None when the call itself failed


def allowed(path: str) -> bool:
    return any(pattern.fullmatch(path) for pattern in ALLOWED)


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path: str):
        super().__init__("localhost", timeout=15)
        self._path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._path)


class Docker:
    def __init__(self, socket_path: str = DOCKER_SOCKET):
        self._socket_path = socket_path

    def get(self, path: str) -> bytes:
        if not allowed(path):
            raise DockerError(f"refused Docker call: {path.split('?')[0]}")
        connection = UnixHTTP(self._socket_path)
        try:
            connection.request("GET", path)
            response = connection.getresponse()
            body = response.read()
        except (OSError, http.client.HTTPException) as error:
            raise DockerError(str(error)) from error
        finally:
            connection.close()
        if response.status != 200:
            raise DockerError(f"Docker answered {response.status} for {path.split('?')[0]}", response.status)
        return body

    def list_containers(self, labels: list[str]) -> list[dict]:
        filters = urllib.parse.quote(json.dumps({"label": labels}))
        return json.loads(self.get(f"/containers/json?all=true&filters={filters}"))

    def stats(self, container_id: str) -> dict:
        return json.loads(self.get(f"/containers/{container_id}/stats?stream=false"))

    def logs(self, container_id: str) -> list[str]:
        return state.log_lines(self.get(f"/containers/{container_id}/logs?stdout=1&stderr=1&tail=200&timestamps=0"))


def read_host() -> tuple[str, str]:
    with open("/proc/stat") as stat, open("/proc/meminfo") as meminfo:
        return stat.read(), meminfo.read()


def _number(text: str | None) -> float | None:
    try:
        value = float(text)
    except (TypeError, ValueError):
        return None
    return int(value) if value == int(value) else value


# What a malformed Docker body can raise while it is read.
BAD_BODY = (DockerError, ValueError, KeyError, TypeError, AttributeError, IndexError)


class Poller:
    def __init__(self, docker, env=os.environ, read_host=read_host, clock=lambda: datetime.now(timezone.utc)):
        self._docker, self._env, self._read_host, self._clock = docker, env, read_host, clock
        self._history = state.History()
        self._slots = set()
        # The running manager container's Id -> its last "Slots:" line. It prints that line once, when it starts,
        # so a long drain pushes it out of the log tail; the line is kept until another manager container runs.
        self._manager_slots = {}
        self._previous_cpu = None
        self._lock = threading.Lock()
        self.containers = []  # the trimmed list rows of the last poll
        self._state = self._unreachable({"cpu_percent": 0.0, "cpus": 0, "memory_used_bytes": 0, "memory_total_bytes": 0},
                                        "starting")

    def current(self) -> dict:
        with self._lock:
            return self._state

    def _publish(self, fresh: dict) -> None:
        with self._lock:
            self._state = fresh

    def _unreachable(self, host: dict, manager: str = "stopped") -> dict:
        return {"target": self._env.get("HOMERUNNER_TARGET", ""), "manager": manager, "manager_up_seconds": None, "stale": False, "draining": False, "limits": self._limits(None),
                "runners": [], "host": host, "recent": self._history.items()}

    def fail(self) -> None:
        """A round broke in a way the poller did not expect: keep the last data, marked stale."""
        self._publish(dict(self.current(), stale=True))

    def _limits(self, memory_limit: int | None) -> dict:
        gib = _number(self._env.get("HOMERUNNER_MEMORY_GIB"))
        if memory_limit is None and gib is not None:
            memory_limit = int(gib * 2**30)
        return {"cpus": _number(self._env.get("HOMERUNNER_CPUS")), "memory_bytes": memory_limit}

    def _host(self) -> dict:
        try:
            stat, meminfo = self._read_host()
            first = stat.splitlines()[0]
            percent = state.host_cpu_percent(self._previous_cpu, first) if self._previous_cpu else 0.0
            used, total = state.host_memory(meminfo)
            host = {"cpu_percent": percent, "cpus": state.host_cpu_count(stat),
                    "memory_used_bytes": used, "memory_total_bytes": total}
        except (OSError, ValueError, KeyError, IndexError) as error:
            print(f"host read failed: {error}", file=sys.stderr, flush=True)
            return self.current()["host"]
        self._previous_cpu = first
        return host

    def _worker(self, container: dict) -> dict:
        """One worker's round: {"slot", "gone"} or {"slot", "skip"} or {"slot", "parsed", "running", "stats", ...}."""
        try:
            slot = state.slot_name(container)
        except (KeyError, IndexError, TypeError, AttributeError):
            return {"slot": None, "skip": True}
        try:
            parsed = state.parse_log(self._docker.logs(container["Id"]))
            running = container["State"] == "running"
            stats = self._docker.stats(container["Id"]) if running else {}
            return {"slot": slot, "parsed": parsed, "running": running, "memory_limit": stats.get("memory_stats", {}).get("limit"),
                    "cpu_cores": round(state.cpu_cores(stats), 2), "memory_bytes": state.memory_bytes(stats)}
        except DockerError as error:
            if error.status == 404:
                return {"slot": slot, "gone": True}  # removed between the list and the call
            print(f"{slot}: {error}", file=sys.stderr, flush=True)
            return {"slot": slot, "skip": True}  # a timeout or a 500 says nothing about the job
        except BAD_BODY as error:
            print(f"{slot}: unreadable Docker answer: {type(error).__name__}", file=sys.stderr, flush=True)
            return {"slot": slot, "skip": True}

    def _draining(self, manager: list[dict]) -> bool:
        running = next((c for c in manager if c["State"] == "running"), None)
        if running is None:
            return False
        try:
            slots = state.slots_line(self._docker.logs(running["Id"]))
        except DockerError as error:
            print(f"manager logs: {error}", file=sys.stderr, flush=True)
            return False
        if slots is not None:
            self._manager_slots = {running["Id"]: slots}
        return state.is_draining(self._manager_slots.get(running["Id"]))

    def poll(self) -> None:
        started = self._clock()
        host = self._host()
        try:
            self.containers = [state.trim_container(c) for c in self._docker.list_containers(WORKER_LABELS)]
            manager = [state.trim_container(c) for c in self._docker.list_containers(MANAGER_LABELS)]
            health = state.manager_health(manager)
        except (DockerError, ValueError, KeyError, TypeError) as error:
            print(f"docker unreachable: {error}", file=sys.stderr, flush=True)
            self._publish(self._unreachable(host))
            return
        try:
            up_seconds = state.manager_up_seconds(manager, started)
        except (KeyError, ValueError, TypeError, OverflowError):
            up_seconds = None  # a malformed `Created` only costs the uptime
        draining = self._draining(manager)
        with ThreadPoolExecutor(max_workers=8) as pool:
            rounds = list(pool.map(self._worker, self.containers))

        now = self._clock()
        runners, listed, memory_limit = [], set(), None
        for info in rounds:
            slot = info["slot"]
            if slot is None:
                continue
            if info.get("gone"):
                self._history.observe(slot, None, now)
                continue
            listed.add(slot)  # a skipped slot is still there: it must not count as gone
            if info.get("skip"):
                continue
            parsed = info["parsed"]
            self._history.observe(slot, parsed, now)
            if not info["running"]:
                self._history.observe(slot, None, now)
                continue
            busy = parsed["phase"] == "busy"
            memory_limit = info["memory_limit"] or memory_limit
            runners.append({
                "slot": slot, "phase": parsed["phase"],
                "job": parsed["job"] if busy else None,
                "job_seconds": max(0, int((now - parsed["started"]).total_seconds())) if busy else None,
                "cpu_cores": info["cpu_cores"], "memory_bytes": info["memory_bytes"],
            })
        for slot in self._slots - listed:
            self._history.observe(slot, None, now)
        self._slots = listed
        runners.sort(key=lambda r: [int(p) if p.isdigit() else p for p in re.split(r"(\d+)", r["slot"])])
        self._publish({"target": self._env.get("HOMERUNNER_TARGET", ""), "manager": health, "manager_up_seconds": up_seconds, "stale": False, "draining": draining,
                       "limits": self._limits(memory_limit), "runners": runners, "host": host,
                       "recent": self._history.items()})

    def run_forever(self) -> None:
        while True:
            began = time.monotonic()
            try:
                self.poll()
            except Exception as error:  # keep polling whatever one round hit
                print(f"poll error: {type(error).__name__}: {error}", file=sys.stderr, flush=True)
                self.fail()
            threading.Event().wait(max(0.0, POLL_SECONDS - (time.monotonic() - began)))


def make_handler(get_state, index: bytes, port: int):
    hosts = {f"127.0.0.1:{port}", f"localhost:{port}"}  # anything else is a page on another origin

    class Handler(BaseHTTPRequestHandler):
        def _send(self, status: int, body: bytes, content_type: str = "text/plain; charset=utf-8") -> None:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            if status == 405:
                self.send_header("Allow", "GET")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def _host_ok(self) -> bool:
            if self.headers.get("Host") in hosts:
                return True
            self._send(403, b"forbidden\n")
            return False

        def do_GET(self):
            if not self._host_ok():
                return
            path = urllib.parse.urlsplit(self.path).path
            if path == "/":
                self._send(200, index, "text/html; charset=utf-8")
            elif path == "/api/state":
                self._send(200, json.dumps(get_state()).encode(), "application/json")
            else:
                self._send(404, b"not found\n")

        def _refuse(self):
            self.close_connection = True
            if self._host_ok():
                self._send(405, b"method not allowed\n")

        def __getattr__(self, name):
            if name.startswith("do_"):  # every method but GET
                return self._refuse
            raise AttributeError(name)

        def log_message(self, format, *args):
            pass

    return Handler


def main() -> None:
    with open(os.path.join(HERE, "index.html"), "rb") as page:
        index = page.read()
    poller = Poller(Docker())
    threading.Thread(target=poller.run_forever, daemon=True).start()
    port = int(os.environ.get("HOMERUNNER_DASHBOARD_PORT", "4780"))  # the port published on the host
    ThreadingHTTPServer(("0.0.0.0", 8000), make_handler(poller.current, index, port)).serve_forever()


if __name__ == "__main__":
    main()
