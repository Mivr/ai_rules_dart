"""The shell scripts of the Xeon runners, run offline against fake environments."""
import atexit
import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

OPS = Path(__file__).resolve().parent.parent
SCRIPTS = OPS.parent.parent / ".github" / "scripts"
CACHE = SCRIPTS / "ci_remote_cache.sh"
REPORT = SCRIPTS / "ci_cache_report.sh"
IMAGE_ID = "0123456789ab"


def fake_meminfo(avail_gb):
    """A meminfo file that reports `avail_gb` GB available: the warm-up's memory check must not read the test host."""
    d = tempfile.mkdtemp()
    atexit.register(shutil.rmtree, d, True)
    path = Path(d) / "meminfo"
    path.write_text(f"MemTotal: {avail_gb * 2 * 1048576} kB\nMemAvailable: {avail_gb * 1048576} kB\n")
    return str(path)


PLENTY_MEM = fake_meminfo(64)


def sh(cmd, env=None, **kw):
    # The disk and memory gates measure the machine the tests run on: pinned to fixed numbers unless a test sets them.
    full = {"PATH": os.environ["PATH"], "HOME": "/nonexistent", "AIRD_SEED_MIN_FREE_MB": "0", "AIRD_WARM_MIN_FREE_GB": "0",
            "AIRD_WARM_MEMINFO": PLENTY_MEM, "AIRD_WARM_NOW": "1200"}
    full.update(env or {})
    return subprocess.run(cmd, env=full, capture_output=True, text=True, **kw)



def fake_volume_docker(directory):
    """A docker that knows only volumes: FAKE_VOLUME_OPTS is the `o=` text of the one volume `aird-repos-job`
    (unset: no volume), FAKE_VOLUME_FAIL makes ls fail."""
    (directory / "docker").write_text(
        "#!/usr/bin/env bash\n"
        'if [ "$1 $2" = "volume ls" ]; then [ -z "${FAKE_VOLUME_FAIL:-}" ] || { echo "daemon down" >&2; exit 1; };'
        ' [ -z "${FAKE_VOLUME_OPTS:-}" ] || echo aird-repos-job; exit 0; fi\n'
        'if [ "$1 $2" = "volume inspect" ]; then [ -z "${FAKE_INSPECT_FAIL:-}" ] || { echo "no such volume" >&2; exit 1; };'
        ' echo "$FAKE_VOLUME_OPTS"; exit 0; fi\n'
        'exit "${FAKE_RC:-0}"\n')
    (directory / "docker").chmod(0o755)


class CacheScriptTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)
        self.rc = self.tmp / "bazelrc"
        (self.tmp / "image-id").write_text(IMAGE_ID + "\n")
        self.srv = socket.socket()
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(4)
        self.addCleanup(self.srv.close)
        self.port = self.srv.getsockname()[1]

    def run_cache(self, module="rules_dart", **env):
        base = {"AIRD_REPO_CACHE": str(self.tmp / "job-repos"), "AIRD_REPO_CACHE_SEED": str(self.tmp / "seed"),
                "RUNNER_ENVIRONMENT": "self-hosted", "AIRD_BAZELRC": str(self.rc),
                "AIRD_IMAGE_ID_FILE": str(self.tmp / "image-id"), "AIRD_CACHE_ENDPOINT": f"127.0.0.1:{self.port}",
                "GITHUB_REPOSITORY": "Mivr/ai_rules_dart"}
        base.update(env)
        return sh([str(CACHE), module], base)

    def rcfile(self):
        return self.rc.read_text() if self.rc.exists() else ""

    def run_dl(self, **env):
        self.seed = self.tmp / "seed"
        self.cache = self.tmp / "job-repos"
        return self.run_cache(**env)

    def test_downloads_are_retried_even_when_the_remote_cache_is_off(self):
        r = self.run_dl(GITHUB_EVENT_NAME="schedule", GITHUB_REF="refs/heads/main")
        self.assertEqual(r.returncode, 0, r.stderr)
        rc = self.rcfile()
        self.assertIn("common --experimental_repository_downloader_retries=5\n", rc)
        self.assertIn("common --http_timeout_scaling=2\n", rc)
        self.assertIn(f"common --repository_cache={self.cache}\n", rc)
        self.assertNotIn("--remote_cache", rc)

    def test_job_repository_cache_is_a_writable_copy_of_the_seed(self):
        seed = self.tmp / "seed" / "content_addressable" / "sha256"
        seed.mkdir(parents=True)
        (seed / "abc").write_text("archive")
        (self.tmp / "seed").chmod(0o555)
        self.addCleanup((self.tmp / "seed").chmod, 0o755)
        r = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.cache / "content_addressable" / "sha256" / "abc").read_text(), "archive")
        (self.cache / "new").write_text("x")  # writable
        again = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature")
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertEqual(self.rcfile().count("repository_cache="), 1)
        self.assertEqual(self.rcfile().count("--remote_cache="), 1)

    def test_read_only_seed_entries_give_a_writable_job_cache(self):
        seed = self.tmp / "seed" / "content_addressable" / "sha256" / "ab"
        seed.mkdir(parents=True)
        (seed / "file").write_text("archive")
        (seed / "file").chmod(0o444)
        for d in (seed, seed.parent, seed.parent.parent):
            d.chmod(0o555)
        self.addCleanup(lambda: [d.chmod(0o755) for d in (seed, seed.parent, seed.parent.parent)])
        r = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature")
        self.assertEqual(r.returncode, 0, r.stderr)
        job = self.cache / "content_addressable" / "sha256"
        (job / "ab" / "second").write_text("new entry")  # a new entry lands next to a copied one
        (job / "cd").mkdir()
        self.assertEqual((job / "ab" / "file").read_text(), "archive")
        subprocess.run(["rm", "-rf", str(self.cache)], check=True)  # the job dir is removable with the container

    def test_overlay_is_the_job_cache_and_nothing_is_copied(self):
        seed = self.tmp / "seed" / "content_addressable" / "sha256"
        seed.mkdir(parents=True)
        (seed / "abc").write_text("archive")
        overlay = self.tmp / "overlay"
        overlay.mkdir()
        r = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature", AIRD_REPO_OVERLAY=str(overlay))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"common --repository_cache={overlay}\n", self.rcfile())
        self.assertFalse((self.cache / "content_addressable").exists())
        self.assertFalse((overlay / "content_addressable").exists())

    def test_unwritable_overlay_fails_loudly(self):
        if os.geteuid() == 0:
            self.skipTest("root writes anywhere")
        overlay = self.tmp / "overlay"
        overlay.mkdir()
        overlay.chmod(0o555)
        self.addCleanup(overlay.chmod, 0o755)
        r = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature", AIRD_REPO_OVERLAY=str(overlay))
        self.assertEqual(r.returncode, 1)
        self.assertIn("::error::", r.stderr)
        self.assertIn("not writable", r.stderr)
        self.assertNotIn("repository_cache", self.rcfile())

    def test_writable_overlay_leaves_no_probe_behind(self):
        overlay = self.tmp / "overlay"
        overlay.mkdir()
        self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature", AIRD_REPO_OVERLAY=str(overlay))
        self.assertEqual(list(overlay.iterdir()), [])

    def test_missing_seed_marker_warns_and_writes_a_summary_line(self):
        summary = self.tmp / "summary.md"
        r = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature", AIRD_REPO_OVERLAY_MISSING="1",
                        GITHUB_STEP_SUMMARY=str(summary))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("::warning::", r.stdout + r.stderr)
        self.assertIn("COLD: no repository seed", summary.read_text())

    def test_old_seed_raises_an_alarm_and_a_fresh_one_does_not(self):
        summary = self.tmp / "summary.md"
        for stamp, alarm in ((1000, True), (int(time.time()), False)):
            real = self.tmp / f"repos.{stamp}"
            (real / "content_addressable").mkdir(parents=True)
            link = self.tmp / "seed"
            if link.is_symlink():
                link.unlink()
            link.symlink_to(real.name)
            summary.write_text("")
            r = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature", GITHUB_STEP_SUMMARY=str(summary))
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual("STALE SEED" in summary.read_text(), alarm, stamp)
            self.assertEqual("days old" in r.stdout, alarm, stamp)

    def test_overlay_that_is_not_a_directory_is_an_error(self):
        r = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature",
                        AIRD_REPO_OVERLAY=str(self.tmp / "missing"))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("AIRD_REPO_OVERLAY", r.stderr)

    def test_failed_copy_warns_and_runs_cold(self):
        (self.tmp / "seed" / "content_addressable").mkdir(parents=True)
        bad = self.tmp / "seed" / "content_addressable" / "unreadable"
        bad.write_text("x")
        bad.chmod(0)
        self.addCleanup(bad.chmod, 0o644)
        if os.geteuid() == 0:
            self.skipTest("root reads an unreadable file")
        r = self.run_dl(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("::warning::", r.stdout)
        self.assertIn("downloads cold", r.stdout)
        self.assertFalse((self.cache / "content_addressable").exists())
        self.assertIn(f"common --repository_cache={self.cache}", self.rcfile())

    def test_warm_mode_fills_the_seed_directory_itself(self):
        r = self.run_dl(AIRD_CACHE_MODE="warm", RUNNER_ENVIRONMENT="")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"common --repository_cache={self.seed}\n", self.rcfile())
        self.assertFalse(self.cache.exists())

    def test_no_endpoint_on_a_routed_job_is_a_config_error(self):
        summary = self.tmp / "summary"
        for env in ({"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main"},
                    {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/feature"}):
            r = self.run_cache(AIRD_CACHE_ENDPOINT="", GITHUB_STEP_SUMMARY=str(summary), **env)
            self.assertEqual(r.returncode, 1, r.stderr)
            self.assertIn("::error::ci_remote_cache.sh: AIRD_CACHE_ENDPOINT is not set", r.stdout)
            self.assertNotIn("--remote_cache", self.rcfile())
        self.assertIn("NOT USED, AIRD_CACHE_ENDPOINT is not set", summary.read_text())

    def test_explicit_mode_off_runs_cold_without_an_endpoint(self):
        summary = self.tmp / "summary"
        r = self.run_cache(AIRD_CACHE_ENDPOINT="", AIRD_CACHE_MODE="off", GITHUB_STEP_SUMMARY=str(summary))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("(cold by design)", summary.read_text())

    def test_an_unreachable_endpoint_warns_and_says_so_in_the_summary(self):
        summary = self.tmp / "summary"
        self.srv.close()
        r = self.run_cache(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main", GITHUB_STEP_SUMMARY=str(summary))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("::warning::", r.stdout)
        self.assertIn("NOT USED", summary.read_text())
        self.assertNotIn("10.42.0.72", r.stdout + self.rcfile())

    def test_firewall_needs_the_cache_host(self):
        r = sh([str(OPS / "firewall.sh"), "print"])
        self.assertEqual(r.returncode, 1)
        self.assertIn("AIRD_CACHE_HOST is required", r.stderr)

    def test_no_dead_cache_address_is_left_in_ops_or_the_script(self):
        for path in [*OPS.rglob("*"), SCRIPTS / "ci_remote_cache.sh"]:
            if path.is_file() and path.suffix in (".sh", ".py", ".service", ".json5") and "tests" not in path.parts:
                self.assertNotIn("10.42.0.72", path.read_text(), str(path))
        self.assertNotIn("10.42.0.72:47093", (OPS / "SECURITY.md").read_text())

    def test_the_endpoint_in_use_is_logged(self):
        r = self.run_cache(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.assertIn(f"cache endpoint 127.0.0.1:{self.port} (AIRD_CACHE_ENDPOINT)", r.stdout)

    def test_hosted_runner_gets_nothing(self):
        r = self.run_cache(RUNNER_ENVIRONMENT="github-hosted", GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("not a self-hosted runner", r.stdout)
        self.assertEqual(self.rcfile(), "")

    def test_main_push_may_upload(self):
        r = self.run_cache(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.assertEqual(r.returncode, 0, r.stderr)
        rc = self.rcfile()
        self.assertIn(f"build --remote_cache=grpc://127.0.0.1:{self.port}", rc)
        self.assertIn("build --remote_instance_name=aird\n", rc)
        self.assertIn(f"build --remote_default_exec_properties=aird_image={IMAGE_ID}", rc)
        self.assertIn("build --remote_upload_local_results=true", rc)
        self.assertIn("build --remote_local_fallback", rc)
        self.assertNotIn("compression", rc)

    def test_branch_push_and_same_repo_pr_only_read(self):
        ev = self.tmp / "event.json"
        ev.write_text(json.dumps({"pull_request": {"head": {"repo": {"full_name": "Mivr/ai_rules_dart"}}}}))
        for env in ({"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/feature"},
                    {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_REF": "refs/pull/5/merge", "GITHUB_EVENT_PATH": str(ev)}):
            self.rc.unlink(missing_ok=True)
            r = self.run_cache("rules_flutter", **env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("build --remote_upload_local_results=false", self.rcfile())
            self.assertIn(f"aird_image={IMAGE_ID}", self.rcfile())

    def test_fork_pull_request_is_refused(self):
        ev = self.tmp / "event.json"
        ev.write_text(json.dumps({"pull_request": {"head": {"repo": {"full_name": "evil/ai_rules_dart"}}}}))
        r = self.run_cache(GITHUB_EVENT_NAME="pull_request", GITHUB_REF="refs/pull/5/merge", GITHUB_EVENT_PATH=str(ev))
        self.assertEqual(r.returncode, 1)
        self.assertIn("evil/ai_rules_dart", r.stdout + r.stderr)
        self.assertEqual(self.rcfile(), "")

    def test_schedule_and_uncached_dispatch_stay_cold(self):
        for env in ({"GITHUB_EVENT_NAME": "schedule", "GITHUB_REF": "refs/heads/main"},
                    {"GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main", "AIRD_UNCACHED": "true"}):
            r = self.run_cache(**env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("mode off", r.stdout)
            self.assertNotIn("--remote_cache", self.rcfile())

    def test_host_warm_mode_uploads_without_an_event(self):
        r = self.run_cache(AIRD_CACHE_MODE="warm", RUNNER_ENVIRONMENT="")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("remote_upload_local_results=true", self.rcfile())

    def test_unreachable_cache_warns_and_writes_no_flag(self):
        self.srv.close()
        r = self.run_cache(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("::warning::", r.stdout)
        self.assertIn(f"127.0.0.1:{self.port}", r.stdout)
        self.assertNotIn("--remote_cache", self.rcfile())

    def test_rerun_replaces_the_block_and_keeps_other_lines(self):
        self.rc.write_text("build --disk_cache=/x\n")
        self.run_cache(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.run_cache(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/feature")
        rc = self.rcfile()
        self.assertIn("build --disk_cache=/x", rc)
        self.assertEqual(rc.count("--remote_cache="), 1)
        self.assertIn("upload_local_results=false", rc)
        self.assertNotIn("upload_local_results=true", rc)

    def test_bad_inputs_name_the_problem(self):
        self.assertEqual(sh([str(CACHE), "other"]).returncode, 2)
        (self.tmp / "image-id").write_text("nothex\n")
        r = self.run_cache(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main")
        self.assertEqual(r.returncode, 1)
        self.assertIn("12-hex image id", r.stderr)
        r = self.run_cache(AIRD_CACHE_MODE="bogus")
        self.assertEqual(r.returncode, 2)


class ReportScriptTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)

    def test_sums_lines_and_writes_the_step_summary(self):
        (self.tmp / "a.log").write_text("INFO: 939 processes: 21 disk cache hit, 521 internal, 131 linux-sandbox, 2 local, 266 worker.\n")
        (self.tmp / "b.log").write_text("noise\nINFO: 100 processes: 40 remote cache hit, 10 internal, 50 linux-sandbox.\nINFO: 1 process: 1 internal.\n")
        summary = self.tmp / "summary.md"
        r = sh([str(REPORT), "demo", str(self.tmp)], {"GITHUB_STEP_SUMMARY": str(summary)})
        self.assertEqual(r.returncode, 0, r.stderr)
        # processes 1040, disk 21, remote 40, internal 532 => executed 447, ratio 61/(61+447)
        self.assertRegex(r.stdout, r"\| 3 \| 1040 \| 21 \| 40 \| 447 \| 12\.0% \|")
        self.assertEqual(summary.read_text(), r.stdout)

    def test_reads_coloured_logs(self):
        # CI's bazelrc asks for colour; a log saved through tee keeps the escape codes around "INFO: ".
        (self.tmp / "c.log").write_text("\x1b[32mINFO: \x1b[0m9254 processes: 5041 internal, 100 remote cache hit, 4113 linux-sandbox.\n")
        r = sh([str(REPORT), "demo", str(self.tmp)])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertRegex(r.stdout, r"\| 1 \| 9254 \| 0 \| 100 \| 4113 \| 2\.4% \|")

    def test_a_log_without_the_line_fails_and_names_the_inputs(self):
        (self.tmp / "a.log").write_text("nothing here\n")
        r = sh([str(REPORT), "demo", str(self.tmp / "a.log")])
        self.assertEqual(r.returncode, 1)
        self.assertIn("a.log", r.stderr)
        self.assertEqual(sh([str(REPORT), "demo", str(self.tmp / "missing")]).returncode, 2)
        self.assertEqual(sh([str(REPORT), "demo"]).returncode, 2)


class HostFilesTest(unittest.TestCase):
    def test_firewall_rules_allow_only_the_cache_and_block_private_ranges(self):
        r = sh([str(OPS / "firewall.sh"), "print"], {"AIRD_CACHE_HOST": "192.0.2.7", "AIRD_CACHE_PORT": "47093"})
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = r.stdout.splitlines()
        self.assertIn("-A AIRD-CI -p tcp -d 192.0.2.7 --dport 47093 -j RETURN", lines)
        first_reject = next(i for i, l in enumerate(lines) if "REJECT" in l)
        self.assertLess(lines.index("-A AIRD-CI -p tcp -d 192.0.2.7 --dport 47093 -j RETURN"), first_reject)
        for net in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "100.64.0.0/10"):
            self.assertIn(f"-A AIRD-CI -d {net} -j REJECT --reject-with icmp-admin-prohibited", lines)
        self.assertEqual(lines[-3:], ["-A AIRD-CI-IN -p tcp -d 192.0.2.7 --dport 47093 -j ACCEPT",
                                      "-A AIRD-CI-IN -j DROP", "COMMIT"])
        self.assertEqual(sh([str(OPS / "firewall.sh"), "print"], {"AIRD_BRIDGE": "x;rm"}).returncode, 1)
        self.assertEqual(sh([str(OPS / "firewall.sh"), "apply"]).returncode, 1)  # not root: refuses

    def test_rendered_units_have_no_placeholder_left(self):
        with tempfile.TemporaryDirectory() as out:
            r = sh([str(OPS / "install.sh"), "--render-only", out, "--state", "/srv/aird", "--cpus", "10", "--cache", "192.0.2.7:47093", "--no-kvm"])
            self.assertEqual(r.returncode, 0, r.stderr)
            units = sorted(Path(out).iterdir())
            self.assertEqual(len(units), 6)
            for unit in units:
                self.assertNotRegex(unit.read_text(), r"@[A-Z_]+@", unit.name)
            slot_unit = (Path(out) / "aird-runner@.service").read_text()
            self.assertIn("--cpus 10", slot_unit)
            self.assertNotIn("--kvm-gid", slot_unit)
            self.assertIn("/srv/aird/ci-runner/slot.py", slot_unit)
            self.assertRegex(slot_unit, r"ExecStopPost=.*label=aird-slot=aird-\S+-%i.*docker rm -f \$\$ids")

    def test_cache_endpoint_is_rendered_into_the_slot_and_warm_units(self):
        with tempfile.TemporaryDirectory() as out:
            r = sh([str(OPS / "install.sh"), "--render-only", out, "--state", "/srv/aird", "--cache", "10.42.0.1:47093", "--no-kvm"])
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("--cache-endpoint 10.42.0.1:47093", (Path(out) / "aird-runner@.service").read_text())
            self.assertIn("Environment=AIRD_CACHE_ENDPOINT=10.42.0.1:47093\n", (Path(out) / "aird-ci-warm.service").read_text())
            self.assertIn("10.42.0.1", (Path(out) / "aird-ci-firewall.service").read_text())

    def render(self, *extra):
        out = tempfile.mkdtemp()
        self.addCleanup(subprocess.run, ["rm", "-rf", out])
        r = sh([str(OPS / "install.sh"), "--render-only", out, "--state", "/srv/aird", "--cache", "10.42.0.1:47093", "--no-kvm", *extra])
        return r, Path(out)

    def test_the_perf_slot_is_opt_in_and_off_by_default(self):
        r, out = self.render()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(p.name for p in out.iterdir() if "perf" in p.name), [])

    def test_the_perf_slot_renders_a_unit_two_timers_and_their_services(self):
        r, out = self.render("--perf-slot")
        self.assertEqual(r.returncode, 0, r.stderr)
        names = sorted(p.name for p in out.iterdir() if "perf" in p.name)
        self.assertEqual(names, ["aird-perf61k-sampler.service", "aird-perf61k-start.service", "aird-perf61k-start.timer",
                                 "aird-perf61k-stop.service", "aird-perf61k-stop.timer", "aird-runner-perf.service"])
        for p in out.iterdir():
            self.assertNotRegex(p.read_text(), r"@[A-Z_]+@", p.name)
        unit = (out / "aird-runner-perf.service").read_text()
        self.assertIn("--labels self-hosted,linux,x64,perf61k ", unit)
        self.assertNotIn("aird-xeon", unit.split("ExecStart=")[1].split("\n")[0], "the perf slot must not carry the PR label")
        for needle in ("--cpus 20", "--cpuset 18-27,46-55", "--memory 28g", "--max-job-seconds 16200",
                       "--mount /srv/aird/perf61k/work:/var/lib/aird-perf61k", "--mount /srv/aird/perf61k/cache:/var/cache/aird-perf61k",
                       "--pause-file /srv/aird/PAUSE --pause-file /run/aird-perf61k/PAUSE-PERF"):
            self.assertIn(needle, unit)
        self.assertNotIn("--cache-endpoint", unit, "perf flows measure local work")
        self.assertNotRegex(unit, r"(?m)^\[Install\]", "the perf unit is started by the window only, never enabled")
        self.assertNotIn("--kvm-gid", unit)

    def test_the_services_resume_the_pr_slots_whatever_way_they_end(self):
        r, out = self.render("--perf-slot")
        for name in ("aird-perf61k-start.service", "aird-perf61k-stop.service"):
            text = (out / name).read_text()
            self.assertRegex(text, r"ExecStopPost=\S+ \S+/perf_window.py guard --state /srv/aird", name)
            self.assertIn("TimeoutStartSec=", text)
        sampler = (out / "aird-perf61k-sampler.service").read_text()
        self.assertIn("PartOf=aird-runner-perf.service", sampler)
        self.assertIn("perf_window.py sample", sampler)
        self.assertIn("aird-perf61k-sampler.service", (out / "aird-runner-perf.service").read_text().split("[Service]")[0])

    def test_the_window_timers_are_explicit_about_the_time_zone(self):
        r, out = self.render("--perf-slot")
        start = (out / "aird-perf61k-start.timer").read_text()
        stop = (out / "aird-perf61k-stop.timer").read_text()
        self.assertIn("OnCalendar=*-*-* 02:00:00 Europe/Sofia", start)
        self.assertIn("OnCalendar=*-*-* 06:30:00 Europe/Sofia", stop)
        self.assertIn("Persistent=false", start)  # a missed start is skipped, never run in the morning
        self.assertIn("Persistent=true", stop)
        self.assertIn("perf_window.py start --state /srv/aird --perf-slot-name", (out / "aird-perf61k-start.service").read_text())
        self.assertIn("--grace-seconds 1800", (out / "aird-perf61k-stop.service").read_text())

    def test_perf_flags_are_rendered_and_validated(self):
        r, out = self.render("--perf-slot", "--perf-cpuset", "20-25", "--perf-memory", "16g", "--perf-max-cpu-util", "4.5")
        self.assertEqual(r.returncode, 0, r.stderr)
        unit = (out / "aird-runner-perf.service").read_text()
        for needle in ("--cpus 6", "--cpuset 20-25", "--memory 16g"):
            self.assertIn(needle, unit)
        self.assertIn("--max-cpu-util 4.5", (out / "aird-perf61k-start.service").read_text())
        for bad in (["--perf-cpuset", "a-b"], ["--perf-cpuset", "27-18"], ["--perf-memory", "lots"], ["--perf-max-cpu-util", "x"]):
            r, _ = self.render("--perf-slot", *bad)
            self.assertEqual(r.returncode, 1, bad)

    def test_the_pr_slots_pause_for_the_night_window(self):
        r, out = self.render()
        unit = (out / "aird-runner@.service").read_text()
        self.assertIn("--pause-file /srv/aird/PAUSE --pause-file /run/aird-perf61k/PAUSE-PR", unit)
        self.assertNotIn("/srv/aird/PAUSE-PR", unit, "PAUSE-PR is on tmpfs: a reboot in the window must not keep the PR slots paused")

    def test_the_weekly_image_rebuild_is_after_the_window_closes(self):
        r, out = self.render()
        self.assertIn("OnCalendar=Sun 07:30", (out / "aird-ci-maintain.timer").read_text())

    def test_no_perf_cpu_is_also_a_lane_cpu_the_window_does_not_own(self):
        # The default perf cpuset is node 1 (14-27, 42-55), whole cores: every CPU's SMT sibling (cpu + 28) is in it too.
        cpus = set()
        for part in "18-27,46-55".split(","):
            lo, _, hi = part.partition("-")
            cpus |= set(range(int(lo), int(hi or lo) + 1))
        self.assertEqual({c for c in cpus if c < 28}, {c - 28 for c in cpus if c >= 28})
        self.assertTrue(all(14 <= c % 28 <= 27 for c in cpus), "the perf cpuset must stay on NUMA node 1")

    def test_warm_up_needs_an_endpoint(self):
        state = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(state)])
        (state / "image").write_text("aird-ci-runner:0123456789ab\n")
        r = sh([str(OPS / "warm_cache.sh"), str(state)])
        self.assertEqual(r.returncode, 1)
        self.assertIn("AIRD_CACHE_ENDPOINT is not set", r.stderr)

    def test_installer_refuses_bad_values(self):
        for args in (["--slots", "0"], ["--cache", "host:1"], ["--render-only", "/tmp/aird-no-cache"], ["--state", "relative"], ["--memory", "lots"], ["--bogus"]):
            self.assertEqual(sh([str(OPS / "install.sh"), *args]).returncode, 1, args)

    def test_sudo_shim_allows_the_known_calls_and_refuses_the_rest(self):
        shim = str(OPS / "sudo-shim.sh")
        bazelrc = self.tmp_file("[x]\n")
        r = sh([shim, "udevadm", "control", "--reload-rules"])
        self.assertEqual(r.returncode, 0)
        self.assertIn("aird sudo shim: skipped", r.stderr)
        r = sh([shim, "fallocate", "-l", "8G", "/extra.swap"])
        self.assertEqual(r.returncode, 0)
        for bad in (["rm", "-rf", "/"], ["apt-get", "install", "x"], ["fallocate", "-l", "8G", "/etc/passwd"],
                    ["sysctl", "-w", "kernel.core_pattern=x"], ["install", "-m", "0644", bazelrc, "/etc/passwd"]):
            r = sh([shim, *bad])
            self.assertEqual(r.returncode, 1, bad)
            self.assertIn("refused", r.stderr)
        self.assertEqual(sh([shim]).returncode, 1)

    def tmp_file(self, text):
        f = tempfile.NamedTemporaryFile("w", delete=False)
        f.write(text)
        f.close()
        self.addCleanup(os.unlink, f.name)
        return f.name

    def test_no_secret_shaped_strings_in_the_ops_files(self):
        pat = re.compile(r"gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY")
        for path in list(OPS.rglob("*")) + list(SCRIPTS.glob("ci_*")):
            if path.is_file() and "__pycache__" not in str(path):
                self.assertIsNone(pat.search(path.read_text()), path)

    def test_warm_up_fills_the_directory_the_slots_mount_read_only(self):
        warm = (OPS / "warm_cache.sh").read_text()
        self.assertIn('-v "$state/ro-cache:/opt/aird-cache"', warm)
        unit = (OPS / "systemd" / "aird-runner@.service").read_text()
        self.assertIn("--ro-cache @STATE@/ro-cache", unit)

    def test_slots_get_the_overlay_directory_and_the_warm_up_reads_the_android_workspaces(self):
        unit = (OPS / "systemd" / "aird-runner@.service").read_text()
        self.assertIn("--repo-overlay-dir @STATE@/overlay", unit)
        self.assertIn('"$STATE/overlay"', (OPS / "install.sh").read_text())
        in_container = (OPS / "warm_in_container.sh").read_text()
        self.assertIn(".jobs.e2e-linux-android.strategy.matrix.include[].workspaces", in_container)
        self.assertIn("bazel build --nobuild \"${keep[@]}\" //...", in_container)
        self.assertIn("--keep_going", in_container)

    def test_warm_up_does_not_run_without_the_memory(self):
        state = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, state)
        r = sh([str(OPS / "warm_cache.sh"), state], {"AIRD_WARM_MIN_AVAIL_GB": "100000"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("SKIPPED", r.stderr)
        self.assertIn("100000 GB needed", r.stderr)
        disk = sh([str(OPS / "warm_cache.sh"), state], {"AIRD_WARM_MIN_FREE_GB": "999999"})
        self.assertEqual(disk.returncode, 0, disk.stderr)
        self.assertIn("GB free under", disk.stderr)
        bad = sh([str(OPS / "warm_cache.sh"), state], {"AIRD_WARM_MIN_AVAIL_GB": "lots"})
        self.assertEqual(bad.returncode, 2)

    def test_warm_up_memory_threshold_both_sides(self):
        state = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, state)
        (state / "image").write_text("aird-ci-runner:0123456789ab\n")
        below = sh([str(OPS / "warm_cache.sh"), str(state)], {"AIRD_WARM_MEMINFO": fake_meminfo(15)})
        self.assertEqual(below.returncode, 0, below.stderr)
        self.assertIn("15 GB of memory available, 16 GB needed", below.stderr)
        at = sh([str(OPS / "warm_cache.sh"), str(state)], {"AIRD_WARM_MEMINFO": fake_meminfo(16)})
        self.assertNotIn("SKIPPED", at.stderr)  # it goes on to the endpoint check
        self.assertIn("AIRD_CACHE_ENDPOINT is not set", at.stderr)
        missing = sh([str(OPS / "warm_cache.sh"), str(state)], {"AIRD_WARM_MEMINFO": str(state / "nope")})
        self.assertEqual(missing.returncode, 2)
        self.assertIn("cannot read", missing.stderr)

    def test_job_container_flags_match_the_warm_up_container(self):
        warm = (OPS / "warm_cache.sh").read_text()
        for flag in ("--cap-drop ALL", "--security-opt apparmor=unconfined", "--security-opt systempaths=unconfined",
                     "--security-opt no-new-privileges", "--pids-limit 8192", "--network aird-ci"):
            self.assertIn(flag, warm)


class WorkflowWiringTest(unittest.TestCase):
    """CI-17: the routed jobs call the cache script on the Xeon runners only; the nightly sweep stays cold."""
    WF = OPS.parent.parent / ".github" / "workflows"

    @staticmethod
    def job(text, name):
        m = re.search(r"^  %s:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)" % re.escape(name), text, re.S | re.M)
        assert m, name
        return m.group(1)

    def test_routed_jobs_call_the_cache_script_and_report(self):
        ci = (self.WF / "dart-ci.yaml").read_text()
        for name in ("test", "e2e-floor", "flake-sweep"):
            body = self.job(ci, name)
            self.assertIn("ci_remote_cache.sh rules_dart", body, name)
            self.assertIn("ci_cache_report.sh", body, name)
            for step in re.findall(r"- name: (?:Point Bazel at the Xeon remote cache|Bazel cache report[^\n]*)\n\s+if: ([^\n]+)", body):
                self.assertIn("runner.environment != 'github-hosted'", step, name)
        full = (self.WF / "dart-full.yaml").read_text()
        self.assertIn("ci_remote_cache.sh rules_dart", self.job(full, "coverage"))

    def test_the_nightly_sweep_and_the_canaries_do_not_use_the_cache(self):
        full = (self.WF / "dart-full.yaml").read_text()
        self.assertNotIn("ci_remote_cache", self.job(full, "flake-sweep-nightly"))
        ci = (self.WF / "dart-ci.yaml").read_text()
        for name in ("quick-a", "quick-b"):
            self.assertNotIn("ci_remote_cache", self.job(ci, name))


if __name__ == "__main__":
    unittest.main()


class PublishSeedTest(unittest.TestCase):
    PUBLISH = OPS / "publish_seed.sh"

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name) / "ro"
        self.dir.mkdir()
        self.bin = Path(self._tmp.name) / "bin"
        self.bin.mkdir()
        fake_volume_docker(self.bin)
        self.addCleanup(self._tmp.cleanup)

    def fill(self, name, files):
        base = self.dir / name / "content_addressable" / "sha256"
        base.mkdir(parents=True)
        for i, (fname, size, age) in enumerate(files):
            f = base / fname
            f.write_bytes(b"x" * size)
            f.chmod(0o444)
            os.utime(f, (1_000_000 - age, 1_000_000 - age))
        (self.dir / name / "contents").mkdir()
        (self.dir / name / "contents" / "big").write_text("extracted")
        base.chmod(0o555)  # Bazel's read-only directories must not stop the pruning or the removal
        self.addCleanup(lambda: base.chmod(0o755) if base.exists() else None)

    def publish(self, name, **env):
        env.setdefault("PATH", f"{self.bin}:{os.environ['PATH']}")
        return sh([str(self.PUBLISH), str(self.dir), name], env)

    def test_publish_points_repos_at_the_new_directory_and_can_drop_contents(self):
        self.fill("repos.100", [("a", 10, 0)])
        r = self.publish("repos.100", AIRD_SEED_KEEP_CONTENTS="0")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(os.readlink(self.dir / "repos"), "repos.100")
        self.assertTrue((self.dir / "repos" / "content_addressable" / "sha256" / "a").exists())
        self.assertFalse((self.dir / "repos.100" / "contents").exists())

    def test_publish_keeps_the_unpacked_repositories_by_default(self):
        self.fill("repos.100", [("a", 10, 0)])
        r = self.publish("repos.100")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.dir / "repos" / "contents" / "big").read_text(), "extracted")

    def test_bad_keep_contents_is_refused(self):
        self.fill("repos.1", [("a", 10, 0)])
        r = self.publish("repos.1", AIRD_SEED_KEEP_CONTENTS="maybe")
        self.assertEqual(r.returncode, 2)
        self.assertIn("AIRD_SEED_KEEP_CONTENTS", r.stderr)

    def test_identical_unpacked_files_are_joined_and_distinct_ones_are_not(self):
        self.fill("repos.100", [("a", 10, 0)])
        c = self.dir / "repos.100" / "contents"
        for repo in ("one", "two", "three"):
            (c / repo).mkdir()
            (c / repo / "sdk.bin").write_bytes(b"s" * 9000)
            (c / repo / "own.txt").write_text(repo)
        (c / "two" / "sdk.bin").chmod(0o755)  # another mode is another file
        r = self.publish("repos.100")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("duplicate files", r.stdout)
        ino = lambda *p: os.stat(c.joinpath(*p)).st_ino
        self.assertEqual(ino("one", "sdk.bin"), ino("three", "sdk.bin"))
        self.assertNotEqual(ino("one", "sdk.bin"), ino("two", "sdk.bin"))
        self.assertEqual(len({ino(r, "own.txt") for r in ("one", "two", "three")}), 3)
        self.assertEqual((c / "three" / "sdk.bin").read_bytes(), b"s" * 9000)

    def test_dedupe_can_be_switched_off_and_a_bad_value_is_refused(self):
        self.fill("repos.100", [("a", 10, 0)])
        c = self.dir / "repos.100" / "contents"
        for repo in ("one", "two"):
            (c / repo).mkdir()
            (c / repo / "f").write_bytes(b"s" * 9000)
        self.assertEqual(self.publish("repos.100", AIRD_SEED_DEDUPE="2").returncode, 2)
        self.assertEqual(self.publish("repos.100", AIRD_SEED_DEDUPE="0").returncode, 0)
        self.assertNotEqual(os.stat(c / "one" / "f").st_ino, os.stat(c / "two" / "f").st_ino)

    def test_a_seed_over_the_total_cap_names_its_largest_parts(self):
        self.fill("repos.100", [("a", 10, 0)])
        (self.dir / "repos.100" / "contents" / "sdk").mkdir()
        (self.dir / "repos.100" / "contents" / "sdk" / "big").write_bytes(b"b" * (3 << 20))
        r = self.publish("repos.100", AIRD_SEED_MAX_TOTAL_MB="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("largest:", r.stderr)
        self.assertIn("contents/sdk", r.stderr)
        self.assertFalse((self.dir / "repos.100").exists())

    def test_replaced_seed_is_kept_by_age_not_by_count(self):
        for n in (100, 200, 300):
            self.fill(f"repos.{n}", [("a", 10, 0)])
            self.assertEqual(self.publish(f"repos.{n}").returncode, 0)
        # Three publishes within seconds: the two replaced seeds are younger than the keep time, so both stay (a job
        # that started just before the swap may still run on repos.100).
        self.assertEqual(sorted(p.name for p in self.dir.glob("repos*")), ["repos", "repos.100", "repos.200", "repos.300"])
        self.assertEqual(os.readlink(self.dir / "repos"), "repos.300")

    def test_a_replaced_seed_older_than_the_keep_time_is_removed(self):
        self.fill("repos.100", [("a", 10, 0)])
        self.publish("repos.100")
        self.fill("repos.200", [("a", 10, 0)])
        self.publish("repos.200")
        os.utime(self.dir / "repos.100", (1, 1))  # replaced long ago
        self.fill("repos.300", [("a", 10, 0)])
        r = self.publish("repos.300", AIRD_SEED_KEEP_SECONDS="3600")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(p.name for p in self.dir.glob("repos*")), ["repos", "repos.200", "repos.300"])

    def test_a_replaced_seed_that_an_overlay_volume_uses_is_kept_however_old(self):
        for n in (100, 200, 300):
            self.fill(f"repos.{n}", [("a", 10, 0)])
        self.publish("repos.100")
        self.publish("repos.200")
        old = time.time() - 10 * 86400
        for n in (100, 200):
            os.utime(self.dir / f"repos.{n}", (old, old))
        opts = f"lowerdir={self.dir}/repos.100,upperdir=/x/upper,workdir=/x/work"
        r = self.publish("repos.300", AIRD_SEED_KEEP_SECONDS="0", FAKE_VOLUME_OPTS=opts)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(p.name for p in self.dir.glob("repos*")), ["repos", "repos.100", "repos.300"])

    def test_when_the_volumes_cannot_be_inspected_no_old_seed_is_removed(self):
        for n in (100, 200):
            self.fill(f"repos.{n}", [("a", 10, 0)])
        old = time.time() - 10 * 86400
        os.utime(self.dir / "repos.100", (old, old))
        for var in ("FAKE_VOLUME_FAIL", "FAKE_INSPECT_FAIL"):
            r = self.publish("repos.200", AIRD_SEED_KEEP_SECONDS="3600", FAKE_VOLUME_OPTS="lowerdir=/other/repos.9,x", **{var: "1"})
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("cannot tell which seeds are in use", r.stderr)
            self.assertTrue((self.dir / "repos.100").exists(), var)

    def test_total_size_over_the_cap_is_not_published(self):
        self.fill("repos.100", [("a", 10, 0)])
        self.publish("repos.100")
        self.fill("repos.200", [("a", 10, 0)])
        r = self.publish("repos.200", AIRD_SEED_MAX_TOTAL_MB="0")
        self.assertEqual(r.returncode, 1)
        self.assertIn("AIRD_SEED_MAX_TOTAL_MB", r.stderr)
        self.assertEqual(os.readlink(self.dir / "repos"), "repos.100")
        self.assertFalse((self.dir / "repos.200").exists())

    def test_too_little_free_disk_is_not_published(self):
        self.fill("repos.100", [("a", 10, 0)])
        r = self.publish("repos.100", AIRD_SEED_MIN_FREE_MB="999999999")
        self.assertEqual(r.returncode, 1)
        self.assertIn("AIRD_SEED_MIN_FREE_MB", r.stderr)
        self.assertFalse((self.dir / "repos").exists())

    def test_publish_states_the_total(self):
        self.fill("repos.100", [("a", 10, 0)])
        r = self.publish("repos.100")
        self.assertRegex(r.stdout, r"MB in total")

    def test_size_cap_prunes_the_oldest_files_first(self):
        mb = 1048576
        self.fill("repos.100", [("new", mb, 0), ("mid", mb, 100), ("old", mb, 200)])
        r = self.publish("repos.100", AIRD_SEED_MAX_MB="2")
        self.assertEqual(r.returncode, 0, r.stderr)
        left = sorted(p.name for p in (self.dir / "repos" / "content_addressable" / "sha256").iterdir())
        self.assertEqual(left, ["mid", "new"])

    def test_nothing_fetched_is_an_error_and_keeps_the_old_seed(self):
        self.fill("repos.100", [("a", 1, 0)])
        self.publish("repos.100")
        (self.dir / "repos.200").mkdir()
        r = self.publish("repos.200")
        self.assertEqual(r.returncode, 1)
        self.assertIn("fetched nothing", r.stderr)
        self.assertEqual(os.readlink(self.dir / "repos"), "repos.100")

    def test_bad_arguments_are_named(self):
        self.assertEqual(self.publish("repos").returncode, 2)
        self.fill("repos.1", [("a", 1, 0)])
        r = self.publish("repos.1", AIRD_SEED_MAX_MB="lots")
        self.assertEqual(r.returncode, 2)
        self.assertIn("AIRD_SEED_MAX_MB", r.stderr)


class SweepOverlaysTest(unittest.TestCase):
    """sweep_overlays.sh with a fake docker: only overlays older than the longest job are touched."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)
        self.state = self.tmp / "state"
        (self.state / "overlay").mkdir(parents=True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.log = self.tmp / "docker.log"
        old = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 30 * 3600))
        new = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 60))
        (self.bin / "docker").write_text(f"""#!/bin/bash
echo "$*" >> {self.log}
case "$1 $2" in
  "volume ls") if [[ "$*" == *"name=aird-repos-aird-x-1-1"* ]]; then echo aird-repos-aird-x-1-1; fi
               if [[ "$*" == *"name=aird-repos-"*  && "$*" != *"aird-x"* ]]; then echo aird-repos-aird-x-1-1; echo aird-repos-aird-x-1-2; fi ;;
  "volume rm") [ -z "$FAIL_RM" ] || exit 1 ;;
  "volume inspect") case "$*" in *aird-x-1-1) echo {old} ;; *) echo {new} ;; esac ;;
