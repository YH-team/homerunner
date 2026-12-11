"""Tests for the runner manager: no network, no Docker; fakes record the calls."""
import io
import itertools
import json
import os
import signal
import tempfile
import unittest
import urllib.error
import urllib.parse
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

import manager
from manager import (ARCH, Failure, GitHub, Pool, Slot, api_base, build_slots, cgroup_parent,
                     image_reference, isolation_problems, owned_runner_name, parse_labels, parse_target,
                     resolve_image, startup_image, worker_config)

POOL_LABEL = "io.github.yh-team.homerunner.pool"
NAME_LABEL = "io.github.yh-team.homerunner.runner-name"
IMAGE_LABEL = "io.github.yh-team.homerunner.runner-image"
IMAGE = "ghcr.io/actions/actions-runner:latest"
HEX = "0123456789abcdef" * 2


def slots_with(env, target=("acme", "web")):
    with mock.patch.dict(os.environ, env, clear=True), redirect_stdout(io.StringIO()) as out:
        return build_slots(target), out.getvalue()


class Target(unittest.TestCase):
    def test_org(self):
        self.assertEqual(parse_target("Acme"), ("acme", None))

    def test_repo(self):
        self.assertEqual(parse_target("Acme/Web.App"), ("acme", "web.app"))

    def test_non_ascii_rejected_before_lowercasing(self):
        with self.assertRaises(Failure):
            parse_target("\u212acme")  # Kelvin sign lowercases to "k"

    def test_bad(self):
        for bad in ("", "a/b/c", "-x", "a/", "/b", "a b", "a/..", "a/.", "x" * 40, "a/" + "r" * 101):
            with self.assertRaises(Failure):
                parse_target(bad)

    def test_api_base(self):
        self.assertEqual(api_base("acme", None), "https://api.github.com/orgs/acme/actions")
        self.assertEqual(api_base("acme", "web"), "https://api.github.com/repos/acme/web/actions")


class Labels(unittest.TestCase):
    def test_default(self):
        self.assertEqual(parse_labels(""), ["homerunner"])

    def test_clean(self):
        self.assertEqual(parse_labels(" gpu, ,gpu,self-hosted, Fast_1 "), ["gpu", "Fast_1"])

    def test_duplicates_ignore_case_keep_first(self):
        self.assertEqual(parse_labels("gpu,GPU,Fast,fast"), ["gpu", "Fast"])

    def test_reserved_dropped_any_case(self):
        self.assertEqual(parse_labels("Linux,X64,ARM64,Self-Hosted,gpu"), ["gpu"])

    def test_bad(self):
        for bad in ("a b", "a;b", "x" * 65, ",".join(f"l{i}" for i in range(11))):
            with self.assertRaises(Failure) as caught:
                parse_labels(bad)
            self.assertIn("HOMERUNNER_LABELS", str(caught.exception))
            self.assertNotIn(bad, str(caught.exception))


class BuildSlots(unittest.TestCase):
    def test_default(self):
        (active, retired), out = slots_with({"HOMERUNNER_LABELS": "gpu"})
        self.assertEqual((len(active), len(retired)), (1, 7))
        slot = active[0]
        self.assertEqual(slot.name, "homerunner-1")
        self.assertEqual(slot.owner, "acme/web")
        self.assertEqual(slot.owner_key, POOL_LABEL)
        self.assertEqual(slot.labels, ["self-hosted", "Linux", ARCH, "gpu"])
        self.assertEqual((slot.network, slot.user, slot.env, slot.pids, slot.setting),
                         ("homerunner", "root", ["RUNNER_ALLOW_RUNASROOT=1", "ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=0"], 4096, "HOMERUNNER_SLOTS"))
        self.assertEqual(retired[0].name, "homerunner-2")
        self.assertIn(f"GiB each, {ARCH}).", out)

    def test_zero(self):
        (active, retired), out = slots_with({"HOMERUNNER_SLOTS": "0"})
        self.assertEqual((len(active), len(retired)), (0, 8))
        self.assertIn(f"Slots: 0 (0 CPUs, 0 GiB each, {ARCH}).", out)

    def test_printed_line(self):
        _, out = slots_with({"HOMERUNNER_SLOTS": "2", "HOMERUNNER_CPUS": "1", "HOMERUNNER_MEMORY_GIB": "3"})
        self.assertIn(f"Slots: 2 (1 CPUs, 3 GiB each, {ARCH}).", out)

    def test_bad_slots_never_names_value(self):
        for bad in ("9", "-1", "two"):
            with self.assertRaises(Failure) as caught:
                slots_with({"HOMERUNNER_SLOTS": bad})
            self.assertIn("HOMERUNNER_SLOTS", str(caught.exception))
            self.assertNotIn(bad, str(caught.exception))

    def test_cpus_capped_at_host(self):
        with mock.patch("os.cpu_count", return_value=2):
            (active, _), out = slots_with({"HOMERUNNER_CPUS": "64"})
        self.assertEqual(active[0].cpus, 2)
        self.assertIn("above this host's 2 CPUs", out)

    def test_org_owner_value(self):
        (active, _), _ = slots_with({}, ("acme", None))
        self.assertEqual(active[0].owner, "acme")


