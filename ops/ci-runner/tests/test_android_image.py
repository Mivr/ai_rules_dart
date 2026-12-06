"""The Android layers of the runner image: the pinned-archive helper and the files that wire the SDK in."""
import hashlib
import os
import re
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

OPS = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(OPS))
import pins  # noqa: E402

REPO = OPS.parent.parent
HELPER = OPS / "install-pinned-archive.sh"
FLUTTER_CI = REPO / ".github" / "workflows" / "flutter-ci.yaml"
FLUTTER_FULL = REPO / ".github" / "workflows" / "flutter-full.yaml"
ANDROID_PINS = [n for n in pins.SHELL_PREFIX if n.startswith("android_") or n == "jdk"]


def make_zip(path: Path, names: list[str]) -> str:
    with zipfile.ZipFile(path, "w") as z:
        for n in names:
            z.writestr(n, "x")
    return hashlib.sha256(path.read_bytes()).hexdigest()


class HelperTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)
        self.zip = self.tmp / "pkg.zip"

    def run_helper(self, sha: str, dest: str = "out/pkg", url: str | None = None):
        ids = [str(os.getuid()), str(os.getgid())]
        cmd = [str(HELPER), "pkg", url or f"file://{self.zip}", sha, str(self.tmp / dest), *ids]
        return subprocess.run(cmd, capture_output=True, text=True, env={"PATH": os.environ["PATH"]})

    def test_good_archive_is_unpacked_to_dest(self):
        sha = make_zip(self.zip, ["top/source.properties"])
        r = self.run_helper(sha)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue((self.tmp / "out/pkg/source.properties").is_file())

    def test_wrong_checksum_is_refused_and_installs_nothing(self):
        make_zip(self.zip, ["top/a"])
        r = self.run_helper("0" * 64)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("pkg: sha256", r.stderr)
        self.assertFalse((self.tmp / "out").exists())

    def test_empty_unpinned_and_malformed_checksums_are_refused(self):
        make_zip(self.zip, ["top/a"])
        for sha in ("", "UNPINNED", "ABC", "A" * 64):
            r = self.run_helper(sha)
            self.assertNotEqual(r.returncode, 0, sha)
            self.assertIn("pkg: sha256", r.stderr, sha)

    def test_archive_without_one_top_directory_is_refused(self):
        sha = make_zip(self.zip, ["a/x", "b/y"])
        r = self.run_helper(sha)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("exactly one top-level directory", r.stderr)

    def test_missing_download_names_the_package(self):
        r = self.run_helper("0" * 64, url=f"file://{self.tmp}/nope.zip")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("pkg: download", r.stderr)

    def test_existing_destination_is_refused(self):
        sha = make_zip(self.zip, ["top/a"])
        (self.tmp / "out/pkg").mkdir(parents=True)
        r = self.run_helper(sha)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("already exists", r.stderr)


class WiringTest(unittest.TestCase):
    def setUp(self):
        self.dockerfile = (OPS / "Dockerfile").read_text()

    def test_every_android_pin_is_installed_by_a_checked_run(self):
        self.assertEqual(len(ANDROID_PINS), 9)
        for name in ANDROID_PINS:
            prefix = pins.SHELL_PREFIX[name]
            self.assertIn(f'"${{{prefix}_URL}}" "${{{prefix}_SHA256}}"', self.dockerfile, name)

    def test_image_sets_the_hosted_image_environment(self):
        for key, value in (("JAVA_HOME", "/opt/jdk"), ("ANDROID_HOME", "/opt/android-sdk"),
                           ("ANDROID_SDK_ROOT", "/opt/android-sdk"),
                           ("ANDROID_NDK_HOME", "/opt/android-sdk/ndk/28.2.13676358")):
            self.assertRegex(self.dockerfile, rf"{key}={re.escape(value)}")

    def test_tmpdir_is_on_disk_and_created_for_the_runner(self):
        self.assertRegex(self.dockerfile, r"TMPDIR=/home/runner/tmp")
        self.assertRegex(self.dockerfile, r"install -d -o runner -g runner -m 0755 /home/runner/work /home/runner/tmp")

    def test_ndk_version_equals_the_android_ndk_action_default(self):
        action = (REPO / "rules_flutter/.github/actions/android-ndk/action.yml").read_text()
        default = re.search(r"default: (28\.[0-9.]+)", action).group(1)
        self.assertEqual(pins.load()["android_ndk"]["version"], default)
        self.assertIn(f"/opt/android-sdk/ndk/{default}", self.dockerfile)

    def test_action_packages_are_all_baked_in(self):
        action = (REPO / "rules_flutter/.github/actions/android-ndk/action.yml").read_text()
        packages = re.search(r"default: (platforms;android-34.*)", action).group(1).split()
        for package in packages:
            kind, _, ver = package.partition(";")
            path = f"/opt/android-sdk/{kind}/{ver}"
            self.assertIn(path, self.dockerfile, package)

    def test_build_script_passes_every_pin_and_hashes_the_helper(self):
        build = (OPS / "build.sh").read_text()
        for name, prefix in pins.SHELL_PREFIX.items():
            if name != "ubuntu":
                self.assertIn(f'"{prefix}_SHA256=${{{prefix}_SHA256}}"', build, name)
        self.assertIn("install-pinned-archive.sh", build)
        self.assertIn("android-licenses/*", build)

    def test_hosted_only_steps_stay_guarded_in_the_routed_android_legs(self):
        full = FLUTTER_FULL.read_text()
        self.assertRegex(full, r"- if: runner\.environment == 'github-hosted'\n\s+uses: \./rules_flutter/\.github/actions/free-disk")
        # The swap and KVM steps of the routed legs are answered by the sudo shim (see test_scripts).
        shim = (OPS / "sudo-shim.sh").read_text()
        for needle in ("udevadm", "extra.swap", "bazel.swap"):
            self.assertIn(needle, shim)

    def test_android_routing_uses_the_pull_request_switch_and_fork_guard(self):
        ci = FLUTTER_CI.read_text()
        job = ci[ci.index("\n  e2e-linux-android:\n"):ci.index("\n  e2e-linux-examples:\n")]
        line = next(l for l in job.splitlines() if l.strip().startswith("runs-on:"))
        for part in ("github.event_name == 'pull_request'", "head.repo.full_name == github.repository",
                     "vars.CI_PR_RUNNER == 'xeon'", "matrix.xeon", "aird-xeon", "'ubuntu-latest'"):
            self.assertIn(part, line)
        self.assertEqual(len(re.findall(r"(?m)^\s+xeon: true$", job)), 0)  # none routed: Xeon has 2 slots
        self.assertNotIn("TMPDIR", job)  # the image sets it

    def test_full_nightly_android_routing_uses_the_linux_switch(self):
        full = FLUTTER_FULL.read_text()
        job = full[full.index("\n  e2e-linux-nightly:\n"):full.index("\n  e2e-android-linux-sandbox:\n")]
        line = next(l for l in job.splitlines() if l.strip().startswith("runs-on:"))
        self.assertIn("vars.CI_LINUX_RUNNER == 'xeon'", line)
        self.assertIn("head.repo.full_name == github.repository", line)


if __name__ == "__main__":
    unittest.main()
