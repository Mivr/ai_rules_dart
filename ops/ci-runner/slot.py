#!/usr/bin/env python3
"""One runner slot: register one just-in-time ephemeral runner, run one job in a fresh container, repeat.

Run by systemd (`aird-runner@N.service`). Python standard library only; no third-party packages.

Security shape (ops/ci-runner/SECURITY.md):
  * The only long-lived credential is a fine-grained token file on the host (mode 600, never mounted into a
    container, never printed). It creates runner configurations for Mivr/ai_rules_dart and, in the perf night window
    (perf_window.py), switches the repo variable CI_PR_RUNNER to hosted and back. A fine-grained token needs
    "Administration: read and write" for the first and "Variables: read and write" for the second; without the
    second the night switch logs `ERROR route` every night and stays inert. This widens what the host token is used for.
  * The container gets a single-use JIT configuration on stdin, no host mounts except an optional read-only
    cache directory, no capabilities, a pids/cpu/memory limit and the firewalled `aird-ci` docker network.
  * `--rm` and a fresh anonymous work volume: nothing a job writes survives it.
  * Each slot is pinned to its own block of `--cpus` host CPUs (`--cpuset auto`), so `nproc` in the job equals its
    CPU limit: with only a CFS quota the job sees every host CPU, Bazel and the Dart VM size their thread pools for
    56 cores and the quota throttles them into test timeouts.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

REPO = "Mivr/ai_rules_dart"
API = "https://api.github.com"
DEFAULT_LABELS = ("self-hosted", "linux", "x64", "aird-xeon")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,40}$")
BACKOFF = (15, 30, 60, 120, 300)


class SlotError(RuntimeError):
    """Something this supervisor needs failed; the message names what."""


def read_token(path: Path) -> str:
    """The token in `path`; refuses a missing file, an empty one and one other users can read."""
    try:
        st = path.stat()
    except OSError as exc:
        raise SlotError(f"cannot read the GitHub token file {path}: {exc.strerror or exc}") from exc
    if st.st_mode & 0o077:
        raise SlotError(f"{path} must be mode 600 (it is {oct(st.st_mode & 0o777)}): it can register runners")
    token = path.read_text().strip()
    if not token:
        raise SlotError(f"the GitHub token file {path} is empty")
    return token


def read_image(path: Path) -> str:
    """The image name in `path` (written by install.sh and maintain.sh after each build)."""
    try:
        image = path.read_text().strip()
    except OSError as exc:
        raise SlotError(f"cannot read the image file {path}: {exc.strerror or exc}") from exc
    if not re.fullmatch(r"aird-ci-runner:[0-9a-f]{12}", image):
        raise SlotError(f"{path} must hold aird-ci-runner:<12 hex digits>, got {image!r}")
    return image


def github(method: str, path: str, token: str, body: dict | None = None, opener=urllib.request.urlopen) -> dict:
    """One GitHub REST call; raises SlotError naming the call and the HTTP status, never the token."""
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(f"{API}{path}", data=data, method=method, headers={
        "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "aird-ci-slot"})
    try:
        with opener(req, timeout=30) as resp:
            raw, status = resp.read(), getattr(resp, "status", "?")
    except urllib.error.HTTPError as exc:
        raise SlotError(f"GitHub {method} {path} failed: HTTP {exc.code} {exc.reason}") from exc
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise SlotError(f"GitHub {method} {path} failed: {exc}") from exc
    try:
        return json.loads(raw) if raw else {}
    except (ValueError, KeyError) as exc:
        raise SlotError(f"GitHub {method} {path} failed: HTTP {status} with a body that is not JSON ({type(exc).__name__})") from exc


def jit_config(name: str, labels: tuple[str, ...], token: str, api=github) -> tuple[int, str]:
    """(runner id, encoded JIT configuration) for a new ephemeral runner called `name`."""
    out = api("POST", f"/repos/{REPO}/actions/runners/generate-jitconfig", token,
              {"name": name, "runner_group_id": 1, "labels": list(labels), "work_folder": "_work"})
    try:
        return int(out["runner"]["id"]), str(out["encoded_jit_config"])
    except (KeyError, TypeError, ValueError) as exc:
        raise SlotError(f"generate-jitconfig for {name} returned no runner id or configuration") from exc


def host_cpu_count() -> int:
    """The host's CPU count for `--cpuset auto`. AIRD_SLOT_HOST_CPUS replaces it (the tests pin the layout of the
    Xeon host whatever machine they run on); production leaves it unset and reads the real count."""
    raw = os.environ.get("AIRD_SLOT_HOST_CPUS", "")
    if not raw:
        return os.cpu_count() or 1
    if not re.fullmatch(r"[1-9][0-9]*", raw):
        raise SlotError(f"AIRD_SLOT_HOST_CPUS must be a positive integer, got {raw!r}")
    return int(raw)


def cpuset_for(slot: str, cpus: int, host_cpus: int) -> str:
    """The CPU block of slot N (the number after the slot name's last '-'): slot 1 takes the top `cpus` CPUs,
    slot 2 the block below it, and so on, so the slots of one host never share a CPU."""
    m = re.search(r"-([1-9][0-9]*)$", slot)
    if not m:
        raise SlotError(f"--cpuset auto needs a slot name ending in -<number>, got {slot!r}")
    index = int(m.group(1))
    hi = host_cpus - (index - 1) * cpus - 1
    lo = hi - cpus + 1
    if lo < 0:
        raise SlotError(f"slot {slot}: {index} slots of {cpus} CPUs do not fit in {host_cpus} host CPUs")
    return f"{lo}-{hi}"


OVERLAY_MOUNT = "/home/runner/.cache/aird-repos"
VOLUME_RM_TRIES = 5


def overlay_lower(opts: argparse.Namespace) -> Path | None:
    """The published repository seed (`<ro cache>/repos`, a symlink the warm-up swaps), resolved now, or None when
    overlays are off or the warm-up has published nothing yet."""
    if not opts.repo_overlay_dir or not opts.ro_cache:
        return None
    seed = Path(opts.ro_cache) / "repos"
    return seed.resolve() if seed.is_dir() else None


def make_overlay(name: str, opts: argparse.Namespace, run=subprocess.run) -> str | None:
    """A per-job writable view of the seed, without copying it: a docker local volume that is an overlayfs with the
    seed as its read-only lower directory and an empty upper directory of the job. Returns the volume name, or
    None (and says so) when there is no seed to lay it over. A seed of 10 GB and more is why it is not copied: the
    copy took over 20 minutes on a loaded host, the overlay costs nothing."""
    lower = overlay_lower(opts)
    if lower is None:
        if opts.repo_overlay_dir:
            print(f"slot: WARNING: no repository seed at {Path(opts.ro_cache) / 'repos'}; {name} downloads cold",
                  file=sys.stderr, flush=True)
        return None
    base = Path(opts.repo_overlay_dir) / name
    try:
        (base / "upper").mkdir(parents=True)
        (base / "work").mkdir()
        # The merged root has the owner and mode of the upper directory, and the job writes as the image's runner
        # user, whose uid this process (not root) cannot chown to: open the directory to every uid instead. The
        # parent is private to this user, and root's docker reaches the upper directory through it.
        base.chmod(0o711)
        (base / "upper").chmod(0o777)
    except OSError as exc:
        raise SlotError(f"cannot create the overlay directories {base}: {exc.strerror or exc}") from exc
    volume = f"aird-repos-{name}"
    done = run(["docker", "volume", "create", "--driver", "local", "--opt", "type=overlay", "--opt", "device=overlay",
                "--opt", f"o=lowerdir={lower},upperdir={base / 'upper'},workdir={base / 'work'}", volume],
               check=False, capture_output=True, text=True)
    if done.returncode != 0:
        drop_overlay(name, opts, run)
        raise SlotError(f"docker volume create {volume} (lower {lower}) failed: {(done.stderr or '').strip()}")
    return volume


def drop_overlay(name: str, opts: argparse.Namespace, run=subprocess.run, sleep=time.sleep) -> bool:
    """Remove the job's overlay volume and its upper and work directories; True when both are gone. The volume goes
    first and is retried, because `docker run --rm` can still be releasing it: the directories are never deleted
    under a volume that is still there (that would break a live mount), they stay for the sweep at the next slot
    start. The work directory is root's, so a container running as root removes the directories."""
    if not opts.repo_overlay_dir:
        return True
    base = Path(opts.repo_overlay_dir) / name
    volume = f"aird-repos-{name}"
    err = ""
    for attempt in range(VOLUME_RM_TRIES):
        done = run(["docker", "volume", "rm", "-f", volume], check=False, capture_output=True, text=True)
        if done.returncode == 0:
            break
        err = (done.stderr or "").strip()
        if attempt + 1 < VOLUME_RM_TRIES:
            sleep(2)
    else:
        print(f"slot: WARNING: cannot remove the volume {volume} ({err}); its directory {base} stays for the sweep",
              file=sys.stderr, flush=True)
        return False
    return remove_overlay_dir(base, opts, run)


def remove_overlay_dir(base: Path, opts: argparse.Namespace, run=subprocess.run) -> bool:
    """`rm -rf` of one overlay directory by a root container (the work directory is root's); True when it is gone."""
    if not base.exists():
        return True
    done = run(["docker", "run", "--rm", "--user", "0", "--network", "none", "-v", f"{opts.repo_overlay_dir}:/o",
                "--entrypoint", "rm", opts.image, "-rf", f"/o/{base.name}"], check=False, capture_output=True, text=True)
    if done.returncode != 0:
        print(f"slot: WARNING: cannot remove the overlay {base}: {(done.stderr or '').strip()}", file=sys.stderr,
              flush=True)
        return False
    return True


def sweep_own_overlays(opts: argparse.Namespace, run=subprocess.run) -> int:
    """At slot start: remove the volumes and directories of this slot's earlier jobs (a SIGKILL or an OOM of this
    process leaves them; ExecStopPost has removed their containers, and one slot runs one job at a time, so none is
    in use). Only names that begin with `<slot>-` are touched, so another slot's job is never. Returns how many."""
    if not opts.repo_overlay_dir:
        return 0
    prefix = f"{opts.slot}-"
    done = run(["docker", "volume", "ls", "-q", "--filter", f"name=aird-repos-{prefix}"], check=False,
               capture_output=True, text=True)
    if done.returncode != 0:
        raise SlotError(f"docker volume ls failed: {(done.stderr or '').strip()}")
    names = [v[len("aird-repos-"):] for v in done.stdout.split() if v.startswith(f"aird-repos-{prefix}")]
    root = Path(opts.repo_overlay_dir)
    if root.is_dir():
        names += [d.name for d in root.iterdir() if d.name.startswith(prefix) and d.name not in names]
    for n in names:
        if opts.image_file:
            opts.image = read_image(opts.image_file)
        drop_overlay(n, opts, run)
        print(f"slot: removed the leftover overlay {n}", flush=True)
    return len(names)


def docker_args(name: str, opts: argparse.Namespace, overlay: str | None = None, no_seed: bool = False) -> list[str]:
    """The `docker run` command line of one job container (everything except the JIT configuration)."""
    args = [
        "docker", "run", "--rm", "-i", "--name", name, "--hostname", name,
        "--cpus", str(opts.cpus), *(["--cpuset-cpus", opts.cpuset] if opts.cpuset else []),
        "--memory", opts.memory, "--memory-swap", opts.memory,
        "--pids-limit", "8192", "--cap-drop", "ALL", "--network", opts.network,
        # Bazel's linux-sandbox needs user/mount/pid namespaces and a fresh /proc: seccomp-ci.json is Docker's
        # default profile plus those syscalls, and AppArmor/maskedpaths must not block the mounts.
        "--security-opt", f"seccomp={opts.seccomp}", "--security-opt", "apparmor=unconfined",
        "--security-opt", "systempaths=unconfined", "--security-opt", "no-new-privileges",
        "--label", "aird-ci=1", "--label", f"aird-slot={opts.slot}", "--stop-timeout", "30",
        "-v", "/home/runner/work",  # anonymous volume, removed with the container by --rm
        "--tmpfs", "/tmp:rw,exec,size=8g",
    ]
    if opts.kvm_gid is not None:
        args += ["--device", "/dev/kvm", "--group-add", str(opts.kvm_gid)]
    if opts.ro_cache:
        args += ["-v", f"{opts.ro_cache}:/opt/aird-cache:ro"]
    for m in opts.mount:
        host = m.split(":", 1)[0]
        if not Path(host).is_dir():
            raise SlotError(f"--mount {m}: {host} is not a directory (install.sh creates it; docker would make a root-owned one)")
        args += ["-v", m]
    if overlay:
        # The writable view of the seed; ci_remote_cache.sh makes it the job's repository cache.
        args += ["-v", f"{overlay}:{OVERLAY_MOUNT}", "-e", f"AIRD_REPO_OVERLAY={OVERLAY_MOUNT}"]
    elif no_seed:
        # ci_remote_cache.sh turns this into a ::warning:: and a summary line of the job.
        args += ["-e", "AIRD_REPO_OVERLAY_MISSING=1"]
    if opts.cache_endpoint:
        # The runner process inherits the container environment and hands it to every job step, so
        # ci_remote_cache.sh reads the endpoint the host was installed with (install.sh --cache).
        args += ["-e", f"AIRD_CACHE_ENDPOINT={opts.cache_endpoint}"]
    args += ["-e", f"AIRD_SLOT={opts.slot}", opts.image]
    return args


# The container this process started and has not seen exit; a stop signal removes it (see stop_handler).
ACTIVE: dict[str, str | None] = {"name": None}


def remove_active(run=subprocess.run) -> None:
    """`docker rm -f` the running job container, if any. `docker run -i` outlives this process, and so would its
    registered runner, so every exit path of a stop signal goes through here."""
    name = ACTIVE["name"]
    if not name:
        return
    try:
        done = run(["docker", "rm", "-f", name], check=False, capture_output=True, text=True)
    except OSError as exc:
        print(f"slot: WARNING: cannot run docker to remove {name}: {exc.strerror or exc}", file=sys.stderr, flush=True)
        return
    if done.returncode != 0:
        print(f"slot: WARNING: docker rm -f {name} failed: {(done.stderr or '').strip()}", file=sys.stderr, flush=True)


def run_job(name: str, jit: str, opts: argparse.Namespace, run=subprocess.run) -> int:
    """Run one container to completion; kill it if it outlives the job limit. Returns docker's exit code."""
    ACTIVE["name"] = name
    overlay = make_overlay(name, opts, run)
    no_seed = overlay is None and bool(opts.repo_overlay_dir)
    try:
        done = run(docker_args(name, opts, overlay, no_seed), input=jit + "\n", text=True, timeout=opts.max_job_seconds,
                   check=False)
    except subprocess.TimeoutExpired:
        run(["docker", "rm", "-f", name], check=False)
        raise SlotError(f"container {name} ran longer than {opts.max_job_seconds}s and was removed") from None
    except OSError as exc:
        raise SlotError(f"cannot start docker for {name}: {exc.strerror or exc}") from exc
    finally:
        ACTIVE["name"] = None
        if overlay:
            drop_overlay(name, opts, run)
    return done.returncode


def forget_runner(runner_id: int, token: str, api=github) -> None:
    """Delete the runner record; an ephemeral runner that ran a job is already gone, so 404 is normal."""
    try:
        api("DELETE", f"/repos/{REPO}/actions/runners/{runner_id}", token)
    except SlotError as exc:
        if "HTTP 404" not in str(exc):
            print(f"slot: WARNING: could not delete runner {runner_id}: {exc}", file=sys.stderr, flush=True)


def one_round(opts: argparse.Namespace, n: int, api=github, run=subprocess.run) -> int:
    """Register, run one job, clean up. Returns the container's exit code."""
    token = read_token(opts.token_file)
    if opts.image_file:
        opts.image = read_image(opts.image_file)
    name = f"{opts.slot}-{int(time.time())}-{n}"
    runner_id, jit = jit_config(name, opts.labels, token, api)
    print(f"slot: runner {name} (id {runner_id}) registered, waiting for a job", flush=True)
    try:
        return run_job(name, jit, opts, run)
    finally:
        forget_runner(runner_id, token, api)


def parse(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--slot", required=True, help="slot name, e.g. aird-xeon72-1")
    p.add_argument("--image", default="", help="aird-ci-runner:<id> built by build.sh")
    p.add_argument("--image-file", type=Path, default=None, help="file holding the image name, read before each job")
    p.add_argument("--token-file", type=Path, required=True)
    p.add_argument("--seccomp", type=Path, default=Path(__file__).resolve().parent / "seccomp-ci.json")
    p.add_argument("--network", default="aird-ci")
    p.add_argument("--cpus", type=int, default=12)
    p.add_argument("--cpuset", default="auto",
                   help="host CPUs of the job: 'auto' (a block per slot number), 'none', or a list such as 0-9")
    p.add_argument("--memory", default="24g")
    p.add_argument("--kvm-gid", type=int, default=None, help="group id of /dev/kvm; omit to give no KVM")
    p.add_argument("--ro-cache", default="", help="host directory mounted read-only at /opt/aird-cache")
    p.add_argument("--repo-overlay-dir", default="",
                   help="host directory for the per-job overlays of the repository seed (needs --ro-cache)")
    p.add_argument("--cache-endpoint", default="", help="HOST:PORT of the remote cache, passed to jobs as AIRD_CACHE_ENDPOINT")
    p.add_argument("--labels", default=",".join(DEFAULT_LABELS))
    p.add_argument("--max-job-seconds", type=int, default=7 * 3600)
    p.add_argument("--pause-file", type=Path, action="append", default=[],
                   help="while any of these files exists no runner is registered (repeatable)")
    p.add_argument("--mount", action="append", default=[], metavar="HOST:CONTAINER",
                   help="a read-write host directory mounted into the job container (repeatable; absolute paths)")
    opts = p.parse_args(argv)
    if bool(opts.image) == bool(opts.image_file):
        p.error("give exactly one of --image and --image-file")
    if opts.repo_overlay_dir and not opts.ro_cache:
        p.error("--repo-overlay-dir needs --ro-cache")
    if opts.cache_endpoint and not re.fullmatch(r"[A-Za-z0-9.-]+:[0-9]{1,5}", opts.cache_endpoint):
        p.error(f"--cache-endpoint must be HOST:PORT, got {opts.cache_endpoint!r}")
    if not NAME_RE.match(opts.slot):
        p.error(f"--slot must match {NAME_RE.pattern}, got {opts.slot!r}")
    if opts.cpuset == "none":
        opts.cpuset = ""
    elif opts.cpuset == "auto":
        try:
            opts.cpuset = cpuset_for(opts.slot, opts.cpus, host_cpu_count())
        except SlotError as exc:
            p.error(str(exc))
    elif not re.fullmatch(r"[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*", opts.cpuset):
        p.error(f"--cpuset must be auto, none or a CPU list such as 0-9, got {opts.cpuset!r}")
    opts.labels = tuple(x for x in opts.labels.split(",") if x)
    # A runner takes every job whose labels are a subset of its own, so the labels decide which jobs land here.
    if "perf61k" in opts.labels:
        if "aird-xeon" in opts.labels:
            p.error("a perf61k slot must not carry aird-xeon: it would take pull request jobs")
    elif "aird-xeon" not in opts.labels:
        p.error("--labels must include aird-xeon (or perf61k) so no other repository's job can land here")
    for m in opts.mount:
        if not re.fullmatch(r"/[A-Za-z0-9_./-]+:/[A-Za-z0-9_./-]+", m):
            p.error(f"--mount must be /host/dir:/container/dir, got {m!r}")
    return opts


def main(argv: list[str]) -> int:
    opts = parse(argv)
    stop = {"now": False}

    def stop_handler(*_):
        stop.update(now=True)
        remove_active()

    signal.signal(signal.SIGTERM, stop_handler)
    signal.signal(signal.SIGINT, stop_handler)
    n, failures = 0, 0
    try:
        sweep_own_overlays(opts)
    except SlotError as exc:
        print(f"slot: WARNING: {exc}", file=sys.stderr, flush=True)
    while not stop["now"]:
        held = [f for f in opts.pause_file if f.exists()]
        if held:
            print(f"slot: paused ({held[0]} exists)", flush=True)
            time.sleep(30)
            continue
        n += 1
        try:
            rc = one_round(opts, n)
            failures = 0
            print(f"slot: container {opts.slot} round {n} exited {rc}", flush=True)
        except SlotError as exc:
            delay = BACKOFF[min(failures, len(BACKOFF) - 1)]
            failures += 1
            print(f"slot: ERROR: {exc}; retrying in {delay}s", file=sys.stderr, flush=True)
            time.sleep(delay)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