class CgroupParent(unittest.TestCase):
    def check(self, value):
        with mock.patch.dict(os.environ, {"HOMERUNNER_CGROUP_PARENT": value}, clear=True):
            return cgroup_parent()

    def test_unset(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertIsNone(cgroup_parent())

    def test_ok(self):
        self.assertEqual(self.check("homerunner.slice"), "homerunner.slice")

    def test_bad(self):
        for bad in ("a/b.slice", "x", "a" * 129 + ".slice"):
            with self.assertRaises(Failure) as caught:
                self.check(bad)
            self.assertNotIn(bad, str(caught.exception))


def make_slot(**over):
    values = dict(name="homerunner-1", owner_key=POOL_LABEL, owner="acme/web", network="homerunner",
                  labels=["self-hosted", "Linux", ARCH, "homerunner"], user="root",
                  env=["RUNNER_ALLOW_RUNASROOT=1"], cpus=2, memory_gib=4, pids=4096,
                  setting="HOMERUNNER_SLOTS")
    values.update(over)
    return Slot(**values)


def inspected(config, state="running"):
    """What Docker reports for a worker made from worker_config."""
    return {"Id": "abc", "State": {"Status": state, "ExitCode": 0}, "Mounts": [],
            "Config": {k: config.get(k) for k in ("Entrypoint", "Cmd", "User", "Env", "Labels")},
            "HostConfig": config["HostConfig"]}


class WorkerConfig(unittest.TestCase):
    def setUp(self):
        self.slot = make_slot()
        self.config = worker_config(self.slot, IMAGE, "CFG", self.slot.name + "-" + HEX, None)

    def test_fields(self):
        c, host = self.config, self.config["HostConfig"]
        # A shell that lets root use sudo, then hands over to run.sh with the arguments.
        self.assertEqual(c["Entrypoint"][:2], ["/bin/sh", "-c"])
        self.assertEqual(c["Entrypoint"][3], "run.sh")
        self.assertIn("NOPASSWD", c["Entrypoint"][2])
        self.assertTrue(c["Entrypoint"][2].endswith('exec /home/runner/run.sh "$@"'))
        self.assertNotIn("CFG", c["Entrypoint"][2])
        self.assertEqual(c["Cmd"], ["--jitconfig", "CFG"])
        self.assertEqual(c["User"], "root")
        self.assertIn("RUNNER_ALLOW_RUNASROOT=1", c["Env"])
        self.assertEqual(c["WorkingDir"], "/home/runner")
        self.assertIn("no-new-privileges:true", host["SecurityOpt"])
        self.assertEqual(host["CapDrop"], ["NET_RAW"])
        self.assertEqual(host["NetworkMode"], "homerunner")
        self.assertEqual(host["RestartPolicy"], {"Name": "no"})
        self.assertEqual(host["Memory"], 4 * 1024 ** 3)
        self.assertEqual(host["MemorySwap"], host["Memory"])
        self.assertEqual(host["NanoCpus"], 2 * 10 ** 9)
        self.assertEqual(host["PidsLimit"], 4096)
        self.assertNotIn("Binds", host)
        self.assertNotIn("Privileged", host)
        self.assertNotIn("CgroupParent", host)
        self.assertEqual(c["Labels"], {POOL_LABEL: "acme/web", NAME_LABEL: self.slot.name + "-" + HEX,
                                       IMAGE_LABEL: IMAGE})

    def test_cgroup_parent(self):
        config = worker_config(self.slot, IMAGE, "CFG", "n", "homerunner.slice")
        self.assertEqual(config["HostConfig"]["CgroupParent"], "homerunner.slice")

    def test_isolation_clean(self):
        self.assertEqual(isolation_problems(self.slot, inspected(self.config)), [])

    def test_isolation_problems_named(self):
        def broken(name):
            worker = inspected(self.config)
            if name == "mounts":
                worker["Mounts"] = [{"Source": "/"}]
            elif name == "privileged":
                worker["HostConfig"] = dict(worker["HostConfig"], Privileged=True)
            else:
                worker["Config"] = dict(worker["Config"], Env=["RUNNER_ALLOW_RUNASROOT=1", "HOMERUNNER_TOKEN=x"])
            return worker
        for name in ("mounts", "privileged", "credential env"):
            self.assertEqual(isolation_problems(self.slot, broken(name)), [name])


class OwnedName(unittest.TestCase):
    def test_ok(self):
        slot = make_slot()
        config = worker_config(slot, IMAGE, "CFG", slot.name + "-" + HEX, None)
        self.assertEqual(owned_runner_name(slot, inspected(config)), slot.name + "-" + HEX)

    def test_missing_or_foreign_label(self):
        slot = make_slot()
        name = slot.name + "-" + HEX
        for labels in ({}, {NAME_LABEL: name}, {POOL_LABEL: "other/web", NAME_LABEL: name}):
            with self.assertRaises(Failure):
                owned_runner_name(slot, {"Config": {"Labels": labels}})


class FakeResponse:
    def __init__(self, payload):
        self.body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False

    def read(self, _=-1):
        return self.body


class GitHubTests(unittest.TestCase):
    def run_jit(self, base, group_name):
        calls = []

        def fake(request, timeout=None):
            calls.append((request.get_method(), request.full_url,
                          json.loads(request.data) if request.data else None, request.headers))
            if "/runner-groups" in request.full_url:
                return FakeResponse({"runner_groups": [{"id": 3, "name": "Other"}, {"id": 7, "name": "Default"}]})
            return FakeResponse({"encoded_jit_config": "abc", "runner": {"id": 5}})

        github = GitHub("tok", base, group_name)
        with mock.patch("urllib.request.urlopen", fake):
            result = github.jit_config(make_slot(), "n")
            github.jit_config(make_slot(), "n2")
        return result, calls

    def test_repository(self):
        result, calls = self.run_jit(api_base("acme", "web"), None)
        self.assertEqual(result, ("abc", 5))
        self.assertTrue(all("/runner-groups" not in url for _, url, _, _ in calls))
        method, url, body, headers = calls[0]
        self.assertEqual((method, url), ("POST", "https://api.github.com/repos/acme/web/actions/runners/generate-jitconfig"))
        self.assertEqual(body["runner_group_id"], 1)
        self.assertEqual(headers["User-agent"], "homerunner")

    def test_organization_looks_group_up_once(self):
        _, calls = self.run_jit(api_base("acme", None), "Default")
        lookups = [c for c in calls if "/runner-groups" in c[1]]
        self.assertEqual(len(lookups), 1)
        self.assertEqual(lookups[0][1], "https://api.github.com/orgs/acme/actions/runner-groups?per_page=100")
        posts = [c for c in calls if c[0] == "POST"]
        self.assertEqual([p[2]["runner_group_id"] for p in posts], [7, 7])

    def test_rejection_message(self):
        def fake(request, timeout=None):
            raise urllib.error.HTTPError(request.full_url, 401, "no", {}, None)
        with mock.patch("urllib.request.urlopen", fake):
            with self.assertRaises(Failure) as caught:
                GitHub("tok", api_base("a", None), "Default").request("GET", "/runners")
        self.assertEqual(str(caught.exception),
                         "GitHub runner API rejected request (HTTP 401); check manager credential/access.")
        self.assertNotIn("tok", str(caught.exception))


class RunnerAPI:
    """GitHub's runner list, 100 a page as GitHub.remove asks for them, and its DELETE answer (an HTTP code)."""

    def __init__(self, runners, delete_code=204):
        self.runners, self.delete_code, self.calls, self.errors = runners, delete_code, [], []

    def __call__(self, request, timeout=None):
        method, url = request.get_method(), request.full_url
        self.calls.append((method, url))
        if method == "DELETE":
            if self.delete_code >= 400:
                self.errors.append(urllib.error.HTTPError(url, self.delete_code, "no", {}, io.BytesIO(b"")))
                raise self.errors[-1]
            return FakeResponse(b"")
        page = int(urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)["page"][0])
        return FakeResponse({"total_count": len(self.runners), "runners": self.runners[(page - 1) * 100:page * 100]})

    def deletes(self):
        return [url for method, url in self.calls if method == "DELETE"]

    def pages(self):
        return [url for method, url in self.calls if method == "GET"]


