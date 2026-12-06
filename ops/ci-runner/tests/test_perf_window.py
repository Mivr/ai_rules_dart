"""perf_window.py with a fake docker, a fake systemctl and a fake clock: no docker, no systemd, no sleeping."""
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

PERF = "aird-host-perf"


class Host:
    """A fake host: containers {name: (slot, has_worker)}, and the commands run on it."""

    def __init__(self, containers=None, systemctl_rc=0):
        self.containers = dict(containers or {})
        self.calls = []
        self.systemctl_rc = systemctl_rc
        self.now = 0.0
        self.on_poll = None  # called on every sleep: lets a test finish a job

    def run(self, argv, **_):
        self.calls.append(argv)
        out, rc, err = "", 0, ""
        if argv[:2] == ["docker", "ps"]:
            out = "".join(f"{n} {s}\n" for n, (s, _) in self.containers.items())
        elif argv[:2] == ["docker", "top"]:
            out = "UID PID CMD\nrunner 1 Runner.Listener\n" + ("runner 2 Runner.Worker\n" if self.containers[argv[2]][1] else "")
        elif argv[:3] == ["docker", "rm", "-f"]:
            self.containers.pop(argv[3], None)
        elif argv[0] == "systemctl":
            rc, err = self.systemctl_rc, "boom" if self.systemctl_rc else ""
        return subprocess.CompletedProcess(argv, rc, out, err)

    def clock(self):
        return self.now

    def sleep(self, s):
        self.now += s
        if self.on_poll:
            self.on_poll(self)

    def cmds(self, prefix):
        return [c for c in self.calls if c[: len(prefix)] == prefix]


class WindowTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.state = self.tmp / "state"
        self.state.mkdir()
        cpu = self.tmp / "cpu"
        for c in (18, 19):
            (cpu / f"cpu{c}" / "cpufreq").mkdir(parents=True)
            (cpu / f"cpu{c}" / "cpufreq" / "scaling_governor").write_text("performance\n")
        (self.tmp / "intel_pstate").mkdir()
        (self.tmp / "intel_pstate" / "no_turbo").write_text("0\n")
        self.cpu = cpu

    def opts(self, *extra):
        return pw.parse(["start", "--state", str(self.state), "--perf-slot-name", PERF, "--cpuset", "18-19",
                         "--sys-cpu", str(self.cpu), "--poll", "30", "--drain-seconds", "3600", *extra])

    def go(self, host, load=1.0, free=500.0, **opt):
        o = self.opts()
        for k, v in opt.items():
            setattr(o, k, v)
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = pw.start(o, clock=host.clock, sleep=host.sleep, run=host.run, load=lambda: load, free=lambda p: free)
        return rc, buf.getvalue()

    def test_quiet_host_pauses_pr_slots_and_starts_the_perf_unit(self):
        host = Host()
        rc, out = self.go(host)
        self.assertEqual(rc, 0)
        self.assertTrue((self.state / "PAUSE-PR").exists())
        self.assertFalse((self.state / "PAUSE-PERF").exists())
        self.assertEqual(host.cmds(["systemctl", "start"]), [["systemctl", "start", pw.UNIT]])
        facts = json.loads((self.state / "perf61k" / "work" / "window.json").read_text())
        self.assertEqual(facts["governors"], ["performance"])
        self.assertEqual(facts["no_turbo"], "0")
        self.assertEqual(facts["cpus"], 2)

    def test_idle_pr_runners_are_removed_and_a_running_job_is_never_killed(self):
        host = Host({"pr1": ("aird-host-1", False), "pr2": ("aird-host-2", True)})
        killed_while_busy = []

        def finish(h):
            killed_while_busy.extend(h.cmds(["docker", "rm", "-f", "pr2"]))  # anything so far was a kill
            h.containers["pr2"] = ("aird-host-2", False)  # its job ended: now idle
        host.on_poll = finish
        rc, _ = self.go(host)
        self.assertEqual(rc, 0)
        self.assertEqual(killed_while_busy, [], "pr2 ran a job; it must not be removed until the job ended")
        removed = [c[3] for c in host.cmds(["docker", "rm", "-f"])]
        self.assertEqual(sorted(removed), ["pr1", "pr2"])
        self.assertEqual(host.cmds(["systemctl", "start"]), [["systemctl", "start", pw.UNIT]])

    def test_a_busy_pr_job_at_the_deadline_skips_the_night_and_resumes_the_pr_slots(self):
        host = Host({"pr2": ("aird-host-2", True)})
        rc, out = self.go(host)
        self.assertEqual(rc, 0)
        self.assertIn("SKIP the night", out)
        self.assertIn("1 PR job(s) still running: pr2", out)
        self.assertEqual(host.cmds(["systemctl"]), [])
        self.assertEqual(host.cmds(["docker", "rm"]), [], "a running PR job must not be touched")
        self.assertFalse((self.state / "PAUSE-PR").exists(), "the PR slots must resume")
        self.assertGreaterEqual(host.now, 3600)

    def test_a_loaded_host_skips_the_night(self):
        host = Host()
        rc, out = self.go(host, load=30.0)
        self.assertIn("load 30.0 is above 8.0", out)
        self.assertEqual(host.cmds(["systemctl"]), [])
        self.assertFalse((self.state / "PAUSE-PR").exists())

    def test_a_full_disk_skips_the_night_at_once(self):
        host = Host()
        rc, out = self.go(host, free=12.0)
        self.assertIn("only 12.0 GB free", out)
        self.assertEqual(host.now, 0, "a full disk does not wait")
        self.assertEqual(host.cmds(["systemctl"]), [])

    def test_a_hand_pause_skips_the_night(self):
        (self.state / "PAUSE").write_text("")
        host = Host()
        rc, out = self.go(host)
        self.assertIn("all slots paused by hand", out)
        self.assertEqual(host.calls, [])
        self.assertFalse((self.state / "PAUSE-PR").exists())

    def test_the_governor_is_reported_never_changed(self):
        (self.cpu / "cpu18" / "cpufreq" / "scaling_governor").write_text("powersave\n")
        host = Host()
        rc, out = self.go(host)
        self.assertEqual(rc, 0)
        self.assertIn("WARNING: cpufreq governor", out)
        self.assertIn("never changes it", out)
        self.assertEqual(host.cmds(["cpupower"]), [])
        self.assertEqual((self.cpu / "cpu18" / "cpufreq" / "scaling_governor").read_text(), "powersave\n")

    def test_a_failing_unit_start_never_leaves_the_pr_slots_drained(self):
        host = Host(systemctl_rc=1)
        with self.assertRaisesRegex(pw.WindowError, "systemctl start .* failed"):
            self.go(host)
        self.assertFalse((self.state / "PAUSE-PR").exists())

    def stop_opts(self, grace=1800):
        o = pw.parse(["stop", "--state", str(self.state), "--perf-slot-name", PERF, "--cpuset", "18-19",
                      "--grace-seconds", str(grace), "--poll", "30"])
        return o

    def test_stop_waits_for_the_running_job_then_stops_and_resumes(self):
        (self.state / "PAUSE-PR").write_text("")
        host = Host({"perfjob": (PERF, True)})

        def finish(h):
            if h.now >= 300:
                h.containers["perfjob"] = (PERF, False)
        host.on_poll = finish
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            pw.stop(self.stop_opts(), clock=host.clock, sleep=host.sleep, run=host.run)
        self.assertTrue((self.state / "PAUSE-PERF").exists(), "no new perf job after the soft stop")
        self.assertNotIn("HARD STOP", buf.getvalue())
        self.assertEqual(host.cmds(["systemctl", "stop"]), [["systemctl", "stop", pw.UNIT]])
        self.assertFalse((self.state / "PAUSE-PR").exists())
        self.assertGreaterEqual(host.now, 300)

    def test_an_overrunning_job_is_hard_stopped_at_the_grace(self):
        (self.state / "PAUSE-PR").write_text("")
        host = Host({"perfjob": (PERF, True)})
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            pw.stop(self.stop_opts(grace=600), clock=host.clock, sleep=host.sleep, run=host.run)
        self.assertIn("HARD STOP", buf.getvalue())
        self.assertEqual(host.now, 600)
        self.assertEqual(host.cmds(["systemctl", "stop"]), [["systemctl", "stop", pw.UNIT]])
        self.assertFalse((self.state / "PAUSE-PR").exists())

    def test_stop_resumes_the_pr_slots_even_when_systemctl_fails(self):
        (self.state / "PAUSE-PR").write_text("")
        host = Host(systemctl_rc=1)
        with contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(pw.WindowError):
                pw.stop(self.stop_opts(), clock=host.clock, sleep=host.sleep, run=host.run)
        self.assertFalse((self.state / "PAUSE-PR").exists())

    def test_the_perf_slots_own_container_is_not_a_pr_job(self):
        host = Host({"perfjob": (PERF, True), "pr1": ("aird-host-1", False)})
        idle, busy = pw.pr_state(PERF, host.run)
        self.assertEqual((idle, busy), (["pr1"], []))

    def test_cpuset_parsing(self):
        self.assertEqual(pw.parse_cpuset("18-20,46"), [18, 19, 20, 46])


if __name__ == "__main__":
    unittest.main()
