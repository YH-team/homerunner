import http.client
import io
import json
import os
import re
import socket
import sys
import threading
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timezone
from http.server import ThreadingHTTPServer
from unittest import mock

import server
import state

UTC = timezone.utc
LISTENING = "2026-12-10 10:00:00Z: Listening for Jobs"
RUNNING = "2026-12-10 10:01:00Z: Running job: Node 26 tests"
FAILED = "2026-12-10 10:08:00Z: Job Node 26 tests completed with result: Failed"


def busy(job="Node 26 tests", minute=1, result=None):
    return {"phase": "busy", "job": job, "started": datetime(2026, 12, 10, 10, minute, tzinfo=UTC), "result": result}


class ParseLogTest(unittest.TestCase):
    def test_no_lines_is_starting(self):
        self.assertEqual(state.parse_log([]), {"phase": "starting", "job": None, "started": None, "result": None})

    def test_garbage_is_starting(self):
        self.assertEqual(state.parse_log(["garbage \x00 line"])["phase"], "starting")

    def test_listening_is_idle(self):
        self.assertEqual(state.parse_log([LISTENING])["phase"], "idle")

    def test_running_is_busy(self):
        parsed = state.parse_log([LISTENING, RUNNING])
        self.assertEqual(parsed["phase"], "busy")
        self.assertEqual(parsed["job"], "Node 26 tests")
        self.assertEqual(parsed["started"], datetime(2026, 12, 10, 10, 1, tzinfo=UTC))
        self.assertIsNone(parsed["result"])

    def test_completion_sets_result(self):
        self.assertEqual(state.parse_log([LISTENING, RUNNING, FAILED])["result"], "Failed")

    def test_listening_after_completion_is_idle_again(self):
        parsed = state.parse_log([RUNNING, FAILED, "2026-12-10 10:09:00Z: Listening for Jobs"])
        self.assertEqual((parsed["phase"], parsed["job"], parsed["result"]), ("idle", None, None))

    def test_job_name_is_kept_as_text(self):
        line = "2026-12-10 10:01:00Z: Running job: <img src=x onerror=alert(1)>"
        self.assertEqual(state.parse_log([line])["job"], "<img src=x onerror=alert(1)>")

    def test_job_name_with_the_marker_inside(self):
        line = "2026-12-10 10:01:00Z: Running job: a: Running job: b"
        self.assertEqual(state.parse_log([line])["job"], "a: Running job: b")

    def test_job_name_with_the_completion_words_is_still_running(self):
        # lib/workers.sh reads the same line the same way (tests/test_commands.sh).
        parsed = state.parse_log([LISTENING, "2026-12-10 10:01:00Z: Running job: Lint completed with result: ok"])
        self.assertEqual((parsed["phase"], parsed["job"], parsed["result"]), ("busy", "Lint completed with result: ok", None))

    def test_job_name_is_cut_at_120_characters(self):
        # The job controls its name; lib/workers.sh cuts it at 120 too.
        parsed = state.parse_log(["2026-12-10 10:01:00Z: Running job: " + "x" * 500])
        self.assertEqual(parsed["job"], "x" * 120)
        completed = state.parse_log(["2026-12-10 10:01:00Z: Running job: " + "x" * 500,
                                     "2026-12-10 10:08:00Z: Job " + "x" * 500 + " completed with result: Failed"])
        self.assertEqual((completed["job"], completed["result"]), ("x" * 120, "Failed"))