BASE = api_base("acme", "web")


class RemoveTests(unittest.TestCase):
    """GitHub.remove decides whether a registration (and so a worker) goes: these are its decisions."""

    def setUp(self):
        self.slot = make_slot()
        self.name = self.slot.name + "-" + HEX

    def runner(self, runner_id=7, name=None, **changes):
        record = {"id": runner_id, "name": name or self.name, "os": "Linux", "status": "online", "busy": False,
                  "ephemeral": True,
                  "labels": [{"id": n, "name": label, "type": "custom"} for n, label in enumerate(self.slot.labels)]}
        record.update(changes)
        return record

    def remove(self, runners, idle_only=False, delete_code=204):
        api = RunnerAPI(runners, delete_code)
        self.addCleanup(lambda: [error.close() for error in api.errors])
        with mock.patch("urllib.request.urlopen", api):
            result = GitHub("tok", BASE, None).remove(self.slot, self.name, idle_only=idle_only)
        return result, api

    def refused(self, runners, message, idle_only=False):
        api = RunnerAPI(runners)
        with mock.patch("urllib.request.urlopen", api), self.assertRaises(Failure) as caught:
            GitHub("tok", BASE, None).remove(self.slot, self.name, idle_only=idle_only)
        self.assertEqual(str(caught.exception), message)
        self.assertEqual(api.deletes(), [], "nothing is deleted after a refusal")

    def test_idle_runner_is_deleted(self):
        result, api = self.remove([self.runner(name="homerunner-2-" + HEX, runner_id=3), self.runner()], idle_only=True)
        self.assertIs(result, True)
        self.assertEqual(api.pages(), [BASE + "/runners?per_page=100&page=1"])
        self.assertEqual(api.deletes(), [BASE + "/runners/7"])

    def test_busy_runner_is_kept_when_idle_only(self):
        result, api = self.remove([self.runner(busy=True)], idle_only=True)
        self.assertIsNone(result)
        self.assertEqual(api.deletes(), [])

    def test_runner_without_busy_is_kept_when_idle_only(self):
        record = self.runner()
        del record["busy"]
        for busy in ({}, {"busy": None}, {"busy": "false"}, {"busy": 0}):
            result, api = self.remove([dict(record, **busy)], idle_only=True)
            self.assertIsNone(result, busy)
            self.assertEqual(api.deletes(), [], busy)

    def test_without_idle_only_a_listed_runner_is_deleted_whatever_busy_says(self):
        # The worker has exited; GitHub answers 422 while it still counts the runner as running a job.
        result, api = self.remove([self.runner(busy=True)])
        self.assertIs(result, True)
        self.assertEqual(api.deletes(), [BASE + "/runners/7"])

    def test_unlisted_runner_is_false_and_nothing_is_deleted(self):
        for idle_only in (False, True):
            result, api = self.remove([self.runner(name="homerunner-1-" + "f" * 32)], idle_only=idle_only)
            self.assertIs(result, False)
            self.assertEqual(api.deletes(), [])

    def test_duplicate_names_are_refused(self):
        for idle_only in (False, True):
            self.refused([self.runner(runner_id=7), self.runner(runner_id=8)],
                         "Duplicate owned runner names; operator review required.", idle_only)

    def test_unexpected_labels_are_refused(self):
        labels = self.runner()["labels"]
        for changed in (labels[:-1], labels + [{"id": 9, "name": "extra", "type": "custom"}],
                        labels[:-1] + [{"id": 9, "name": "other", "type": "custom"}], []):
            self.refused([self.runner(labels=changed)],
                         "Runner ownership/configuration conflict: unexpected labels; registration retained.")

    def test_labels_are_compared_without_case(self):
        # GitHub's labels ignore case: it may return an existing label's casing for the one configured.
        self.slot = make_slot(labels=["self-hosted", "Linux", ARCH, "gpu"])
        returned = [{"id": n, "name": label, "type": "custom"}
                    for n, label in enumerate(["self-hosted", "linux", ARCH.lower(), "GPU"])]
        result, api = self.remove([self.runner(labels=returned)], idle_only=True)
        self.assertIs(result, True)
        self.assertEqual(api.deletes(), [BASE + "/runners/7"])

    def test_a_label_without_a_name_is_unexpected(self):
        labels = self.runner()["labels"][:-1] + [{"id": 9}]
        self.refused([self.runner(labels=labels)],
                     "Runner ownership/configuration conflict: unexpected labels; registration retained.")

    def test_a_runner_that_is_not_ephemeral_is_refused(self):
        self.refused([self.runner(ephemeral=False)],
                     "Runner ownership/configuration conflict: invalid ephemeral metadata; registration retained.")

    def test_a_runner_without_ephemeral_is_deleted(self):
        record = self.runner()
        del record["ephemeral"]
        result, api = self.remove([record])
        self.assertIs(result, True)
        self.assertEqual(api.deletes(), [BASE + "/runners/7"])

    def test_a_runner_id_that_is_not_a_number_is_refused(self):
        self.refused([self.runner(runner_id="7")],
                     "Runner ownership/configuration conflict: invalid runner ID; registration retained.")

    def test_a_full_page_asks_for_the_next(self):
        others = [self.runner(runner_id=100 + n, name=f"other-{n}") for n in range(100)]
        result, api = self.remove(others + [self.runner()], idle_only=True)
        self.assertIs(result, True)
        self.assertEqual(api.pages(), [BASE + "/runners?per_page=100&page=1", BASE + "/runners?per_page=100&page=2"])
        self.assertEqual(api.deletes(), [BASE + "/runners/7"])

    def test_exactly_100_runners_ask_for_an_empty_second_page(self):
        others = [self.runner(runner_id=100 + n, name=f"other-{n}") for n in range(100)]
        result, api = self.remove(others)
        self.assertIs(result, False)
        self.assertEqual(len(api.pages()), 2)

    def test_a_short_page_is_the_last(self):
        others = [self.runner(runner_id=100 + n, name=f"other-{n}") for n in range(99)]
        _, api = self.remove(others)
        self.assertEqual(len(api.pages()), 1)

    def test_malformed_inventory_is_refused(self):
        def answer(request, timeout=None):
            return FakeResponse({"runners": {"id": 7}})
        with mock.patch("urllib.request.urlopen", answer), self.assertRaises(Failure) as caught:
            GitHub("tok", BASE, None).remove(self.slot, self.name)
        self.assertEqual(str(caught.exception), "Malformed GitHub runner inventory.")

    def test_delete_404_counts_as_gone(self):
        result, api = self.remove([self.runner()], idle_only=True, delete_code=404)
        self.assertIs(result, True)
        self.assertEqual(api.deletes(), [BASE + "/runners/7"])

    def test_delete_422_is_a_failure_with_its_message(self):
        api = RunnerAPI([self.runner()], delete_code=422)
        self.addCleanup(lambda: [error.close() for error in api.errors])
        with mock.patch("urllib.request.urlopen", api), self.assertRaises(Failure) as caught:
            GitHub("tok", BASE, None).remove(self.slot, self.name)
        self.assertEqual(str(caught.exception),
                         "GitHub refused to delete a runner (HTTP 422), usually one running a job; retrying.")


