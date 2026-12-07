"""Every container path slot.py mounts under /home/runner must have its parent directories owned by the job user.

Docker creates a missing parent of a mount point as root:root 0755. With the seed overlay mounted at
/home/runner/.cache/aird-repos and no /home/runner/.cache in the image, bazelisk and the Bazel disk cache could not
create anything under ~/.cache.
"""
import re
import sys
import tempfile
import unittest
from pathlib import Path

OPS = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(OPS))
import slot  # noqa: E402

HOME = Path("/home/runner")
# Directories the workflows write under $HOME (bazelisk, the Bazel disk cache, prek, ...) all live in ~/.cache.
WORKFLOW_HOME_DIRS = [HOME / ".cache"]


def dockerfile_owned_dirs() -> set[Path]:
    """Paths made by `install -d ... -o runner ...` or `mkdir` + `chown runner` RUN steps, joined over line breaks."""
    text = re.sub(r"\\\n\s*", " ", (OPS / "Dockerfile").read_text())
    owned: set[Path] = set()
    for line in text.splitlines():
        for cmd in re.split(r";|&&", line):
            m = re.search(r"install\s+-d\s+(.*)", cmd)
            if not m:
                continue
            words = m.group(1).split()
            if "runner" not in words and not re.search(r"-o\s*\S*runner|-o\s*\$\{?UID", m.group(1)):
                continue
            owned.update(Path(w) for w in words if w.startswith("/home/runner"))
    return owned


def mount_destinations() -> list[str]:
    with tempfile.TemporaryDirectory() as tmp:
        token = Path(tmp) / "tok"
        token.write_text("fake\n")
        token.chmod(0o600)
        opts = slot.parse(["--slot", "aird-x-1", "--image", "aird-ci-runner:x", "--token-file", str(token),
                           "--cpus", "1", "--cpuset", "none"])
    args = slot.docker_args("n", opts, overlay="vol")
    dests = []
    for flag, value in zip(args, args[1:]):
        if flag == "-v":
            parts = value.split(":")
            dests.append(parts[1] if len(parts) > 1 else parts[0])
    return dests


class MountParentsTest(unittest.TestCase):
    def test_mounts_under_home_are_found(self):
        self.assertIn(slot.OVERLAY_MOUNT, mount_destinations())

    def test_parents_of_every_home_mount_are_owned_by_runner(self):
        owned = dockerfile_owned_dirs()
        for dest in mount_destinations():
            p = Path(dest)
            if HOME not in p.parents:
                continue
            for parent in p.parents:
                if parent == HOME:
                    break
                self.assertIn(parent, owned, f"{dest}: docker would create {parent} as root; the Dockerfile must "
                              "`install -d -o runner` it")

    def test_workflow_home_dirs_are_owned_by_runner(self):
        owned = dockerfile_owned_dirs()
        for d in WORKFLOW_HOME_DIRS:
            self.assertIn(d, owned, f"{d} is not created owned by runner in the Dockerfile")


if __name__ == "__main__":
    unittest.main()