class StatsTest(unittest.TestCase):
    def test_cpu_cores_missing_is_zero(self):
        self.assertEqual(state.cpu_cores({}), 0.0)

    def test_cpu_cores_zero_system_delta_is_zero(self):
        sample = {"cpu_stats": {"cpu_usage": {"total_usage": 5}, "system_cpu_usage": 10, "online_cpus": 16},
                  "precpu_stats": {"cpu_usage": {"total_usage": 1}, "system_cpu_usage": 10}}
        self.assertEqual(state.cpu_cores(sample), 0.0)

    def test_cpu_cores_two_of_sixteen(self):
        sample = {"cpu_stats": {"cpu_usage": {"total_usage": 2_200_000_000}, "system_cpu_usage": 17_600_000_000,
                                "online_cpus": 16},
                  "precpu_stats": {"cpu_usage": {"total_usage": 2_000_000_000}, "system_cpu_usage": 16_000_000_000}}
        self.assertAlmostEqual(state.cpu_cores(sample), 2.0, delta=0.05)

    def test_memory_subtracts_inactive_file(self):
        self.assertEqual(state.memory_bytes({"memory_stats": {"usage": 100, "stats": {"inactive_file": 30}}}), 70)

    def test_memory_never_negative(self):
        self.assertEqual(state.memory_bytes({"memory_stats": {"usage": 10, "stats": {"inactive_file": 30}}}), 0)

    def test_host_memory(self):
        self.assertEqual(state.host_memory("MemTotal: 1000 kB\nMemAvailable: 400 kB\n"), (614400, 1024000))

    def test_host_cpu_percent(self):
        before = "cpu  100 0 100 800 0 0 0 0 0 0\ncpu0 1 0 1 8 0 0 0 0 0 0\n"
        after = "cpu  150 0 150 900 0 0 0 0 0 0\ncpu0 1 0 1 8 0 0 0 0 0 0\n"
        self.assertEqual(state.host_cpu_percent(before.splitlines()[0], after.splitlines()[0]), 50.0)
        self.assertEqual(state.host_cpu_count(after), 1)

    def test_host_cpu_percent_no_time_passed(self):
        self.assertEqual(state.host_cpu_percent("cpu  1 0 1 1 0 0 0 0", "cpu  1 0 1 1 0 0 0 0"), 0.0)


class LogFramingTest(unittest.TestCase):
    def test_demux_docker_frames(self):
        body = b"\x01\x00\x00\x00\x00\x00\x00\x06hello\n\x02\x00\x00\x00\x00\x00\x00\x04bye\n"
        self.assertEqual(state.log_lines(body), ["hello", "bye"])

    def test_plain_text_passes_through(self):
        self.assertEqual(state.log_lines(b"one\ntwo\n"), ["one", "two"])


class HistoryTest(unittest.TestCase):
    NOW = datetime(2026, 12, 10, 10, 8, tzinfo=UTC)

    def test_completion_is_recorded_once(self):
        history = state.History()
        history.observe("runner-1", busy(), self.NOW)
        history.observe("runner-1", busy(result="Failed"), self.NOW)
        history.observe("runner-1", busy(result="Failed"), self.NOW)
        self.assertEqual(history.items(), [{"slot": "runner-1", "job": "Node 26 tests", "result": "Failed", "seconds": 420}])

    def test_container_gone_is_unknown_once(self):
        history = state.History()
        history.observe("runner-1", busy(), self.NOW)
        history.observe("runner-1", None, self.NOW)
        history.observe("runner-1", None, self.NOW)
        self.assertEqual([i["result"] for i in history.items()], ["unknown"])

    def test_gone_after_recorded_completion_adds_nothing(self):
        history = state.History()
        history.observe("runner-1", busy(result="Succeeded"), self.NOW)
        history.observe("runner-1", None, self.NOW)
        self.assertEqual(len(history.items()), 1)

    def test_idle_slot_gone_adds_nothing(self):
        history = state.History()
        history.observe("runner-1", {"phase": "idle", "job": None, "started": None, "result": None}, self.NOW)
        history.observe("runner-1", None, self.NOW)
        self.assertEqual(history.items(), [])

    def test_twelve_jobs_keep_ten_newest_first(self):
        history = state.History()
        for n in range(12):
            history.observe("runner-1", busy(job=f"job {n}", minute=n, result="Succeeded"), self.NOW)
        items = history.items()
        self.assertEqual(len(items), 10)
        self.assertEqual([i["job"] for i in items][:2], ["job 11", "job 10"])