class FakeGitHub:
    def __init__(self, remove_result=True):
        self.calls, self.remove_result = [], remove_result

    def jit_config(self, slot, name):
        self.calls.append(("jit", name))
        return "CFG", 42

    def delete(self, runner_id):
        self.calls.append(("delete", runner_id))

    def remove(self, slot, name, idle_only=False):
        self.calls.append(("remove", name, idle_only))
        return self.remove_result


class FakeDocker:
    def __init__(self, worker=None, fail_create=False):
        self.worker, self.fail_create, self.calls = worker, fail_create, []

    def request(self, method, path, data=None, missing=False, stream=False):
        self.calls.append((method, path))
        if method == "GET" and path.startswith("/containers/"):
            return self.worker
        if method == "POST" and path.startswith("/containers/create"):
            if self.fail_create:
                raise Failure("Docker request failed (HTTP 500); no replacement launched.")
            return {"Id": "newid"}
        return {}


class PoolTests(unittest.TestCase):
    def setUp(self):
        self.slot = make_slot()
        self.name = self.slot.name + "-" + HEX
        self.config = worker_config(self.slot, IMAGE, "CFG", self.name, None)

    def worker(self, state, exit_code=0):
        worker = inspected(self.config, state)
        worker["State"]["ExitCode"] = exit_code
        return worker

    def pool(self, docker, github):
        return Pool(docker, github, IMAGE, None)

    def test_step_creates_and_starts(self):
        docker, github = FakeDocker(), FakeGitHub()
        with redirect_stdout(io.StringIO()) as out:
            self.pool(docker, github).step(self.slot)
        self.assertEqual([c[0] for c in github.calls], ["jit"])
        paths = [c for c in docker.calls if c[0] == "POST"]
        self.assertTrue(paths[0][1].startswith("/containers/create?name=homerunner-1"))
        self.assertEqual(paths[1], ("POST", "/containers/newid/start"))
        self.assertIn("homerunner-1: started a fresh one-job worker.", out.getvalue())

    def test_failed_create_deletes_registration(self):
        docker, github = FakeDocker(fail_create=True), FakeGitHub()
        with self.assertRaises(Failure):
            self.pool(docker, github).step(self.slot)
        self.assertEqual(github.calls[-1], ("delete", 42))

    def test_exited_removes_registration_and_container(self):
        docker, github = FakeDocker(self.worker("exited")), FakeGitHub()
        with redirect_stdout(io.StringIO()):
            self.pool(docker, github).step(self.slot)
        self.assertEqual(github.calls, [("remove", self.name, False)])
        self.assertIn(("DELETE", "/containers/abc?v=true"), docker.calls)

    def test_retire_busy_worker_is_left(self):
        docker, github = FakeDocker(self.worker("running")), FakeGitHub(remove_result=None)
        self.assertEqual(self.pool(docker, github).retire(self.slot), 60)
        self.assertEqual(github.calls, [("remove", self.name, True)])
        self.assertFalse([c for c in docker.calls if c[0] == "DELETE"])

    def test_retire_idle_worker_goes(self):
        docker, github = FakeDocker(self.worker("running")), FakeGitHub(remove_result=True)
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(self.pool(docker, github).retire(self.slot), 300)
        self.assertIn(("DELETE", "/containers/abc?v=true&force=true"), docker.calls)
        self.assertIn("homerunner-1: removed its worker; HOMERUNNER_SLOTS no longer includes this slot.",
                      out.getvalue())


