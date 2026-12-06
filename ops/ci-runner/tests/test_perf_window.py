"""perf_window.py with a fake docker, systemctl, GitHub API, /proc and clock: nothing real runs, nothing sleeps."""
import contextlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import perf_window as pw  # noqa: E402
import slot  # noqa: E402

PERF = "aird-host-perf"


class Host:
    """A fake host. containers: {name: (slot, has_worker)}; runners: {name: id}; busy_runners: names GitHub refuses
    to deregister; fail: {command prefix as a space-joined string: stderr} makes that command fail."""

    def __init__(self, containers=None, runners=None, busy_runners=(), fail=None, systemctl_active="inactive"):
        self.containers = dict(containers or {})
        self.runners = dict(runners if runners is not None else {n: i + 1 for i, n in enumerate(self.containers)})
        self.busy_runners = set(busy_runners)
        self.fail = dict(fail or {})
        self.calls = []
        self.api_calls = []
        self.variables = {"CI_PR_RUNNER": "hosted"}
        self.var_calls = []
        self.fail_variables = False
        self.now = 0.0
        self.on_sleep = None
        self.active = systemctl_active

    def run(self, argv, **_):
        self.calls.append(list(argv))
        cmd = " ".join(argv)
        for prefix, err in self.fail.items():
            if cmd.startswith(prefix):
                return subprocess.CompletedProcess(argv, 1, "", err)
        out = ""
        if argv[:2] == ["docker", "ps"]:
            out = "".join(f"{n} {s}\n" for n, (s, _) in self.containers.items())
        elif argv[:2] == ["docker", "top"]:
            if argv[2] not in self.containers:
                return subprocess.CompletedProcess(argv, 1, "", f"Error response from daemon: No such container: {argv[2]}")
            out = "UID PID CMD\nrunner 1 Runner.Listener\n" + ("runner 2 Runner.Worker\n" if self.containers[argv[2]][1] else "")
        elif argv[:3] == ["docker", "rm", "-f"]:
            if argv[3] not in self.containers:
                return subprocess.CompletedProcess(argv, 1, "", f"Error: No such container: {argv[3]}")
            del self.containers[argv[3]]
        elif argv[:2] == ["docker", "inspect"]:
            out = "abc123def456\n"
        elif argv[:2] == ["systemctl", "is-active"]:
            out = self.active + "\n"
        elif argv[:2] == ["systemctl", "start"]:
            self.active = "active"
        elif argv[:2] == ["systemctl", "stop"]:
            self.active = "inactive"
        return subprocess.CompletedProcess(argv, 0, out, "")

    def api(self, method, path, token, body=None):
        if "/actions/variables/" in path:
            self.var_calls.append((method, body and body["value"], token))
            if self.fail_variables:
                raise slot.SlotError(f"GitHub {method} {path} failed: HTTP 403 Forbidden")
            name = path.rsplit("/", 1)[1]
            if method == "PATCH":
                self.variables[name] = body["value"]
                return {}
            return {"name": name, "value": self.variables[name]}
        self.api_calls.append((method, path))
        if method == "GET":
            return {"runners": [{"id": i, "name": n} for n, i in self.runners.items()]}
        rid = int(path.rsplit("/", 1)[1])
        name = next(n for n, i in self.runners.items() if i == rid)
        if name in self.busy_runners:
            raise slot.SlotError(f"GitHub DELETE {path} failed: HTTP 422 Unprocessable Entity")
        del self.runners[name]
        return {}

    def clock(self):
        return self.now

    def sleep(self, s):
        self.now += s
        if self.on_sleep:
            self.on_sleep(self)

    def cmds(self, prefix):
        return [c for c in self.calls if c[: len(prefix)] == prefix]


class Quiet:
    """A sampler that reports a quiet (or a busy) host, and records what it was asked."""

    def __init__(self, util=1.0, foreign=None):
        self.util, self.foreign, self.asked = util, foreign or {}, []

    def sample(self, cpus, seconds, exclude=()):
        self.asked.append((list(cpus), seconds, exclude))
        return {"util_pct": self.util, "foreign_cores": round(sum(self.foreign.values()), 2), "foreign": dict(self.foreign)}