class FakeDocker:
    """Answers the calls the poller makes; the list responses carry what a real one does, a secret included."""

    def __init__(self, manager_status="Up 2 hours (healthy)", manager_log="", manager_created=1):
        secret = "/bin/run --jitconfig AAAASECRET"
        self.worker = {"Id": "a" * 64, "Names": ["/homerunner-1"], "State": "running",
                       "Status": "Up 5 minutes", "Created": 1, "Command": secret, "Labels": {"x": "y"}}
        self.manager = {"Id": "b" * 64, "Names": ["/homerunner-manager-1"], "State": "running",
                        "Status": manager_status, "Created": manager_created, "Command": secret}
        self.second = dict(self.worker, Id="c" * 64, Names=["/homerunner-2"])
        self.workers = [self.worker]
        self.manager_log = manager_log
        self.requested = []

    def list_containers(self, filters):
        self.requested.append(("list", filters))
        if "service" in json.dumps(filters):
            return [dict(self.manager)]
        return [dict(w) for w in self.workers]

    def stats(self, container_id):
        return {"cpu_stats": {"cpu_usage": {"total_usage": 2_000}, "system_cpu_usage": 2_000, "online_cpus": 4},
                "precpu_stats": {"cpu_usage": {"total_usage": 1_000}, "system_cpu_usage": 1_000},
                "memory_stats": {"usage": 1000, "limit": 7 * 2**30, "stats": {"inactive_file": 0}}}

    def logs(self, container_id):
        if container_id == "b" * 64:
            return self.manager_log.splitlines()
        return [LISTENING, RUNNING]