class NetworkDocker:
    """Answers GET /networks/<name> with the given network (None: there is none), records every call."""

    def __init__(self, network):
        self.network, self.calls = network, []

    def request(self, method, path, data=None, missing=False, stream=False):
        self.calls.append((method, path, data, missing))
        return self.network if method == "GET" else {}


class NetworkTests(unittest.TestCase):
    """Pool.network uses the workers' network only when the manager made it, as it makes it."""

    OURS = {"Name": "homerunner", "Driver": "bridge", "Internal": False, "Labels": {POOL_LABEL: "acme/web"},
            "Options": {"com.docker.network.bridge.enable_icc": "false"}}
    CONFLICT = "homerunner network ownership/configuration conflict; operator review required."

    def check(self, network):
        docker = NetworkDocker(network)
        Pool(docker, FakeGitHub(), IMAGE, None).network(make_slot())
        return docker.calls

    def test_missing_network_is_created_ours(self):
        calls = self.check(None)
        self.assertEqual(calls[0], ("GET", "/networks/homerunner", None, True))
        self.assertEqual(calls[1:], [("POST", "/networks/create", {
            "Name": "homerunner", "Driver": "bridge", "Labels": {POOL_LABEL: "acme/web"},
            "Options": {"com.docker.network.bridge.enable_icc": "false"}}, False)])

    def test_our_network_is_used(self):
        self.assertEqual([c[0] for c in self.check(dict(self.OURS))], ["GET"])

    def test_conflicts_are_refused_and_nothing_is_created(self):
        icc = "com.docker.network.bridge.enable_icc"
        for name, network in [
            ("no labels", dict(self.OURS, Labels={})),
            ("only someone else's label", dict(self.OURS, Labels={"other": "x"})),
            ("another target's label", dict(self.OURS, Labels={POOL_LABEL: "other/web"})),
            ("not a bridge", dict(self.OURS, Driver="macvlan")),
            ("internal", dict(self.OURS, Internal=True)),
            ("traffic between containers allowed", dict(self.OURS, Options={icc: "true"})),
            ("traffic between containers not set", dict(self.OURS, Options={})),
        ]:
            docker = NetworkDocker(network)
            with self.assertRaises(Failure) as caught:
                Pool(docker, FakeGitHub(), IMAGE, None).network(make_slot())
            self.assertEqual(str(caught.exception), self.CONFLICT, name)
            self.assertEqual([c[0] for c in docker.calls], ["GET"], name)