esac
""")
        (self.bin / "docker").chmod(0o755)

    def run_sweep(self, **env):
        return sh([str(OPS / "sweep_overlays.sh"), str(self.state), "img"],
                  {"PATH": f"{self.bin}:{os.environ['PATH']}", **env})

    def test_young_volumes_and_directories_are_left_alone(self):
        for d in ("aird-x-1-1", "aird-x-1-2"):
            (self.state / "overlay" / d).mkdir()
        old = time.time() - 30 * 3600
        os.utime(self.state / "overlay" / "aird-x-1-1", (old, old))
        r = self.run_sweep()
        self.assertEqual(r.returncode, 0, r.stderr)
        log = self.log.read_text()
        self.assertIn("volume rm aird-repos-aird-x-1-1", log)
        self.assertNotIn("volume rm aird-repos-aird-x-1-2", log)
        self.assertNotIn("/o/aird-x-1-2", log)

    def test_a_directory_whose_volume_remains_is_kept(self):
        (self.state / "overlay" / "aird-x-1-1").mkdir()
        old = time.time() - 30 * 3600
        os.utime(self.state / "overlay" / "aird-x-1-1", (old, old))
        r = self.run_sweep(FAIL_RM="1")
        self.assertIn("kept overlay volume", r.stdout)
        self.assertNotIn("/o/aird-x-1-1", self.log.read_text())


class WarmPublishTest(unittest.TestCase):
    """warm_cache.sh with a fake docker: when does the seed it filled become the shared one?"""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)
        self.state = self.tmp / "state"
        (self.state / "ro-cache" / "repos.1" / "content_addressable").mkdir(parents=True)
        (self.state / "ro-cache" / "repos.1" / "content_addressable" / "old").write_text("o")
        (self.state / "ro-cache" / "repos").symlink_to("repos.1")
        (self.state / "image").write_text("aird-ci-runner:0123456789ab\n")
        fake = self.tmp / "bin"
        fake.mkdir()
        (fake / "docker").write_text(
            "#!/usr/bin/env bash\n"
            'if [ "$1" = volume ]; then [ -z "${FAKE_VOLUME_FAIL:-}" ] || exit 1; [ "$2" = ls ] && { [ -z "${FAKE_VOLUME_OPTS:-}" ] || echo aird-repos-job; exit 0; };'
            ' echo "${FAKE_VOLUME_OPTS:-}"; exit 0; fi\n'
            '[ -z "${FAKE_LOG:-}" ] || echo "$@" >> "$FAKE_LOG"\n'
            'for a in "$@"; do case "$a" in AIRD_REPO_CACHE_SEED=*) d="${a#*=/opt/aird-cache/}";'
            ' mkdir -p "$STATE_DIR/ro-cache/$d/content_addressable"; echo new > "$STATE_DIR/ro-cache/$d/content_addressable/new";;'
            " esac; done\n"
            'exit "${FAKE_RC:-0}"\n')
        (fake / "docker").chmod(0o755)
        self.fake = fake

    def warm(self, rc, **extra):
        env = {**extra, "PATH": f"{self.fake}:{os.environ['PATH']}", "STATE_DIR": str(self.state), "FAKE_RC": str(rc),
               "AIRD_CACHE_ENDPOINT": "10.42.0.1:47093"}
        return sh([str(OPS / "warm_cache.sh"), str(self.state)], env)

    def current(self):
        return os.readlink(self.state / "ro-cache" / "repos")

    def test_the_warm_up_container_is_pinned_and_capped_and_the_timer_ends_before_the_perf_window(self):
        # The PR slots sit below CPU 46 and the perf window opens at 02:00: the warm-up takes 46-55 with 16g and is over by then.
        log = self.tmp / "docker.log"

        def run(extra=None):
            env = {"PATH": f"{self.fake}:{os.environ['PATH']}", "STATE_DIR": str(self.state), "FAKE_LOG": str(log),
                   "AIRD_CACHE_ENDPOINT": "10.42.0.1:47093"}
            env.update(extra or {})
            return sh([str(OPS / "warm_cache.sh"), str(self.state)], env)

        self.assertEqual(run().returncode, 0)
        line = log.read_text()
        for needle in ("--cpus 10", "--cpuset-cpus 46-55", "--memory 16g", "--memory-swap 16g"):
            self.assertIn(needle, line)
        log.unlink()
        run({"AIRD_WARM_CPUSET": "", "AIRD_WARM_CPUS": "4", "AIRD_WARM_MEMORY": "8g"})
        line = log.read_text()
        self.assertNotIn("--cpuset-cpus", line)
        self.assertIn("--cpus 4", line)
        self.assertIn("--memory 8g", line)
        for var, bad in (("AIRD_WARM_CPUSET", "46;55"), ("AIRD_WARM_CPUS", "ten"), ("AIRD_WARM_MEMORY", "16")):
            self.assertEqual(run({var: bad}).returncode, 2, var)
        timer = (OPS / "systemd" / "aird-ci-warm.timer").read_text()
        service = (OPS / "systemd" / "aird-ci-warm.service").read_text()
        start = re.search(r"(?m)^OnCalendar=\*-\*-\* (\d\d):(\d\d):00 Europe/Sofia$", timer)
        delay = re.search(r"(?m)^RandomizedDelaySec=(\d+)min$", timer)
        timeout = re.search(r"(?m)^TimeoutStartSec=(\d+)h$", service)
        self.assertTrue(start and delay and timeout, "timer or unit lost a setting")
        begin = int(start.group(1)) * 60 + int(start.group(2)) + int(delay.group(1))
        self.assertLess(begin + int(timeout.group(1)) * 60, 24 * 60 + 2 * 60, "the warm-up must end before 02:00")
        self.assertGreaterEqual(begin, 20 * 60, "the warm-up must start in the evening, after the working day")
        # The zone is named (the perf timers name it too), a missed run is not made up at boot, the container dies with
        # the script, and the inner timeout ends the run before systemd does.
        self.assertNotRegex(timer, r"(?m)^Persistent=true")
        self.assertIn("ExecStopPost=-/usr/bin/docker kill aird-warm", service)
        script = (OPS / "warm_cache.sh").read_text()
        self.assertIn("docker run --rm --init --name", script)
        self.assertIn("trap 'docker kill \"$name\"", script)
        inner = int(re.search(r"timeout --kill-after=(\d+) (\d+) ", script).group(2))
        grace = int(re.search(r"timeout --kill-after=(\d+) ", script).group(1))
        self.assertLess(inner + grace, int(timeout.group(1)) * 3600, "the inner timeout must end the run before the unit's")

    def test_the_warm_up_does_not_start_inside_the_perf_window(self):
        for now, skipped in (("0159", False), ("0200", True), ("0630", False), ("0629", True), ("2330", False), ("0415", True)):
            r = sh([str(OPS / "warm_cache.sh"), str(self.state)], {"AIRD_WARM_NOW": now, "AIRD_CACHE_ENDPOINT": "10.42.0.1:47093",
                   "PATH": f"{self.fake}:{os.environ['PATH']}", "STATE_DIR": str(self.state)})
            self.assertEqual("SKIPPED, it is" in r.stderr, skipped, (now, r.stderr))
        self.assertEqual(sh([str(OPS / "warm_cache.sh"), str(self.state)], {"AIRD_WARM_NOW": "noon", "AIRD_CACHE_ENDPOINT": "10.42.0.1:47093"}).returncode, 2)

    def test_clean_fill_and_a_failed_workspace_publish(self):
        for rc in (0, 1):
            r = self.warm(rc)
            self.assertEqual(r.returncode, rc, r.stderr)  # the exit code still reports the failed workspace
            self.assertNotEqual(self.current(), "repos.1", f"rc {rc}")
            (self.state / "ro-cache" / "repos").unlink()
            (self.state / "ro-cache" / "repos").symlink_to("repos.1")

    def test_unpublished_seed_directories_are_removed_by_age_and_the_live_one_stays(self):
        ro = self.state / "ro-cache"
        for name, age in (("repos.2", 100_000), ("repos.3", 10)):
            (ro / name / "content_addressable").mkdir(parents=True)
            t = time.time() - age
            os.utime(ro / name, (t, t))
        old = time.time() - 200_000
        os.utime(ro / "repos.1", (old, old))  # the one `repos` points at is never removed, however old
        self.assertEqual(self.warm(0).returncode, 0)
        self.assertFalse((ro / "repos.2").exists())
        self.assertTrue((ro / "repos.3").exists())

    def test_a_stale_seed_that_a_volume_uses_stays_and_an_inspect_failure_keeps_all(self):
        ro = self.state / "ro-cache"
        old = time.time() - 200_000
        for name in ("repos.2", "repos.3"):
            (ro / name / "content_addressable").mkdir(parents=True)
            os.utime(ro / name, (old, old))
        r = self.warm(0, FAKE_VOLUME_OPTS=f"lowerdir={ro}/repos.2,upperdir=/u,workdir=/w")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue((ro / "repos.2").exists())
        self.assertFalse((ro / "repos.3").exists())
        (ro / "repos.4" / "content_addressable").mkdir(parents=True)
        os.utime(ro / "repos.4", (old, old))
        r = self.warm(0, FAKE_VOLUME_FAIL="1")
        self.assertIn("cannot tell which seeds are in use", r.stderr)
        self.assertTrue((ro / "repos.4").exists())

    def test_timeout_kill_and_docker_errors_keep_the_old_seed(self):
        for rc in (124, 137, 125):
            r = self.warm(rc)
            self.assertEqual(r.returncode, rc, r.stderr)
            self.assertEqual(self.current(), "repos.1", f"rc {rc}")
            self.assertIn(f"exited with {rc}", r.stderr)
            self.assertEqual([p.name for p in (self.state / "ro-cache").glob("repos.*")], ["repos.1"], f"rc {rc}")