class PollerTest(unittest.TestCase):
    def poll(self, docker=None, env=None):
        poller = server.Poller(docker or FakeDocker(), {"HOMERUNNER_CPUS": "4"} if env is None else env,
                               read_host=lambda: ("cpu  1 0 1 1\ncpu0 1 0 1 1\n", "MemTotal: 1000 kB\nMemAvailable: 400 kB\n"),
                               clock=lambda: datetime(2026, 12, 10, 10, 8, tzinfo=UTC))
        poller.poll()
        return poller

    def test_worker_json_has_exactly_the_keys(self):
        current = self.poll().current()
        self.assertEqual(set(current), {"target", "manager", "manager_up_seconds", "stale", "draining", "limits", "runners", "host", "recent"})
        runner = current["runners"][0]
        self.assertEqual(set(runner), {"slot", "phase", "job", "job_seconds", "cpu_cores", "memory_bytes"})
        self.assertEqual((runner["slot"], runner["phase"], runner["job"], runner["job_seconds"]),
                         ("runner-1", "busy", "Node 26 tests", 420))
        self.assertEqual(current["limits"], {"cpus": 4, "memory_bytes": 7 * 2**30})
        self.assertEqual(set(current["host"]),
                         {"cpu_percent", "cpus", "memory_used_bytes", "memory_total_bytes"})
        self.assertEqual(current["manager"], "healthy")

    def test_target_comes_from_the_environment(self):
        env = {"HOMERUNNER_CPUS": "4", "HOMERUNNER_TARGET": "acme/demo"}
        self.assertEqual(self.poll(env=env).current()["target"], "acme/demo")
        self.assertEqual(self.poll(env={}).current()["target"], "")

    def test_target_is_kept_when_docker_is_unreachable(self):
        class Down(FakeDocker):
            def list_containers(self, filters):
                raise server.DockerError("no socket")
        env = {"HOMERUNNER_TARGET": "acme/demo"}
        self.assertEqual(self.poll(Down(), env).current()["target"], "acme/demo")
        self.assertEqual(server.Poller(Down(), env).current()["target"], "acme/demo")

    def test_homerunner_container_is_shown_as_a_runner(self):
        docker = FakeDocker()
        docker.workers = [dict(docker.worker, Names=["/homerunner-2"])]
        self.assertEqual([r["slot"] for r in self.poll(docker).current()["runners"]], ["runner-2"])
        self.assertEqual(state.slot_name({"Names": ["/homerunner-2"]}), "runner-2")

    def test_idle_runner_has_null_job(self):
        class Idle(FakeDocker):
            def logs(self, container_id):
                return [LISTENING]
        runner = self.poll(Idle()).current()["runners"][0]
        self.assertEqual((runner["phase"], runner["job"], runner["job_seconds"]), ("idle", None, None))

    def test_no_command_and_no_secret_leave_the_poller(self):
        poller = self.poll()
        everything = json.dumps(poller.current()) + json.dumps(poller.containers)
        self.assertNotIn("--jitconfig", everything)
        self.assertNotIn("AAAASECRET", everything)
        self.assertNotIn("Command", everything)
        self.assertNotIn("Labels", everything)

    def test_trim_container_keeps_five_fields(self):
        trimmed = state.trim_container(FakeDocker().worker)
        self.assertEqual(set(trimmed), {"Id", "Names", "State", "Status", "Created"})

    def test_manager_health_words(self):
        for status, word in [("Up 1 minute (healthy)", "healthy"), ("Up 1 minute (unhealthy)", "unhealthy"),
                             ("Up 3 seconds (health: starting)", "starting")]:
            self.assertEqual(self.poll(FakeDocker(manager_status=status)).current()["manager"], word)

    def test_stopped_manager(self):
        class NoManager(FakeDocker):
            def list_containers(self, filters):
                return [] if "service" in json.dumps(filters) else [dict(self.worker)]
        self.assertEqual(self.poll(NoManager()).current()["manager"], "stopped")

    def test_draining_follows_the_last_slots_line(self):
        draining = FakeDocker(manager_log="Slots: 2 (4 CPUs, 7 GiB each, X64).\nSlots: 0 (0 CPUs, 0 GiB each, X64).\n")
        self.assertTrue(self.poll(draining).current()["draining"])
        running = FakeDocker(manager_log="Slots: 0 (0 CPUs, 0 GiB each, X64).\nSlots: 2 (4 CPUs, 7 GiB each, X64).\n")
        self.assertFalse(self.poll(running).current()["draining"])

    def test_draining_reads_the_line_the_manager_really_prints(self):
        sys.path.insert(0, os.path.join(server.HERE, "..", "manager"))
        try:
            import manager
        finally:
            sys.path.pop(0)
        for slots, draining in (("0", True), ("1", False)):
            with mock.patch.dict(os.environ, {"HOMERUNNER_SLOTS": slots}, clear=True), \
                    redirect_stdout(io.StringIO()) as out:
                manager.build_slots(("acme", "web"))
            self.assertIs(state.is_draining(state.slots_line(out.getvalue().splitlines())), draining, out.getvalue())

    def test_draining_is_remembered_after_the_slots_line_leaves_the_log_tail(self):
        docker = FakeDocker(manager_log="Slots: 0 (0 CPUs, 0 GiB each, X64).\n")
        poller = self.poll(docker)
        self.assertTrue(poller.current()["draining"])
        docker.manager_log = "\n".join(f"homerunner-1: line {n}" for n in range(200))
        poller.poll()
        self.assertTrue(poller.current()["draining"])
        docker.manager_log = "Slots: 2 (4 CPUs, 7 GiB each, X64).\n"
        poller.poll()
        self.assertFalse(poller.current()["draining"])

    def test_a_new_manager_container_forgets_the_last_slots_line(self):
        docker = FakeDocker(manager_log="Slots: 0 (0 CPUs, 0 GiB each, X64).\n")
        poller = self.poll(docker)
        docker.manager["Id"] = "d" * 64  # up started a new manager; its log has no Slots line yet
        poller.poll()
        self.assertFalse(poller.current()["draining"])

    def test_docker_unreachable_says_stopped(self):
        class Down(FakeDocker):
            def list_containers(self, filters):
                raise server.DockerError("no socket")
        current = self.poll(Down()).current()
        self.assertEqual((current["manager"], current["runners"]), ("stopped", []))

    def test_missing_cpu_setting_is_null(self):
        self.assertIsNone(self.poll(env={}).current()["limits"]["cpus"])

    def test_manager_without_health_marker_is_starting(self):
        self.assertEqual(self.poll(FakeDocker(manager_status="Up 3 seconds")).current()["manager"], "starting")

    def test_manager_up_seconds(self):
        now = int(datetime(2026, 12, 10, 10, 8, tzinfo=UTC).timestamp())
        self.assertEqual(self.poll(FakeDocker(manager_created=now - 4320)).current()["manager_up_seconds"], 4320)

    def test_manager_up_seconds_null_when_stopped(self):
        class NoManager(FakeDocker):
            def list_containers(self, filters):
                return [] if "service" in json.dumps(filters) else [dict(self.worker)]
        self.assertIsNone(self.poll(NoManager()).current()["manager_up_seconds"])

    def test_bad_created_on_manager_keeps_runners(self):
        docker = FakeDocker(manager_created="not a number")
        current = self.poll(docker).current()
        self.assertEqual((current["manager"], current["manager_up_seconds"], len(current["runners"])), ("healthy", None, 1))

    def test_fresh_state_is_not_stale_and_fail_keeps_the_last_data(self):
        poller = self.poll()
        self.assertIs(poller.current()["stale"], False)
        before = poller.current()
        poller.fail()
        after = poller.current()
        self.assertIs(after["stale"], True)
        self.assertEqual({k: v for k, v in after.items() if k != "stale"}, {k: v for k, v in before.items() if k != "stale"})
        poller.poll()
        self.assertIs(poller.current()["stale"], False)

    def test_manager_logs_failure_only_clears_draining(self):
        class LogsFail(FakeDocker):
            def logs(self, container_id):
                if container_id == "b" * 64:
                    raise server.DockerError("404", status=404)
                return super().logs(container_id)
        current = self.poll(LogsFail()).current()
        self.assertEqual((current["manager"], current["draining"], len(current["runners"])), ("healthy", False, 1))

    def test_malformed_stats_skip_only_that_worker(self):
        class Malformed(FakeDocker):
            def stats(self, container_id):
                return [] if container_id == "c" * 64 else super().stats(container_id)
        docker = Malformed()
        docker.workers = [docker.worker, docker.second]
        current = self.poll(docker).current()
        self.assertEqual([r["slot"] for r in current["runners"]], ["runner-1"])
        self.assertEqual(current["manager"], "healthy")

    def test_missing_names_skip_only_that_worker(self):
        docker = FakeDocker()
        broken = dict(docker.second)
        del broken["Names"]
        docker.workers = [docker.worker, broken]
        self.assertEqual([r["slot"] for r in self.poll(docker).current()["runners"]], ["runner-1"])

    def test_host_read_failure_keeps_runners(self):
        def broken():
            raise OSError("no /proc")
        poller = server.Poller(FakeDocker(), {}, read_host=broken, clock=lambda: datetime(2026, 12, 10, 10, 8, tzinfo=UTC))
        poller.poll()
        self.assertEqual(len(poller.current()["runners"]), 1)