class MainDocker:
    """Docker as main() meets it: no container yet, our network, one image."""

    def __init__(self):
        self.calls = []

    def request(self, method, path, data=None, missing=False, stream=False):
        self.calls.append((method, path))
        if method == "GET" and path.startswith("/networks/"):
            return dict(NetworkTests.OURS)
        if method == "GET" and path.startswith("/containers/"):
            return None
        if method == "POST" and path.startswith("/containers/create"):
            return {"Id": "newid"}
        if method == "GET" and path.startswith("/images/"):
            return {"Id": "sha256:feed"}
        return None

    def image_calls(self):
        return [call for call in self.calls if call[1].startswith("/images/")]


class MainTests(unittest.TestCase):
    """main() wiring: one pass of its loop, then the stop signal. Each clock reading is more than the refresh
    period after the last, so a refresh is due at every check."""

    def run_main(self, env):
        docker, made, handlers = MainDocker(), [], {}

        def github(token, base, group_name):
            made.append((token, base, group_name))
            return FakeGitHub()

        def sleep(_):
            handlers[signal.SIGTERM]()  # the first pass is the last

        clock = itertools.count(0, manager.REPULL_SECONDS + 1)
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(manager, "Docker", lambda: docker), \
                mock.patch.object(manager, "GitHub", github), \
                mock.patch.object(manager, "HEARTBEAT", Path(tmp) / "heartbeat"), \
                mock.patch.object(manager.signal, "signal", handlers.__setitem__), \
                mock.patch.object(manager.time, "sleep", sleep), \
                mock.patch.object(manager.time, "monotonic", lambda: next(clock)), \
                redirect_stdout(io.StringIO()) as out:
            manager.main()
            left = dict(os.environ)
        return docker, made, left, out.getvalue()

    def test_missing_token(self):
        for env in ({}, {"HOMERUNNER_TOKEN": "", "HOMERUNNER_TARGET": "acme/web"}):
            with mock.patch.dict(os.environ, env, clear=True), \
                    mock.patch.object(manager, "Docker", side_effect=AssertionError("no Docker call")), \
                    self.assertRaises(Failure) as caught:
                manager.main()
            self.assertEqual(str(caught.exception), "Set HOMERUNNER_TOKEN.")

    def test_token_is_taken_out_of_the_environment(self):
        _, made, left, _ = self.run_main({"HOMERUNNER_TOKEN": "tok", "HOMERUNNER_TARGET": "acme/web",
                                          "HOMERUNNER_SLOTS": "0"})
        self.assertNotIn("HOMERUNNER_TOKEN", left)
        self.assertEqual(made[0][0], "tok")

    def test_repository_target_has_no_group_name(self):
        _, made, _, _ = self.run_main({"HOMERUNNER_TOKEN": "tok", "HOMERUNNER_TARGET": "Acme/Web",
                                       "HOMERUNNER_RUNNER_GROUP": "Ops", "HOMERUNNER_SLOTS": "0"})
        self.assertEqual(made, [("tok", "https://api.github.com/repos/acme/web/actions", None)])

    def test_organization_target_uses_the_group_or_default(self):
        _, made, _, _ = self.run_main({"HOMERUNNER_TOKEN": "tok", "HOMERUNNER_TARGET": "acme",
                                       "HOMERUNNER_RUNNER_GROUP": "Ops", "HOMERUNNER_SLOTS": "0"})
        self.assertEqual(made, [("tok", "https://api.github.com/orgs/acme/actions", "Ops")])
        _, made, _, _ = self.run_main({"HOMERUNNER_TOKEN": "tok", "HOMERUNNER_TARGET": "acme", "HOMERUNNER_SLOTS": "0"})
        self.assertEqual(made[0][2], "Default")

    def test_zero_slots_make_no_image_request_even_when_a_refresh_is_due(self):
        docker, _, _, out = self.run_main({"HOMERUNNER_TOKEN": "tok", "HOMERUNNER_TARGET": "acme/web",
                                           "HOMERUNNER_SLOTS": "0"})
        self.assertEqual(docker.image_calls(), [])
        # The pass did run: every slot was looked at, to retire its worker.
        self.assertEqual(sorted(path for method, path in docker.calls if path.startswith("/containers/")),
                         sorted(f"/containers/homerunner-{n}/json" for n in range(1, 9)))
        self.assertIn(f"Slots: 0 (0 CPUs, 0 GiB each, {ARCH}).", out)
        self.assertTrue(out.endswith("Manager stopped; active one-job workers finish, then exit. "
                                     "Restart adopts/cleans them.\n"))

    def test_a_bad_image_name_does_not_block_a_drain(self):
        docker, _, _, out = self.run_main({"HOMERUNNER_TOKEN": "tok", "HOMERUNNER_TARGET": "acme/web",
                                           "HOMERUNNER_SLOTS": "0", "HOMERUNNER_IMAGE": "a b"})
        self.assertEqual(docker.image_calls(), [])
        self.assertIn("Manager stopped;", out)

    def test_a_bad_image_name_stops_a_manager_with_slots(self):
        with self.assertRaises(Failure) as caught:
            self.run_main({"HOMERUNNER_TOKEN": "tok", "HOMERUNNER_TARGET": "acme/web",
                           "HOMERUNNER_SLOTS": "1", "HOMERUNNER_IMAGE": "a b"})
        self.assertEqual(str(caught.exception), "Set HOMERUNNER_IMAGE to an image name.")

    def test_with_a_slot_the_due_refresh_pulls_again(self):
        docker, _, _, _ = self.run_main({"HOMERUNNER_TOKEN": "tok", "HOMERUNNER_TARGET": "acme/web",
                                         "HOMERUNNER_SLOTS": "1"})
        quoted = urllib.parse.quote(IMAGE, safe="")
        pull, lookup = ("POST", "/images/create?fromImage=" + quoted), ("GET", "/images/" + quoted + "/json")
        self.assertEqual(docker.image_calls(), [pull, lookup, pull, lookup])  # at start, then the refresh
        self.assertIn(("POST", "/containers/create?name=homerunner-1"), docker.calls)


