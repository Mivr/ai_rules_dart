"""slot.py with a fake GitHub API and a fake docker: no network, no docker."""
import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import slot  # noqa: E402

IMAGE = "aird-ci-runner:0123456789ab"


def opts(tmp: Path, *extra: str):
    token = tmp / "tok"
    token.write_text("ghp_fake_secret_value\n")
    token.chmod(0o600)
    return slot.parse(["--slot", "aird-x-1", "--image", IMAGE, "--token-file", str(token), *extra])


class FakeApi:
    def __init__(self, fail_delete: str = ""):
        self.calls = []
        self.fail_delete = fail_delete

    def __call__(self, method, path, token, body=None):
        self.calls.append((method, path, body))
        if method == "POST":
            return {"runner": {"id": 77}, "encoded_jit_config": "JITCONFIG"}
        if self.fail_delete:
            raise slot.SlotError(self.fail_delete)
        return {}


class SlotTest(unittest.TestCase):
    def setUp(self):
        # The Xeon host's layout, whatever machine runs the tests (a hosted runner has 4 CPUs).
        patcher = mock.patch.dict(os.environ, {"AIRD_SLOT_HOST_CPUS": "56"})
        patcher.start()
        self.addCleanup(patcher.stop)
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)

    def test_token_file_must_be_private_and_nonempty(self):
        p = self.tmp / "t"
        p.write_text("x")
        p.chmod(0o644)
        with self.assertRaisesRegex(slot.SlotError, "must be mode 600"):
            slot.read_token(p)
        p.chmod(0o600)
        p.write_text("  \n")
        with self.assertRaisesRegex(slot.SlotError, "is empty"):
            slot.read_token(p)
        with self.assertRaisesRegex(slot.SlotError, "cannot read the GitHub token file"):
            slot.read_token(self.tmp / "missing")

    def test_labels_must_keep_the_private_label(self):
        with self.assertRaises(SystemExit):
            opts(self.tmp, "--labels", "self-hosted,linux")

    def test_a_perf_slot_must_not_carry_the_pr_label(self):
        # A runner takes every job whose labels are a subset of its own: perf61k + aird-xeon would run PR jobs.
        with self.assertRaises(SystemExit):
            opts(self.tmp, "--labels", "self-hosted,linux,x64,aird-xeon,perf61k")
        o = opts(self.tmp, "--labels", "self-hosted,linux,x64,perf61k")
        self.assertEqual(o.labels, ("self-hosted", "linux", "x64", "perf61k"))
        with self.assertRaises(SystemExit):
            opts(self.tmp, "--labels", "self-hosted,linux,x64")

    def test_mounts_are_validated_and_must_exist(self):
        for bad in ("relative:/x", "/x:relative", "/x", "/x:/y:ro;rm"):
            with self.assertRaises(SystemExit, msg=bad):
                opts(self.tmp, "--mount", bad)
        work = self.tmp / "work"
        o = opts(self.tmp, "--mount", f"{work}:/var/lib/aird-perf61k")
        with self.assertRaisesRegex(slot.SlotError, "is not a directory"):
            slot.docker_args("aird-x-1-1", o)
        work.mkdir()
        args = slot.docker_args("aird-x-1-1", o)
        mounts = [args[i + 1] for i, a in enumerate(args) if a == "-v"]
        self.assertIn(f"{work}:/var/lib/aird-perf61k", mounts)

    def test_explicit_cpuset_and_cpus_reach_docker(self):
        args = slot.docker_args("n", opts(self.tmp, "--cpuset", "18-27,46-55", "--cpus", "20", "--memory", "28g"))
        joined = " ".join(args)
        for needle in ("--cpus 20", "--cpuset-cpus 18-27,46-55", "--memory 28g", "--memory-swap 28g"):
            self.assertIn(needle, joined)

    def test_any_pause_file_pauses_the_slot(self):
        a, b = self.tmp / "PAUSE", self.tmp / "PAUSE-PR"
        o = opts(self.tmp, "--pause-file", str(a), "--pause-file", str(b))
        self.assertEqual(o.pause_file, [a, b])
        self.assertEqual([f for f in o.pause_file if f.exists()], [])
        b.write_text("")
        self.assertEqual([f for f in o.pause_file if f.exists()], [b])

    def test_exactly_one_image_source(self):
        with self.assertRaises(SystemExit):
            slot.parse(["--slot", "aird-x-1", "--token-file", "/x"])

    def test_docker_args_are_hardened(self):
        args = slot.docker_args("aird-x-1-1", opts(self.tmp))
        joined = " ".join(args)
        for needle in ("--rm", "--cap-drop ALL", "--pids-limit 8192", "--cpus 12", "--memory 24g", "--memory-swap 24g",
                       "--network aird-ci", "no-new-privileges", "-v /home/runner/work"):
            self.assertIn(needle, joined)
        self.assertNotIn("docker.sock", joined)
        self.assertNotIn("--privileged", joined)
        self.assertNotIn("/dev/kvm", joined)
        self.assertEqual(args[-1], IMAGE)
        mounts = [args[i + 1] for i, a in enumerate(args) if a == "-v"]
        self.assertEqual(mounts, ["/home/runner/work"])

    def test_cpuset_blocks_per_slot_do_not_overlap(self):
        self.assertEqual(slot.cpuset_for("aird-rbe-0fa1de-1", 10, 56), "46-55")
        self.assertEqual(slot.cpuset_for("aird-rbe-0fa1de-2", 10, 56), "36-45")
        self.assertEqual(slot.cpuset_for("aird-x-3", 12, 36), "0-11")
        with self.assertRaises(slot.SlotError):
            slot.cpuset_for("aird-x-4", 12, 36)
        with self.assertRaises(slot.SlotError):
            slot.cpuset_for("aird-x", 12, 36)

    def test_cpuset_reaches_docker_and_can_be_turned_off(self):
        joined = " ".join(slot.docker_args("n", opts(self.tmp, "--cpuset", "4-7")))
        self.assertIn("--cpuset-cpus 4-7", joined)
        joined = " ".join(slot.docker_args("n", opts(self.tmp, "--cpuset", "none")))
        self.assertNotIn("--cpuset-cpus", joined)
        with self.assertRaises(SystemExit):
            opts(self.tmp, "--cpuset", "4;rm")

    def test_cpuset_auto_is_the_default(self):
        o = opts(self.tmp, "--cpus", "1")
        self.assertRegex(o.cpuset, r"^[0-9]+-[0-9]+$")
        self.assertEqual(opts(self.tmp).cpuset, "44-55")  # 12 CPUs, slot 1 of the injected 56-CPU host

    def test_cpuset_auto_rejects_a_layout_that_does_not_fit_the_host(self):
        with mock.patch.dict(os.environ, {"AIRD_SLOT_HOST_CPUS": "4"}):
            with contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                opts(self.tmp)
        self.assertIn("1 slots of 12 CPUs do not fit in 4 host CPUs", err.getvalue())
        with mock.patch.dict(os.environ, {"AIRD_SLOT_HOST_CPUS": "lots"}):
            with self.assertRaises(slot.SlotError):
                slot.host_cpu_count()
        with mock.patch.dict(os.environ, {"AIRD_SLOT_HOST_CPUS": ""}):
            self.assertEqual(slot.host_cpu_count(), os.cpu_count() or 1)

    def test_kvm_and_ro_cache_are_opt_in_and_read_only(self):
        args = slot.docker_args("n", opts(self.tmp, "--kvm-gid", "992", "--ro-cache", "/srv/cache"))
        self.assertIn("/dev/kvm", args)
        self.assertIn("/srv/cache:/opt/aird-cache:ro", args)

    def test_cache_endpoint_reaches_the_runner_container_env(self):
        # The actions runner (run.sh) passes its process environment to every job step, as it does AIRD_SLOT, so an
        # `-e` on the container is what `ci_remote_cache.sh` reads as AIRD_CACHE_ENDPOINT.
        args = slot.docker_args("n", opts(self.tmp, "--cache-endpoint", "10.42.0.1:47093"))
        i = args.index("AIRD_CACHE_ENDPOINT=10.42.0.1:47093")
        self.assertEqual(args[i - 1], "-e")
        self.assertLess(i, args.index(IMAGE))
        self.assertNotIn("AIRD_CACHE_ENDPOINT", " ".join(slot.docker_args("n", opts(self.tmp))))

    def test_bad_cache_endpoint_is_refused(self):
        for bad in ("10.42.0.1", "host:port", "a b:1", "x:123456"):
            with self.assertRaises(SystemExit, msg=bad), contextlib.redirect_stderr(io.StringIO()):
                opts(self.tmp, "--cache-endpoint", bad)

    def test_jit_config_request_and_bad_answer(self):
        api = FakeApi()
        self.assertEqual(slot.jit_config("n", ("self-hosted", "aird-xeon"), "T", api), (77, "JITCONFIG"))
        method, path, body = api.calls[0]
        self.assertEqual(path, "/repos/Mivr/ai_rules_dart/actions/runners/generate-jitconfig")
        self.assertEqual(body["labels"], ["self-hosted", "aird-xeon"])
        with self.assertRaisesRegex(slot.SlotError, "returned no runner id"):
            slot.jit_config("n", ("a",), "T", lambda *a: {})

    def test_github_error_names_the_call_and_not_the_token(self):
        def boom(req, timeout):
            raise urllib.error.HTTPError(req.full_url, 403, "Forbidden", {}, None)
        with self.assertRaises(slot.SlotError) as cm:
            slot.github("POST", "/repos/x", "SECRET-TOKEN", {}, opener=boom)
        self.assertIn("HTTP 403", str(cm.exception))
        self.assertNotIn("SECRET-TOKEN", str(cm.exception))

    def test_one_round_passes_jit_on_stdin_and_forgets_the_runner(self):
        api, seen = FakeApi(), {}

        def fake_run(args, **kw):
            seen.update(args=args, **kw)
            return subprocess.CompletedProcess(args, 0)
        rc = slot.one_round(opts(self.tmp), 1, api, fake_run)
        self.assertEqual(rc, 0)
        self.assertEqual(seen["input"], "JITCONFIG\n")
        self.assertNotIn("JITCONFIG", " ".join(seen["args"]))
        self.assertEqual([c[0] for c in api.calls], ["POST", "DELETE"])

    def test_runner_is_forgotten_even_when_docker_cannot_start(self):
        api = FakeApi()

        def no_docker(args, **kw):
            raise FileNotFoundError(2, "No such file", "docker")
        with self.assertRaisesRegex(slot.SlotError, "cannot start docker"):
            slot.one_round(opts(self.tmp), 1, api, no_docker)
        self.assertEqual(api.calls[-1][0], "DELETE")

    def test_stop_signal_removes_the_running_container(self):
        calls = []

        def fake_run(args, **kw):
            calls.append(args)
            if args[:2] == ["docker", "run"]:
                self.assertEqual(slot.ACTIVE["name"], "n")
                slot.remove_active(fake_run)  # what the SIGTERM handler does while docker run is waiting
            return subprocess.CompletedProcess(args, 0, "", "")
        slot.run_job("n", "J", opts(self.tmp), fake_run)
        self.assertEqual(calls[-1], ["docker", "rm", "-f", "n"])
        self.assertIsNone(slot.ACTIVE["name"])
        slot.remove_active(fake_run)  # nothing running: no docker call
        self.assertEqual(len(calls), 2)

    def test_failed_removal_is_reported_not_swallowed(self):
        slot.ACTIVE["name"] = "n"
        self.addCleanup(slot.ACTIVE.update, name=None)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            slot.remove_active(lambda a, **kw: subprocess.CompletedProcess(a, 1, "", "no such container"))
        self.assertIn("docker rm -f n failed: no such container", err.getvalue())

    def test_job_containers_carry_the_slot_label(self):
        self.assertIn("aird-slot=aird-x-1", slot.docker_args("n", opts(self.tmp)))

    def test_job_over_the_limit_is_removed(self):
        calls = []

        def slow(args, **kw):
            calls.append(args)
            if args[:2] == ["docker", "run"]:
                raise subprocess.TimeoutExpired(args, 1)
            return subprocess.CompletedProcess(args, 0)
        with self.assertRaisesRegex(slot.SlotError, "ran longer than"):
            slot.run_job("n", "J", opts(self.tmp, "--max-job-seconds", "1"), slow)
        self.assertEqual(calls[-1], ["docker", "rm", "-f", "n"])

    def test_delete_404_is_quiet_other_errors_warn(self):
        with mock.patch("sys.stderr") as err:
            slot.forget_runner(1, "T", FakeApi("GitHub DELETE x failed: HTTP 404 Not Found"))
            err.write.assert_not_called()
            slot.forget_runner(1, "T", FakeApi("GitHub DELETE x failed: HTTP 500 boom"))
            self.assertTrue(err.write.called)

    def test_image_file_is_validated_and_read_each_round(self):
        f = self.tmp / "image"
        f.write_text(IMAGE + "\n")
        self.assertEqual(slot.read_image(f), IMAGE)
        o = slot.parse(["--slot", "aird-x-1", "--image-file", str(f), "--token-file", str(self.tmp / "tok")])
        (self.tmp / "tok").write_text("t")
        (self.tmp / "tok").chmod(0o600)
        seen = []

        def fake_run(args, **kw):
            seen.append(args[-1])
            return subprocess.CompletedProcess(args, 0)
        slot.one_round(o, 1, FakeApi(), fake_run)
        f.write_text("aird-ci-runner:ffffffffffff\n")
        slot.one_round(o, 2, FakeApi(), fake_run)
        self.assertEqual(seen, [IMAGE, "aird-ci-runner:ffffffffffff"])
        f.write_text("ubuntu:latest\n")
        with self.assertRaisesRegex(slot.SlotError, "must hold aird-ci-runner"):
            slot.read_image(f)

    def overlay_opts(self):
        cache = self.tmp / "ro"
        (cache / "repos.1").mkdir(parents=True)
        (cache / "repos").symlink_to("repos.1")
        return opts(self.tmp, "--ro-cache", str(cache), "--repo-overlay-dir", str(self.tmp / "ov")), cache

    def test_job_gets_an_overlay_of_the_seed_and_it_is_removed_after(self):
        o, cache = self.overlay_opts()
        (self.tmp / "ov").mkdir()
        calls = []

        def fake_run(args, **kw):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, "", "")
        slot.one_round(o, 1, FakeApi(), fake_run)
        create = next(c for c in calls if c[:3] == ["docker", "volume", "create"])
        opt = next(x for x in create if x.startswith("o=lowerdir="))
        self.assertIn(f"lowerdir={(cache / 'repos.1').resolve()},", opt)
        self.assertRegex(opt, r"upperdir=.*/ov/aird-x-1-\d+-1/upper,workdir=.*/ov/aird-x-1-\d+-1/work")
        run = next(c for c in calls if c[:2] == ["docker", "run"] and "-i" in c)
        vol = create[-1]
        self.assertIn(f"{vol}:{slot.OVERLAY_MOUNT}", run)
        self.assertIn(f"AIRD_REPO_OVERLAY={slot.OVERLAY_MOUNT}", run)
        self.assertEqual(calls[-1][:3], ["docker", "run", "--rm"])  # the root cleanup is the last call
        self.assertIn("--user", calls[-1])
        self.assertTrue(any(c[:3] == ["docker", "volume", "rm"] for c in calls))

    def test_no_seed_means_no_overlay_and_a_warning(self):
        o = opts(self.tmp, "--ro-cache", str(self.tmp / "ro"), "--repo-overlay-dir", str(self.tmp / "ov"))
        (self.tmp / "ro").mkdir()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertIsNone(slot.make_overlay("n", o, lambda *a, **k: self.fail("docker was called")))
        self.assertIn("no repository seed", err.getvalue())
        self.assertNotIn("AIRD_REPO_OVERLAY", " ".join(slot.docker_args("n", o)))

    def test_failed_volume_create_names_the_volume_and_cleans_up(self):
        o, _ = self.overlay_opts()
        (self.tmp / "ov").mkdir()
        calls = []

        def fake_run(args, **kw):
            calls.append(args)
            return subprocess.CompletedProcess(args, 1 if args[:3] == ["docker", "volume", "create"] else 0, "", "boom")
        with self.assertRaisesRegex(slot.SlotError, "docker volume create aird-repos-n .*boom"):
            slot.make_overlay("n", o, fake_run)
        self.assertTrue(any(c[:3] == ["docker", "volume", "rm"] for c in calls))

    def test_upper_directory_is_open_to_the_jobs_uid(self):
        o, _ = self.overlay_opts()
        (self.tmp / "ov").mkdir()
        slot.make_overlay("n", o, lambda a, **k: subprocess.CompletedProcess(a, 0, "", ""))
        self.assertEqual((self.tmp / "ov" / "n" / "upper").stat().st_mode & 0o777, 0o777)

    def test_a_job_without_a_seed_is_told_so(self):
        o = opts(self.tmp, "--ro-cache", str(self.tmp / "ro"), "--repo-overlay-dir", str(self.tmp / "ov"))
        self.assertIn("AIRD_REPO_OVERLAY_MISSING=1", slot.docker_args("n", o, None, True))
        self.assertNotIn("AIRD_REPO_OVERLAY_MISSING", " ".join(slot.docker_args("n", o)))
        (self.tmp / "ro").mkdir()
        seen = []

        def fake_run(args, **kw):
            seen.append(args)
            return subprocess.CompletedProcess(args, 0, "", "")
        with contextlib.redirect_stderr(io.StringIO()):
            slot.run_job("n", "JIT", o, fake_run)
        self.assertIn("AIRD_REPO_OVERLAY_MISSING=1", next(c for c in seen if "-i" in c))

    def test_volume_removal_is_retried_and_the_directory_waits_for_it(self):
        o, _ = self.overlay_opts()
        base = self.tmp / "ov" / "n"
        (base / "upper").mkdir(parents=True)
        calls, sleeps = [], []

        def fake_run(args, **kw):
            calls.append(args)
            busy = args[:3] == ["docker", "volume", "rm"] and sum(c[:3] == args[:3] for c in calls) < 3
            return subprocess.CompletedProcess(args, 1 if busy else 0, "", "volume is in use")
        self.assertTrue(slot.drop_overlay("n", o, fake_run, sleeps.append))
        self.assertEqual(len(sleeps), 2)
        self.assertEqual(calls[-1][:3], ["docker", "run", "--rm"])

    def test_a_volume_that_stays_keeps_its_directory(self):
        o, _ = self.overlay_opts()
        (self.tmp / "ov" / "n" / "upper").mkdir(parents=True)
        calls = []

        def fake_run(args, **kw):
            calls.append(args)
            return subprocess.CompletedProcess(args, 1, "", "volume is in use")
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertFalse(slot.drop_overlay("n", o, fake_run, lambda s: None))
        self.assertEqual(len(calls), slot.VOLUME_RM_TRIES)
        self.assertTrue(all(c[:3] == ["docker", "volume", "rm"] for c in calls))
        self.assertIn("stays for the sweep", err.getvalue())

    def test_slot_start_removes_only_its_own_leftovers(self):
        o, _ = self.overlay_opts()
        ov = self.tmp / "ov"
        for d in ("aird-x-1-100-1", "aird-x-10-100-1", "aird-x-2-100-1"):
            (ov / d / "upper").mkdir(parents=True)
        calls = []

        def fake_run(args, **kw):
            calls.append(args)
            if args[:3] == ["docker", "volume", "ls"]:
                return subprocess.CompletedProcess(args, 0, "aird-repos-aird-x-1-100-1\naird-repos-aird-x-10-100-1\n", "")
            return subprocess.CompletedProcess(args, 0, "", "")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(slot.sweep_own_overlays(o, fake_run), 1)
        removed = [c[-1] for c in calls if c[:3] == ["docker", "volume", "rm"]]
        self.assertEqual(removed, ["aird-repos-aird-x-1-100-1"])
        self.assertTrue(any(c[-1] == "/o/aird-x-1-100-1" for c in calls))
        self.assertFalse(any("aird-x-10" in " ".join(c) or "aird-x-2" in " ".join(c) for c in calls if c[:3] != ["docker", "volume", "ls"]))

    def test_overlay_dir_needs_the_ro_cache(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            opts(self.tmp, "--repo-overlay-dir", "/x")


if __name__ == "__main__":
    unittest.main()