class TransientWorkerErrorTest(unittest.TestCase):
    """A worker call that fails for a moment must not turn into a recorded job."""

    class Flaky(FakeDocker):
        def __init__(self, error):
            super().__init__()
            self.error, self.mode = error, "running"

        def stats(self, container_id):
            if self.mode == "fail":
                raise self.error
            return super().stats(container_id)

        def logs(self, container_id):
            if container_id != "b" * 64 and self.mode == "done":
                return [LISTENING, RUNNING, FAILED]
            if container_id != "b" * 64 and self.mode == "fail":
                raise self.error
            return super().logs(container_id)

    def rounds(self, error):
        docker = self.Flaky(error)
        poller = server.Poller(docker, {}, read_host=lambda: ("cpu  1 0 1 1 0 0 0 0\ncpu0 1 0 1 1 0 0 0 0\n", "MemTotal: 1000 kB\nMemAvailable: 400 kB\n"),
                               clock=lambda: datetime(2026, 12, 10, 10, 8, tzinfo=UTC))
        poller.poll()
        docker.mode = "fail"
        poller.poll()
        during = (list(poller.current()["recent"]), poller.current()["manager"], len(poller.current()["runners"]))
        docker.mode = "done"
        poller.poll()
        return during, poller.current()["recent"]

    def test_500_and_timeout_record_nothing_then_the_real_result(self):
        for error in (server.DockerError("Docker answered 500", status=500), server.DockerError("timed out")):
            during, after = self.rounds(error)
            self.assertEqual(during, ([], "healthy", 0), error)
            self.assertEqual([i["result"] for i in after], ["Failed"], error)

    def test_404_means_gone_and_records_unknown_once(self):
        during, after = self.rounds(server.DockerError("Docker answered 404", status=404))
        self.assertEqual([i["result"] for i in during[0]], ["unknown"])
        self.assertEqual(len(after), 1)