class ImageReference(unittest.TestCase):
    def test_unchanged_with_tag_or_digest(self):
        for text in (IMAGE, "localhost:5000/repo:v1", "repo:tag", "repo@sha256:abc"):
            self.assertEqual(image_reference(text), text)

    def test_latest_appended_without_tag(self):
        self.assertEqual(image_reference("repo"), "repo:latest")
        self.assertEqual(image_reference("localhost:5000/repo"), "localhost:5000/repo:latest")

    def test_bad(self):
        for text in ("", "   ", "a b", "repo;rm", "repo\n"):
            with self.assertRaises(Failure) as caught:
                image_reference(text)
            self.assertEqual(str(caught.exception), "Set HOMERUNNER_IMAGE to an image name.")


PULL_REASON = "Docker request failed (HTTP 404); no replacement launched."


class ImageDocker:
    def __init__(self, pull_fails=False, lookup_fails=False, pull_reason=PULL_REASON):
        self.pull_fails, self.lookup_fails, self.pull_reason, self.calls = pull_fails, lookup_fails, pull_reason, []

    def request(self, method, path, data=None, missing=False, stream=False):
        self.calls.append((method, path))
        if method == "POST":
            if self.pull_fails:
                raise Failure(self.pull_reason)
            return None
        if self.lookup_fails:
            raise Failure("Docker request failed (HTTP 404); no replacement launched.")
        return {"Id": "sha256:feed"}