class Base(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.state, self.run_dir = self.tmp / "state", self.tmp / "run"
        self.state.mkdir()
        (self.state / "gh-token").write_text("ghp_fake\n")
        (self.state / "gh-token").chmod(0o600)
        cpu = self.tmp / "cpu"
        for c in (18, 19):
            (cpu / f"cpu{c}" / "cpufreq").mkdir(parents=True)
            (cpu / f"cpu{c}" / "cpufreq" / "scaling_governor").write_text("performance\n")
        (self.tmp / "intel_pstate").mkdir()
        (self.tmp / "intel_pstate" / "no_turbo").write_text("0\n")
        self.cpu = cpu

    def opts(self, cmd="start", *extra):
        return pw.parse([cmd, "--state", str(self.state), "--run-dir", str(self.run_dir), "--perf-slot-name", PERF,
                         "--cpuset", "18-19", "--sys-cpu", str(self.cpu), *extra])

    def window(self, host, cmd="start", sampler=None, free=500.0, extra=()):
        return pw.Window(self.opts(cmd, *extra), run=host.run, clock=host.clock, sleep=host.sleep, api=host.api,
                         sampler=sampler or Quiet(), free=lambda p: free)

    def go(self, w, method="start"):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = getattr(w, method)()
        return rc, buf.getvalue()

    def pr_paused(self):
        return (self.run_dir / "PAUSE-PR").exists()


class StartTest(Base):
    def test_quiet_host_pauses_pr_slots_and_starts_the_perf_unit(self):
        host = Host()
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertTrue(self.pr_paused(), "the PR slots stay paused while the perf slot runs")
        self.assertFalse((self.run_dir / "PAUSE-PERF").exists())
        self.assertEqual(host.cmds(["systemctl", "start"]), [["systemctl", "start", pw.UNIT]])
        facts = json.loads((self.state / "perf61k" / "work" / "window.json").read_text())
        self.assertEqual((facts["governors"], facts["no_turbo"], facts["cpus"]), (["performance"], "0", 2))
        self.assertEqual((self.state / "perf61k" / "consecutive-skips").read_text().strip(), "0")

    def test_the_pause_file_is_under_run_not_in_the_state_directory(self):
        self.go(self.window(Host()))
        self.assertFalse((self.state / "PAUSE-PR").exists(), "a file in the state dir would survive a reboot")
        self.assertTrue((self.run_dir / "PAUSE-PR").exists())

    def test_the_settle_wait_comes_before_the_first_look_at_docker(self):
        host = Host()
        order = []
        orig = host.run
        host.run = lambda argv, **kw: (order.append(("docker", host.now)), orig(argv, **kw))[1] if argv[0] == "docker" else orig(argv, **kw)
        self.go(self.window(host))
        self.assertGreaterEqual(order[0][1], 45, "docker ps ran before one slot round had passed")

    def test_an_idle_runner_is_deregistered_before_its_container_is_removed(self):
        host = Host({"pr1": ("aird-host-1", False)})
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertEqual(host.api_calls, [("GET", f"/repos/{slot.REPO}/actions/runners?per_page=100&page=1"),
                                          ("DELETE", f"/repos/{slot.REPO}/actions/runners/1")])
        self.assertEqual(host.cmds(["docker", "rm", "-f"]), [["docker", "rm", "-f", "pr1"]])
        self.assertNotIn("pr1", host.containers)

    def test_a_job_assigned_between_top_and_rm_is_not_killed(self):
        # docker top said idle, but GitHub refuses to deregister the runner (it has a job): busy, never removed.
        host = Host({"pr1": ("aird-host-1", False)}, busy_runners={"pr1"})
        rc, out = self.go(self.window(host))
        self.assertIn("SKIP the night", out)
        self.assertEqual(host.cmds(["docker", "rm"]), [], "a runner that has a job must not be removed")
        self.assertIn("PR job in pr1", out)

    def test_a_worker_that_started_after_the_deregistration_is_not_removed(self):
        host = Host({"pr1": ("aird-host-1", False)})
        tops = []
        orig = host.run

        def run(argv, **kw):
            if argv[:2] == ["docker", "top"]:
                tops.append(1)
                if len(tops) == 2:  # the re-check after deregistering: a Worker is there now
                    host.containers["pr1"] = ("aird-host-1", True)
            return orig(argv, **kw)
        host.run = run
        rc, out = self.go(self.window(host))
        self.assertEqual(host.cmds(["docker", "rm"]), [])

    def test_a_running_job_is_waited_for_never_killed(self):
        host = Host({"pr2": ("aird-host-2", True)})
        removed_while_busy = []

        def finish(h):
            removed_while_busy.extend(h.cmds(["docker", "rm", "-f", "pr2"]))
            h.containers["pr2"] = ("aird-host-2", False)
        host.on_sleep = finish
        rc, _ = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertEqual(removed_while_busy, [])
        self.assertEqual(host.cmds(["systemctl", "start"]), [["systemctl", "start", pw.UNIT]])

    def test_a_container_that_vanishes_between_ps_and_top_is_gone_not_an_error(self):
        host = Host({"pr1": ("aird-host-1", False)})
        orig = host.run

        def run(argv, **kw):
            if argv[:2] == ["docker", "ps"]:
                r = orig(argv, **kw)
                host.containers.pop("pr1", None)  # the job ended and --rm removed it right after the listing
                return r
            return orig(argv, **kw)
        host.run = run
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertEqual(host.cmds(["systemctl", "start"]), [["systemctl", "start", pw.UNIT]])

    def test_a_container_that_vanishes_before_rm_is_gone_not_an_error(self):
        host = Host({"pr1": ("aird-host-1", False)})
        orig = host.api

        def api(method, path, token, body=None):
            r = orig(method, path, token, body)
            if method == "DELETE":
                host.containers.pop("pr1", None)
            return r
        host.api = api
        rc, _ = self.go(self.window(host))
        self.assertEqual(rc, 0)

    def test_the_cache_warm_up_is_waited_for_never_removed(self):
        host = Host({"aird-warm-1796": ("", False)})
        gone_at = []

        def finish(h):
            if h.now >= 600:
                h.containers.clear()
                gone_at.append(h.now)
        host.on_sleep = finish
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertEqual(host.cmds(["docker", "rm"]), [])
        self.assertEqual(host.api_calls, [], "the warm-up has no runner to deregister")
        self.assertTrue(gone_at)
        self.assertIn("the cache warm-up", out)

    def test_a_busy_pr_job_at_the_deadline_skips_the_night_and_resumes_the_pr_slots(self):
        host = Host({"pr2": ("aird-host-2", True)})
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertIn("SKIP the night", out)
        self.assertEqual(host.cmds(["systemctl", "start"]), [])
        self.assertEqual(host.cmds(["docker", "rm"]), [])
        self.assertFalse(self.pr_paused())
        self.assertGreaterEqual(host.now, 3600)

    def test_cpu_use_on_the_perf_cpus_skips_the_night(self):
        host = Host()
        rc, out = self.go(self.window(host, sampler=Quiet(util=55.0)))
        self.assertIn("55.0% busy", out)
        self.assertEqual(host.cmds(["systemctl", "start"]), [])
        self.assertFalse(self.pr_paused())

    def test_a_foreign_process_allowed_on_the_perf_cpus_is_named(self):
        host = Host()
        rc, out = self.go(self.window(host, sampler=Quiet(util=2.0, foreign={"nativelink": 3.2, "java": 0.8})))
        self.assertIn("nativelink 3.2", out)
        self.assertEqual(host.cmds(["systemctl", "start"]), [])

    def test_the_cpu_sample_watches_the_perf_cpus_for_the_configured_time(self):
        q = Quiet()
        self.go(self.window(Host(), sampler=q))
        self.assertEqual(q.asked[0][:2], ([18, 19], 30))

    def test_a_full_disk_skips_the_night_at_once(self):
        host = Host()
        rc, out = self.go(self.window(host, free=12.0))
        self.assertIn("only 12.0 GB free", out)
        self.assertEqual(host.now, 0)
        self.assertFalse(self.pr_paused())

    def test_a_hand_pause_skips_the_night(self):
        (self.state / "PAUSE").write_text("")
        host = Host()
        rc, out = self.go(self.window(host))
        self.assertIn("paused by hand", out)
        self.assertEqual(host.calls, [])

    def test_the_governor_is_reported_never_changed(self):
        (self.cpu / "cpu18" / "cpufreq" / "scaling_governor").write_text("powersave\n")
        host = Host()
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertIn("WARNING: cpufreq governor", out)
        self.assertEqual(host.cmds(["cpupower"]), [])
        self.assertEqual((self.cpu / "cpu18" / "cpufreq" / "scaling_governor").read_text(), "powersave\n")


class SkipAlertTest(Base):
    def test_consecutive_skips_alert_and_a_started_night_resets(self):
        busy = lambda: Host({"pr2": ("aird-host-2", True)})  # noqa: E731
        rc1, out1 = self.go(self.window(busy()))
        self.assertEqual(rc1, 0)
        self.assertNotIn("ALERT", out1)
        rc2, out2 = self.go(self.window(busy()))
        self.assertEqual(rc2, 3, "the second skip in a row fails the unit")
        self.assertIn("<3>perf_window: ALERT: 2 nights in a row skipped", out2)
        self.assertIn("slots resumed", out2.lower() + "slots resumed")
        rc3, _ = self.go(self.window(Host()))
        self.assertEqual((rc3, (self.state / "perf61k" / "consecutive-skips").read_text().strip()), (0, "0"))
        rc4, out4 = self.go(self.window(busy()))
        self.assertEqual((rc4, "ALERT" in out4), (0, False))
        self.assertTrue((self.state / "perf61k" / "last-skip.txt").exists())


class EveryFailurePathResumesThePrSlots(Base):
    def assert_resumed(self):
        self.assertFalse(self.pr_paused(), "PAUSE-PR was left behind: the PR slots stay drained")

    def test_docker_ps_failing_during_the_drain(self):
        host = Host(fail={"docker ps": "Cannot connect to the Docker daemon"})
        with self.assertRaisesRegex(pw.WindowError, "docker ps"):
            self.go(self.window(host))
        self.assert_resumed()

    def test_docker_rm_failing_for_a_real_reason(self):
        host = Host({"pr1": ("aird-host-1", False)}, fail={"docker rm": "permission denied"})
        with self.assertRaisesRegex(pw.WindowError, "permission denied"):
            self.go(self.window(host))
        self.assert_resumed()

    def test_the_github_api_failing(self):
        host = Host({"pr1": ("aird-host-1", False)})
        host.api = lambda *a, **k: (_ for _ in ()).throw(slot.SlotError("GitHub GET failed: HTTP 502"))
        with self.assertRaisesRegex(slot.SlotError, "HTTP 502"):
            self.go(self.window(host))
        self.assert_resumed()

    def test_writing_window_json_failing_after_a_good_drain(self):
        host = Host()
        w = self.window(host)
        (self.state / "perf61k").mkdir()
        (self.state / "perf61k" / "work").write_text("a file where the directory should be\n")
        with self.assertRaises(OSError):
            self.go(w)
        self.assert_resumed()
        self.assertEqual(host.cmds(["systemctl", "start"]), [])

    def test_systemctl_start_failing(self):
        host = Host(fail={"systemctl start": "unit not found"})
        with self.assertRaisesRegex(pw.WindowError, "systemctl start"):
            self.go(self.window(host))
        self.assert_resumed()

    def test_a_sigterm_during_the_wait(self):
        host = Host({"pr2": ("aird-host-2", True)})

        def term(h):
            raise SystemExit(143)  # what the SIGTERM handler does
        host.on_sleep = term
        with self.assertRaises(SystemExit):
            self.go(self.window(host))
        self.assert_resumed()

    def test_an_error_is_counted_as_a_skipped_night(self):
        host = Host(fail={"docker ps": "boom"})
        with self.assertRaises(pw.WindowError):
            self.go(self.window(host))
        self.assertEqual((self.state / "perf61k" / "consecutive-skips").read_text().strip(), "1")

    def test_guard_resumes_unless_the_perf_unit_runs(self):
        self.run_dir.mkdir()
        (self.run_dir / "PAUSE-PR").write_text("")
        self.go(self.window(Host(systemctl_active="active"), cmd="guard"), "guard")
        self.assertTrue(self.pr_paused(), "the perf unit runs: the PR slots stay paused")
        self.go(self.window(Host(systemctl_active="inactive"), cmd="guard"), "guard")
        self.assert_resumed()


class HardeningTest(Base):
    """The round-3 findings of L4 on #154."""

    def test_a_sigterm_right_after_systemctl_start_keeps_the_pr_slots_paused(self):
        host = Host()
        orig = host.run

        def run(argv, **kw):
            r = orig(argv, **kw)
            if argv[:2] == ["systemctl", "start"]:
                raise SystemExit(143)  # the signal lands after start returned, before `ready` is set
            return r
        host.run = run
        with self.assertRaises(SystemExit):
            self.go(self.window(host))
        self.assertEqual(host.active, "active")
        self.assertTrue(self.pr_paused(), "the perf unit runs: resuming the PR slots now would share the CPUs")

    def test_a_failed_systemctl_start_still_resumes(self):
        host = Host(fail={"systemctl start": "nope"})
        with self.assertRaises(pw.WindowError):
            self.go(self.window(host))
        self.assertFalse(self.pr_paused())

    def test_the_guard_treats_activating_as_running(self):
        for state, paused in (("active", True), ("activating", True), ("reloading", True),
                              ("inactive", False), ("failed", False), ("deactivating", False)):
            self.run_dir.mkdir(exist_ok=True)
            (self.run_dir / "PAUSE-PR").write_text("")
            self.go(self.window(Host(systemctl_active=state), cmd="guard"), "guard")
            self.assertEqual(self.pr_paused(), paused, state)

    def test_stop_deregisters_the_idle_perf_runner_before_stopping_the_unit(self):
        host = Host({"perfjob": (PERF, False)})
        self.run_dir.mkdir(exist_ok=True)
        order = []
        orig_api, orig_run = host.api, host.run
        host.api = lambda m, p, t, b=None: (order.append(m), orig_api(m, p, t, b))[1]
        host.run = lambda argv, **kw: (order.append(" ".join(argv[:2])), orig_run(argv, **kw))[1]
        self.go(self.window(host, "stop"), "stop")
        self.assertLess(order.index("DELETE"), order.index("systemctl stop"))
        self.assertEqual(host.runners, {})

    def test_a_perf_job_assigned_between_top_and_stop_is_waited_for_not_killed(self):
        host = Host({"perfjob": (PERF, False)}, busy_runners={"perfjob"})
        stopped_while_busy = []

        def finish(h):
            if h.now >= 400:
                h.busy_runners.clear()
            stopped_while_busy.extend(h.cmds(["systemctl", "stop"]))
        host.on_sleep = finish
        self.run_dir.mkdir(exist_ok=True)
        self.go(self.window(host, "stop"), "stop")
        self.assertEqual(stopped_while_busy, [], "GitHub refused the deregistration (422): a job is assigned")
        self.assertGreaterEqual(host.now, 400)

    def test_stop_waits_one_slot_round_before_it_looks(self):
        host = Host()
        self.run_dir.mkdir(exist_ok=True)
        self.go(self.window(host, "stop"), "stop")
        first_docker = next(i for i, c in enumerate(host.calls) if c[0] == "docker")
        self.assertGreaterEqual(host.now, 45)

    def test_runners_are_listed_across_all_pages(self):
        host = Host({"pr1": ("aird-host-1", False)}, runners={})
        host.runners = {f"other-{i}": i + 1000 for i in range(230)}
        host.runners["pr1"] = 5
        pages = []

        def api(method, path, token, body=None):
            if method == "GET":
                n = int(path.rsplit("page=", 1)[1])
                pages.append(n)
                items = [{"id": i, "name": nm} for nm, i in host.runners.items()]
                return {"runners": items[(n - 1) * 100: n * 100]}
            return Host.api(host, method, path, token, body)
        host.api = api
        w = self.window(host)
        self.assertTrue(w.deregister("pr1"), "the runner on page 3 was not found")
        self.assertEqual(pages, [1, 2, 3])
        self.assertNotIn("pr1", host.runners)

    def test_a_corrupt_skip_counter_counts_from_zero_and_says_so(self):
        (self.state / "perf61k").mkdir()
        (self.state / "perf61k" / "consecutive-skips").write_text("two\n")
        host = Host({"pr2": ("aird-host-2", True)})
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertIn("is not a number", out)
        self.assertEqual((self.state / "perf61k" / "consecutive-skips").read_text().strip(), "1")


class RotationTest(Base):
    def test_last_nights_samples_are_rotated_before_the_unit_starts(self):
        work = self.state / "perf61k" / "work"
        work.mkdir(parents=True)
        (work / "cpu-samples.jsonl").write_text('{"t": 1, "job_container": true}\n')
        host = Host()
        order = []
        orig = host.run
        host.run = lambda argv, **kw: (order.append((argv[:2], (work / "cpu-samples.jsonl").exists())), orig(argv, **kw))[1]
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertIn("rotated the previous night's CPU samples", out)
        rotated = sorted(work.glob("cpu-samples.2*.jsonl"))
        self.assertEqual(len(rotated), 1)
        self.assertEqual(rotated[0].read_text(), '{"t": 1, "job_container": true}\n')
        start = next(o for o in order if o[0] == ["systemctl", "start"])
        self.assertFalse(start[1], "tonight's file must not exist (hold last night's lines) when the unit starts")

    def test_window_json_carries_the_start_epoch_for_the_gate(self):
        self.go(self.window(Host()))
        facts = json.loads((self.state / "perf61k" / "work" / "window.json").read_text())
        self.assertGreater(facts["started_epoch"], 1_700_000_000)

    def test_only_two_weeks_of_rotated_files_are_kept(self):
        work = self.state / "perf61k" / "work"
        work.mkdir(parents=True)
        for i in range(20):
            (work / f"cpu-samples.20261{i // 10}{i % 10:01d}T000000.jsonl").write_text("x\n")
        (work / "cpu-samples.jsonl").write_text("y\n")
        self.go(self.window(Host()))
        self.assertLessEqual(len(list(work.glob("cpu-samples.2*.jsonl"))), 14)


class StopTest(Base):
    def setUp(self):
        super().setUp()
        self.run_dir.mkdir()
        (self.run_dir / "PAUSE-PR").write_text("")

    def test_stop_waits_for_the_running_job_then_stops_and_resumes(self):
        host = Host({"perfjob": (PERF, True)})
        host.on_sleep = lambda h: h.containers.update(perfjob=(PERF, False)) if h.now >= 300 else None
        rc, out = self.go(self.window(host, "stop"), "stop")
        self.assertTrue((self.run_dir / "PAUSE-PERF").exists())
        self.assertNotIn("HARD STOP", out)
        self.assertEqual(host.cmds(["systemctl", "stop"]), [["systemctl", "stop", pw.UNIT]])
        self.assertFalse(self.pr_paused())
        self.assertGreaterEqual(host.now, 300)

    def test_an_overrunning_job_is_hard_stopped_at_the_grace(self):
        host = Host({"perfjob": (PERF, True)})
        rc, out = self.go(self.window(host, "stop", extra=["--grace-seconds", "600"]), "stop")
        self.assertIn("HARD STOP", out)
        self.assertEqual(host.now, 645, "one settle (45 s) plus the 600 s grace")
        self.assertEqual(host.cmds(["systemctl", "stop"]), [["systemctl", "stop", pw.UNIT]])
        self.assertFalse(self.pr_paused())

    def test_a_failure_while_waiting_still_stops_the_unit_and_resumes(self):
        host = Host({"perfjob": (PERF, True)}, fail={"docker ps": "daemon gone"})
        with self.assertRaisesRegex(pw.WindowError, "docker ps"):
            self.go(self.window(host, "stop"), "stop")
        self.assertEqual(host.cmds(["systemctl", "stop"]), [["systemctl", "stop", pw.UNIT]], "the perf unit must not keep running")
        self.assertFalse(self.pr_paused())

    def test_a_sigterm_while_waiting_stops_the_unit_and_resumes(self):
        host = Host({"perfjob": (PERF, True)})

        def term(h):
            raise SystemExit(143)
        host.on_sleep = term
        with self.assertRaises(SystemExit):
            self.go(self.window(host, "stop"), "stop")
        self.assertEqual(host.cmds(["systemctl", "stop"]), [["systemctl", "stop", pw.UNIT]])
        self.assertFalse(self.pr_paused())

    def test_systemctl_stop_failing_still_resumes(self):
        host = Host(fail={"systemctl stop": "busy"})
        with self.assertRaisesRegex(pw.WindowError, "systemctl stop"):
            self.go(self.window(host, "stop"), "stop")
        self.assertFalse(self.pr_paused())

    def test_the_perf_slots_own_container_is_not_a_pr_job_in_the_drain(self):
        host = Host({"perfjob": (PERF, True), "pr1": ("aird-host-1", False)})
        self.assertEqual(self.window(host).container_blockers(), [])


class SamplerTest(Base):
    def make_proc(self, root, util_busy, procs):
        """Write a fake /proc: cpu18 and cpu19 counters and processes {pid: (comm, allowed, ticks, cgroup)}."""
        root.mkdir(exist_ok=True)
        (root / "stat").write_text("cpu  0 0 0 0 0 0 0 0\n" + "".join(
            f"cpu{c} {b} 0 0 {i} 0 0 0 0\n" for c, (b, i) in zip((18, 19), util_busy)))
        for pid, (comm, allowed, ticks, cg) in procs.items():
            d = root / str(pid)
            d.mkdir(exist_ok=True)
            (d / "status").write_text(f"Name:\t{comm}\nCpus_allowed_list:\t{allowed}\n")
            (d / "cgroup").write_text(cg)
            (d / "stat").write_text(f"{pid} ({comm}) S 1 1 1 0 -1 0 0 0 0 0 {ticks} 0 0 0 20 0 1 0 1 0 0\n")

    def test_per_cpu_use_and_the_foreign_processes(self):
        root = self.tmp / "proc"
        procs0 = {10: ("nativelink", "0-55", 0, "0::/system"), 11: ("pinned", "0-3", 0, "0::/x"),
                  12: ("perfjob", "18-19", 0, "0::/docker/abc123def456/job")}
        self.make_proc(root, ((0, 1000), (0, 1000)), procs0)
        s = pw.ProcSampler(root, sleep=lambda secs: self.make_proc(root, ((600, 1400), (400, 1600)), {
            10: ("nativelink", "0-55", 600, "0::/system"), 11: ("pinned", "0-3", 9000, "0::/x"),
            12: ("perfjob", "18-19", 3000, "0::/docker/abc123def456/job")}))
        r = s.sample([18, 19], 10, exclude=("abc123def456",))
        self.assertEqual(r["util_pct"], 50.0)
        self.assertEqual(r["foreign"], {"nativelink": 0.6}, "a process that cannot run on the perf CPUs, or is the job, is not foreign")
        self.assertEqual(r["foreign_cores"], 0.6)

    def test_the_sampler_command_writes_one_line_per_interval_next_to_window_json(self):
        host = Host({"perfjob": (PERF, True)})
        q = Quiet(util=40.0, foreign={"x": 0.7})
        w = self.window(host, "sample", sampler=q, extra=["--interval", "5"])
        w.sample_loop(ticks=2)
        lines = [json.loads(ln) for ln in (self.state / "perf61k" / "work" / "cpu-samples.jsonl").read_text().splitlines()]
        self.assertEqual(len(lines), 2)
        self.assertEqual((lines[0]["util_pct"], lines[0]["foreign_cores"], lines[0]["job_container"]), (40.0, 0.7, True))
        self.assertEqual(q.asked[0][2], ("abc123def456",), "the job's own container is excluded from the foreign CPU time")

    def test_cpuset_parsing(self):
        self.assertEqual(pw.parse_cpuset("18-20,46"), [18, 19, 20, 46])


if __name__ == "__main__":
    unittest.main()


class RouteTest(Base):
    """CI_PR_RUNNER is hosted while the PR slots are paused and is restored only if it was xeon and is still hosted."""

    prev = property(lambda self: self.state / "perf61k" / "route-prev")

    def test_night_sets_hosted_and_morning_restores_xeon(self):
        host = Host()
        host.variables["CI_PR_RUNNER"] = "xeon"
        self.go(self.window(host))
        self.assertEqual(host.variables["CI_PR_RUNNER"], "hosted")
        self.assertEqual(self.prev.read_text().strip(), "xeon")
        self.go(self.window(host, "stop"), "stop")
        self.assertEqual(host.variables["CI_PR_RUNNER"], "xeon")
        self.assertFalse(self.prev.exists())
        self.assertEqual({t for _, _, t in host.var_calls}, {"ghp_fake"})

    def test_hosted_before_the_night_stays_hosted(self):
        host = Host()
        self.go(self.window(host))
        self.go(self.window(host, "stop"), "stop")
        self.assertEqual(host.variables["CI_PR_RUNNER"], "hosted")
        self.assertNotIn("PATCH", [m for m, _, _ in host.var_calls])
        self.assertFalse(self.prev.exists())

    def test_a_value_changed_during_the_night_is_left_alone(self):
        host = Host()
        host.variables["CI_PR_RUNNER"] = "xeon"
        self.go(self.window(host))
        host.variables["CI_PR_RUNNER"] = "off"
        _, out = self.go(self.window(host, "stop"), "stop")
        self.assertEqual(host.variables["CI_PR_RUNNER"], "off")
        self.assertIn("changed during the night", out)
        self.assertFalse(self.prev.exists())

    def test_a_skipped_night_restores_at_once(self):
        host = Host()
        host.variables["CI_PR_RUNNER"] = "xeon"
        rc, out = self.go(self.window(host, sampler=Quiet(util=90.0), extra=("--drain-seconds", "0")))
        self.assertIn("SKIP", out.upper())
        self.assertEqual(host.variables["CI_PR_RUNNER"], "xeon")
        self.assertFalse(self.prev.exists())

    def test_an_api_failure_is_loud_and_does_not_stop_the_night(self):
        host = Host()
        host.fail_variables = True
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertIn("ERROR route", out)
        self.assertTrue(self.pr_paused())

    def test_a_failed_restore_keeps_the_state_file_for_a_retry(self):
        host = Host()
        host.variables["CI_PR_RUNNER"] = "xeon"
        self.go(self.window(host))
        host.fail_variables = True
        _, out = self.go(self.window(host, "stop"), "stop")
        self.assertIn("ERROR route", out)
        self.assertTrue(self.prev.exists())
        host.fail_variables = False
        self.go(self.window(host, "guard"), "guard")
        self.assertEqual(host.variables["CI_PR_RUNNER"], "xeon")


class RouteRobustnessTest(Base):
    """Stale state, crashes, a bad body, a reboot, and the token never leaving the API header."""

    prev = property(lambda self: self.state / "perf61k" / "route-prev")

    def test_stale_route_prev_does_not_block_the_night(self):
        host = Host()
        host.variables["CI_PR_RUNNER"] = "xeon"  # set by hand after a failed morning restore
        self.prev.parent.mkdir(parents=True, exist_ok=True)
        self.prev.write_text("xeon\n")
        _, out = self.go(self.window(host))
        self.assertEqual(host.variables["CI_PR_RUNNER"], "hosted")
        self.assertEqual(self.prev.read_text().strip(), "xeon")
        self.assertIn("xeon -> hosted", out)

    def test_hosted_with_a_stale_file_keeps_the_file_and_says_so(self):
        host = Host()
        self.prev.parent.mkdir(parents=True, exist_ok=True)
        self.prev.write_text("xeon\n")
        _, out = self.go(self.window(host))
        self.assertTrue(self.prev.exists())
        self.assertIn("left alone; route-prev kept", out)
        self.go(self.window(host, "stop"), "stop")
        self.assertEqual(host.variables["CI_PR_RUNNER"], "xeon")

    def test_a_crash_between_the_file_write_and_the_patch(self):
        host = Host()
        host.variables["CI_PR_RUNNER"] = "xeon"
        orig = host.api

        def api(method, path, token, body=None):
            if method == "PATCH":
                raise slot.SlotError("GitHub PATCH failed: HTTP 500")
            return orig(method, path, token, body)

        host.api = api
        _, out = self.go(self.window(host))
        self.assertIn("ERROR route", out)
        self.assertEqual(host.variables["CI_PR_RUNNER"], "xeon")
        host.api = orig
        _, out = self.go(self.window(host, "stop"), "stop")
        self.assertEqual(host.variables["CI_PR_RUNNER"], "xeon")
        self.assertFalse(self.prev.exists())

    def test_a_reboot_in_the_night_restores_on_the_next_guard(self):
        host = Host()
        host.variables["CI_PR_RUNNER"] = "xeon"
        self.go(self.window(host))
        for f in self.run_dir.glob("PAUSE-*"):  # /run is cleared; the state directory is not
            f.unlink()
        host.active = "inactive"  # the perf unit is not running after the reboot
        self.assertTrue(self.prev.exists())
        self.go(self.window(host, "guard"), "guard")
        self.assertEqual(host.variables["CI_PR_RUNNER"], "xeon")
        self.assertFalse(self.prev.exists())

    def test_a_body_that_is_not_json_is_a_slot_error_naming_the_call(self):
        class Resp:
            status = 200

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

            def read(self):
                return b"<html>oops</html>"

        with self.assertRaises(slot.SlotError) as cm:
            slot.github("GET", "/repos/x/actions/variables/V", "ghp_fake", opener=lambda req, timeout: Resp())
        self.assertIn("GET /repos/x/actions/variables/V", str(cm.exception))
        self.assertIn("HTTP 200", str(cm.exception))
        self.assertNotIn("ghp_fake", str(cm.exception))

    def test_a_bad_body_does_not_kill_start(self):
        host = Host()
        host.api = lambda *a, **k: (_ for _ in ()).throw(slot.SlotError("GitHub GET failed: HTTP 200 with a body that is not JSON"))
        rc, out = self.go(self.window(host))
        self.assertEqual(rc, 0)
        self.assertIn("ERROR route", out)

    def test_the_token_is_not_in_argv_or_the_log(self):
        host = Host()
        host.variables["CI_PR_RUNNER"] = "xeon"
        _, out1 = self.go(self.window(host))
        _, out2 = self.go(self.window(host, "stop"), "stop")
        self.assertNotIn("ghp_fake", " ".join(" ".join(c) for c in host.calls))
        self.assertNotIn("ghp_fake", out1 + out2)
        self.assertEqual({t for _, _, t in host.var_calls}, {"ghp_fake"})