class DockerAllowListTest(unittest.TestCase):
    def test_container_json_is_refused(self):
        docker = server.Docker("/nonexistent.sock")
        with self.assertRaises(server.DockerError):
            docker.get("/containers/" + "a" * 64 + "/json")

    def test_allowed_paths(self):
        for path in ["/containers/json?all=true&filters=%7B%7D",
                     "/containers/" + "a" * 64 + "/stats?stream=false",
                     "/containers/" + "a" * 64 + "/logs?stdout=1&stderr=1&tail=200&timestamps=0"]:
            self.assertTrue(server.allowed(path), path)


class PageTest(unittest.TestCase):
    PAGE = open(os.path.join(server.HERE, "index.html"), encoding="utf-8").read()

    def test_title_and_target_slot(self):
        self.assertIn("<title>homerunner</title>", self.PAGE)
        self.assertIn("<h1>homerunner</h1>", self.PAGE)
        self.assertIn('id="target"', self.PAGE)

    def test_target_is_written_as_text_not_markup(self):
        self.assertIn('getElementById("target").textContent = ', self.PAGE)
        for sink in ("innerHTML", "outerHTML", "insertAdjacentHTML", "document.write"):
            self.assertNotIn(sink, self.PAGE)

    def test_the_target_is_shown_as_typed_under_the_title(self):
        # Inside the eyebrow it was set in capitals and squeezed the header on a narrow screen.
        self.assertIn('<span class="eyebrow">Local runners</span>', self.PAGE)
        header = self.PAGE[self.PAGE.index("<header>"):self.PAGE.index("</header>")]
        target = re.search(r'<[^>]*id="target"[^>]*>', header).group(0)
        self.assertNotIn("eyebrow", target)
        self.assertLess(header.index("<h1>homerunner</h1>"), header.index(target))

    def test_a_script_in_the_target_is_served_as_json_not_html(self):
        script = "<script>alert(1)</script>"
        poller = server.Poller(FakeDocker(), {"HOMERUNNER_TARGET": script})
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        httpd = ThreadingHTTPServer(("127.0.0.1", port), server.make_handler(poller.current, b"", port))
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        self.addCleanup(connection.close)
        connection.request("GET", "/api/state")
        response = connection.getresponse()
        body = response.read()
        self.assertEqual(response.status, 200)
        self.assertEqual(response.getheader("Content-Type"), "application/json")
        self.assertEqual(response.getheader("X-Content-Type-Options"), "nosniff")
        self.assertEqual(json.loads(body)["target"], script)


class HttpTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            cls.port = probe.getsockname()[1]
        cls.httpd = ThreadingHTTPServer(
            ("127.0.0.1", cls.port), server.make_handler(lambda: {"manager": "healthy"}, b"<html>page</html>", cls.port))
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def request(self, path, method="GET", host="default"):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            connection.putrequest(method, path, skip_host=True)
            if host == "default":
                host = f"127.0.0.1:{self.port}"
            if host is not None:
                connection.putheader("Host", host)
            connection.putheader("Content-Length", "0")
            connection.endheaders()
            response = connection.getresponse()
            return response.status, response.read()
        finally:
            connection.close()

    def test_page_and_state(self):
        self.assertEqual(self.request("/"), (200, b"<html>page</html>"))
        status, body = self.request("/api/state")
        self.assertEqual((status, json.loads(body)), (200, {"manager": "healthy"}))

    def test_other_path_is_404(self):
        self.assertEqual(self.request("/x")[0], 404)

    def test_every_other_method_is_405(self):
        for method in ("POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "TRACE", "CONNECT", "FOO"):
            self.assertEqual(self.request("/api/state", method)[0], 405, method)

    def test_allowed_hosts(self):
        for host in (f"127.0.0.1:{self.port}", f"localhost:{self.port}"):
            self.assertEqual(self.request("/api/state", host=host)[0], 200, host)

    def test_other_hosts_are_403(self):
        for host in (f"evil.example:{self.port}", "127.0.0.1", f"127.0.0.1:{self.port + 1}", None):
            self.assertEqual(self.request("/api/state", host=host)[0], 403, host)
        self.assertEqual(self.request("/api/state", "POST", host="evil.example")[0], 403)


if __name__ == "__main__":
    unittest.main()