QUOTED = urllib.parse.quote(IMAGE, safe="")
PULL, LOOKUP = ("POST", "/images/create?fromImage=" + QUOTED), ("GET", "/images/" + QUOTED + "/json")


class ResolveImage(unittest.TestCase):
    def test_pull_ok(self):
        docker = ImageDocker()
        self.assertEqual(resolve_image(docker, IMAGE, True), "sha256:feed")
        self.assertEqual(docker.calls, [PULL, LOOKUP])

    def test_pull_fails_local_copy(self):
        docker = ImageDocker(pull_fails=True)
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(resolve_image(docker, IMAGE, True), "sha256:feed")
        self.assertIn("Worker image pull failed; using the local copy.", out.getvalue())
        self.assertEqual(docker.calls, [PULL, LOOKUP])  # the pull is tried first; the local copy only after it fails

    def test_pull_fails_no_local_copy(self):
        docker = ImageDocker(pull_fails=True, lookup_fails=True)
        with self.assertRaises(Failure) as caught:
            resolve_image(docker, IMAGE, True)
        self.assertEqual(str(caught.exception), "Worker image pull failed.")
        self.assertEqual(docker.calls, [PULL, LOOKUP])

    def test_refresh_without_fallback_fails(self):
        docker = ImageDocker(pull_fails=True)
        with self.assertRaises(Failure) as caught:
            resolve_image(docker, IMAGE, True, fallback=False)
        self.assertEqual(str(caught.exception), "Worker image pull failed.")
        self.assertEqual(docker.calls, [PULL])  # a failed refresh never falls back on the local copy

    def test_a_failed_pull_says_why_first(self):
        # The reason (a fixed text) on its own line, then the line the shell matches exactly, as the last.
        for fallback in (True, False):
            docker = ImageDocker(pull_fails=True, lookup_fails=True)
            with redirect_stdout(io.StringIO()) as out, self.assertRaises(Failure) as caught:
                resolve_image(docker, IMAGE, True, fallback=fallback)
            self.assertEqual(out.getvalue(), PULL_REASON + "\n", fallback)
            self.assertEqual(str(caught.exception), "Worker image pull failed.", fallback)

    def test_a_failed_pull_with_a_local_copy_says_why_first(self):
        docker = ImageDocker(pull_fails=True)
        with redirect_stdout(io.StringIO()) as out:
            resolve_image(docker, IMAGE, True)
        self.assertEqual(out.getvalue(), PULL_REASON + "\nWorker image pull failed; using the local copy.\n")

    def test_a_pull_error_from_the_registry_is_not_said_twice(self):
        docker = ImageDocker(pull_fails=True, lookup_fails=True, pull_reason="Worker image pull failed.")
        with redirect_stdout(io.StringIO()) as out, self.assertRaises(Failure):
            resolve_image(docker, IMAGE, True)
        self.assertEqual(out.getvalue(), "")

    def test_lookup_only(self):
        docker = ImageDocker()
        self.assertEqual(resolve_image(docker, IMAGE, False), "sha256:feed")
        self.assertEqual([c[0] for c in docker.calls], ["GET"])

    def test_no_active_slots_makes_no_image_request(self):
        docker = ImageDocker(pull_fails=True, lookup_fails=True)
        self.assertIsNone(startup_image(docker, IMAGE, []))
        self.assertEqual(docker.calls, [])

    def test_active_slots_resolve(self):
        docker = ImageDocker()
        self.assertEqual(startup_image(docker, IMAGE, [make_slot()]), "sha256:feed")

    def test_pool_retires_without_an_image(self):
        slot = make_slot()
        worker = inspected(worker_config(slot, IMAGE, "CFG", slot.name + "-" + HEX, None), "exited")
        docker, github = FakeDocker(worker), FakeGitHub()
        with redirect_stdout(io.StringIO()):
            Pool(docker, github, None, None).retire(slot)
        self.assertIn(("DELETE", "/containers/abc?v=true"), docker.calls)


if __name__ == "__main__":
    unittest.main()
