"""Tests for the runner manager: no network, no Docker; fakes record the calls."""
import io
import json
import os
import unittest
import urllib.error
from contextlib import redirect_stdout
from unittest import mock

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
                         ("homerunner", "root", ["RUNNER_ALLOW_RUNASROOT=1"], 4096, "HOMERUNNER_SLOTS"))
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
        self.assertEqual(c["Entrypoint"], ["/home/runner/run.sh"])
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
        self.body = json.dumps(payload).encode()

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


class ImageDocker:
    def __init__(self, pull_fails=False, lookup_fails=False):
        self.pull_fails, self.lookup_fails, self.calls = pull_fails, lookup_fails, []

    def request(self, method, path, data=None, missing=False, stream=False):
        self.calls.append((method, path))
        if method == "POST":
            if self.pull_fails:
                raise Failure("Docker request failed (HTTP 404); no replacement launched.")
            return None
        if self.lookup_fails:
            raise Failure("Docker request failed (HTTP 404); no replacement launched.")
        return {"Id": "sha256:feed"}


class ResolveImage(unittest.TestCase):
    def test_pull_ok(self):
        docker = ImageDocker()
        self.assertEqual(resolve_image(docker, IMAGE, True), "sha256:feed")
        self.assertEqual([c[0] for c in docker.calls], ["POST", "GET"])

    def test_pull_fails_local_copy(self):
        docker = ImageDocker(pull_fails=True)
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(resolve_image(docker, IMAGE, True), "sha256:feed")
        self.assertIn("Worker image pull failed; using the local copy.", out.getvalue())

    def test_pull_fails_no_local_copy(self):
        docker = ImageDocker(pull_fails=True, lookup_fails=True)
        with self.assertRaises(Failure) as caught:
            resolve_image(docker, IMAGE, True)
        self.assertEqual(str(caught.exception), "Worker image pull failed.")

    def test_refresh_without_fallback_fails(self):
        docker = ImageDocker(pull_fails=True)
        with self.assertRaises(Failure) as caught:
            resolve_image(docker, IMAGE, True, fallback=False)
        self.assertEqual(str(caught.exception), "Worker image pull failed.")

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
