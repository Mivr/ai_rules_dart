#!/usr/bin/env python3
"""The night window of the perf61k slot: drain the PR slots, start the perf slot; stop it again in the morning.

Run by systemd timers as root (`aird-perf61k-start.service`, `aird-perf61k-stop.service`) and, while the perf slot runs,
by `aird-perf61k-sampler.service`. Python standard library only.

  perf_window.py start    02:00 EET: stop the PR slots from taking jobs, wait for the running ones (and for the cache
                          warm-up), check that nothing else uses the perf CPUs, start aird-runner-perf.service. If the
                          host is not quiet by the deadline the night is SKIPPED; after --alert-after skips in a row the
                          unit FAILS (exit 3) with an ALERT line.
  perf_window.py stop     06:30: no new perf job; wait for a running one up to the grace; stop the unit; resume the PR slots.
  perf_window.py guard    ExecStopPost of both services: resume the PR slots unless the perf unit is running.
  perf_window.py sample   while the perf slot runs: per-CPU use of the perf CPUs and the CPU time of processes that are
                          not the perf job, one JSON line per interval, next to window.json.

The PR slots stop registering runners while `<run dir>/PAUSE-PR` exists (/run: a reboot clears it, so a reboot in the
window can never keep them paused). EVERY exit path of start and stop, including SIGTERM and a systemd timeout, removes it
unless the perf unit is running; a drain that fails half way resumes the PR slots too.

Draining never kills a running job. A PR runner container is idle when it has no Runner.Worker process; to remove it
the runner is first DEREGISTERED with GitHub (the API refuses, 422, for a runner that has a job), so no job can be
assigned between the check and the `docker rm -f`. Every decision is printed with its reason.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

import slot

UNIT = "aird-runner-perf.service"
VARIABLE = "CI_PR_RUNNER"  # repo variable that routes PR jobs: "xeon" sends them to the PR slots, which are paused at night
WORKER = "Runner.Worker"
CLK_TCK = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100


class WindowError(RuntimeError):
    """Something the window needs failed; the message names what."""


def say(msg: str) -> None:
    print(f"perf_window: {msg}", flush=True)


def sh(argv: list[str], run=subprocess.run) -> str:
    """Run a command; the stdout, or a WindowError naming the command and its stderr."""
    try:
        done = run(argv, check=False, capture_output=True, text=True)
    except OSError as exc:
        raise WindowError(f"cannot run {argv[0]}: {exc.strerror or exc}") from exc
    if done.returncode != 0:
        raise WindowError(f"{' '.join(argv)} failed ({done.returncode}): {(done.stderr or '').strip()}")
    return done.stdout


def gone(exc: WindowError) -> bool:
    """A docker error that only says the container ended between two calls."""
    return "No such container" in str(exc) or "is not running" in str(exc)


def parse_cpuset(spec: str) -> list[int]:
    out: list[int] = []
    for part in spec.split(","):
        lo, _, hi = part.strip().partition("-")
        out += range(int(lo), int(hi or lo) + 1)
    return out


# ---- what is using the CPUs --------------------------------------------------------------------------------------

class ProcSampler:
    """Per-CPU use and per-process CPU time from /proc, over an interval. `root` is injectable for tests."""

    def __init__(self, root: Path = Path("/proc"), sleep=time.sleep):
        self.root, self.sleep = root, sleep

    def cpu_times(self) -> dict[int, tuple[int, int]]:
        out = {}
        for line in (self.root / "stat").read_text().splitlines():
            f = line.split()
            if f and f[0].startswith("cpu") and f[0] != "cpu":
                vals = [int(x) for x in f[1:9]]
                out[int(f[0][3:])] = (vals[0] + vals[1] + vals[2] + vals[5] + vals[6] + vals[7], sum(vals))
        return out

    def procs(self, cpus: set[int], exclude: tuple[str, ...]) -> dict[int, tuple[str, float]]:
        """{pid: (comm, cpu seconds so far)} of processes allowed on any of `cpus`, other than those in a cgroup
        whose path contains one of `exclude` (the perf job container)."""
        out = {}
        for d in self.root.iterdir():
            if not d.name.isdigit():
                continue
            try:
                status = (d / "status").read_text()
                allowed = next((ln.split(":", 1)[1].strip() for ln in status.splitlines() if ln.startswith("Cpus_allowed_list")), "")
                if not allowed or not cpus & set(parse_cpuset(allowed)):
                    continue
                if exclude and any(e in (d / "cgroup").read_text() for e in exclude):
                    continue
                stat = (d / "stat").read_text()
                comm = stat[stat.index("(") + 1:stat.rindex(")")]
                f = stat[stat.rindex(")") + 2:].split()
                out[int(d.name)] = (comm, (int(f[11]) + int(f[12])) / CLK_TCK)
            except (OSError, ValueError, IndexError):
                continue  # the process ended while it was read
        return out

    def sample(self, cpus: list[int], seconds: float, exclude: tuple[str, ...] = ()) -> dict:
        """Over `seconds`: mean use (percent) of `cpus`, and the processes (not in `exclude`) that were allowed on
        them and used more than 0.05 of a CPU, as {comm: cores}."""
        want = set(cpus)
        t0, p0 = self.cpu_times(), self.procs(want, exclude)
        self.sleep(seconds)
        t1, p1 = self.cpu_times(), self.procs(want, exclude)
        used = [100.0 * (t1[c][0] - t0[c][0]) / max(1, t1[c][1] - t0[c][1]) for c in cpus if c in t0 and c in t1]
        foreign: dict[str, float] = {}
        for pid, (comm, secs) in p1.items():
            if pid in p0 and (cores := (secs - p0[pid][1]) / seconds) > 0.05:
                foreign[comm] = round(foreign.get(comm, 0.0) + cores, 2)
        return {"util_pct": round(sum(used) / len(used), 1) if used else 0.0,
                "foreign_cores": round(sum(foreign.values()), 2), "foreign": foreign}


def foreign_reason(s: dict, opts: argparse.Namespace) -> str | None:
    if s["util_pct"] > opts.max_cpu_util:
        return f"the perf CPUs {opts.cpuset} are {s['util_pct']}% busy over {opts.sample_seconds}s (limit {opts.max_cpu_util}%)"
    if s["foreign_cores"] > opts.max_foreign_cores:
        top = ", ".join(f"{k} {v}" for k, v in sorted(s["foreign"].items(), key=lambda kv: -kv[1])[:3])
        return f"processes allowed on the perf CPUs use {s['foreign_cores']} cores: {top} (limit {opts.max_foreign_cores})"
    return None


# ---- the PR slots ------------------------------------------------------------------------------------------------

class Window:
    def __init__(self, opts: argparse.Namespace, run=subprocess.run, clock=time.monotonic, sleep=time.sleep,
                 api=slot.github, sampler: ProcSampler | None = None, free=lambda p: shutil.disk_usage(p).free / 2**30):
        self.o, self.run, self.clock, self.sleep, self.api, self.free = opts, run, clock, sleep, api, free
        self.sampler = sampler or ProcSampler(sleep=sleep)
        self.pause_pr = opts.run_dir / "PAUSE-PR"
        self.pause_perf = opts.run_dir / "PAUSE-PERF"
        self.vol = opts.state / "perf61k"
        self.route_file = opts.state / "perf61k" / "route-prev"

    # -- docker --
    def containers(self) -> dict[str, str]:
        """{name: slot} of the CI containers (label aird-ci=1); the warm-up has no slot label."""
        out = sh(["docker", "ps", "--filter", "label=aird-ci=1", "--format", '{{.Names}} {{.Label "aird-slot"}}'], self.run)
        rows = (ln.split() for ln in out.splitlines() if ln.strip())
        return {r[0]: (r[1] if len(r) > 1 else "") for r in rows}

    def has_worker(self, name: str) -> bool | None:
        """True when the container runs a job, False when it waits for one, None when it is gone."""
        try:
            return WORKER in sh(["docker", "top", name], self.run)
        except WindowError as exc:
            if gone(exc):
                return None
            raise

    def remove(self, name: str) -> None:
        try:
            sh(["docker", "rm", "-f", name], self.run)
        except WindowError as exc:
            if not gone(exc):
                raise

    def deregister(self, name: str) -> bool:
        """Deregister the runner called `name`. True when it is gone or was never registered, False when GitHub says
        it has a job (HTTP 422): then it is busy, whatever docker top said a moment ago."""
        token = slot.read_token(self.o.token_file)
        ids = [r["id"] for r in self.runners(token) if r.get("name") == name]
        for rid in ids:
            try:
                self.api("DELETE", f"/repos/{slot.REPO}/actions/runners/{rid}", token)
            except slot.SlotError as exc:
                if "HTTP 422" in str(exc):
                    return False
                if "HTTP 404" not in str(exc):
                    raise WindowError(f"cannot deregister runner {name}: {exc}") from exc
        return True

    def runners(self, token: str) -> list[dict]:
        """Every registered runner of the repository, all pages (100 a page)."""
        out: list[dict] = []
        page = 1
        while True:
            got = self.api("GET", f"/repos/{slot.REPO}/actions/runners?per_page=100&page={page}", token).get("runners", [])
            out += got
            if len(got) < 100:
                return out
            page += 1

    def retire_idle(self, name: str) -> bool:
        """Remove an idle PR runner container without ever removing one that has, or is given, a job.
        True when it is gone, False when it turned out busy."""
        if not self.deregister(name):
            return False
        if self.has_worker(name):  # a job started before the deregistration took hold
            return False
        say(f"removing idle PR runner container {name} (its runner is deregistered)")
        self.remove(name)
        return True

    def container_blockers(self) -> list[str]:
        out = []
        for name, slot_name in self.containers().items():
            if slot_name == self.o.perf_slot_name:
                continue
            if not slot_name:  # the cache warm-up (aird-warm-*): never removed, always waited for
                out.append(f"{name} (not a runner slot: the cache warm-up or a manual job)")
                continue
            busy = self.has_worker(name)
            if busy is None:
                continue
            if busy or not self.retire_idle(name):
                out.append(f"PR job in {name}")
        return out

    # -- one look at the host --
    def blockers(self) -> str | None:
        found = self.container_blockers()
        if found:
            return f"{len(found)} still running: {', '.join(found)}"
        s = self.sampler.sample(parse_cpuset(self.o.cpuset), self.o.sample_seconds)
        return foreign_reason(s, self.o)

    def drain(self) -> str | None:
        """None when the host is ready, or the reason the night must be skipped."""
        deadline = self.clock() + self.o.drain_seconds
        while True:
            reason = self.blockers()
            if reason is None:
                return None
            if self.clock() >= deadline:
                return f"{reason}, at the deadline ({self.o.drain_seconds}s)"
            say(f"waiting: {reason}")
            self.sleep(self.o.poll)

    # -- skips --
    def skipped(self, reason: str) -> int:
        self.vol.mkdir(parents=True, exist_ok=True)
        f = self.vol / "consecutive-skips"
        n = self.previous_skips(f) + 1
        f.write_text(f"{n}\n")
        (self.vol / "last-skip.txt").write_text(f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')} {reason}\n")
        say(f"SKIP the night ({n} in a row), PR slots resumed: {reason}")
        if n >= self.o.alert_after:
            print(f"<3>perf_window: ALERT: {n} nights in a row skipped; the perf gate is not running. Last reason: {reason}",
                  flush=True)
            return 3
        return 0

    @staticmethod
    def previous_skips(f: Path) -> int:
        if not f.exists():
            return 0
        try:
            return int(f.read_text().strip() or 0)
        except ValueError:
            say(f"WARNING: {f} is not a number ({f.read_text()[:40]!r}); counting from 0")
            return 0

    # -- the two commands --
    def start(self) -> int:
        if (self.o.state / "PAUSE").exists():
            say(f"SKIP the night: {self.o.state / 'PAUSE'} exists (all slots paused by hand)")
            return 0
        ready = False
        try:
            self.o.run_dir.mkdir(parents=True, exist_ok=True)
            self.o.run_dir.chmod(0o755)  # the slots run as the host user and read the pause files
            self.pause_pr.write_text("perf61k night window\n")
            self.route_to_hosted()
            self.pause_perf.unlink(missing_ok=True)
            reason = None
            if (gb := self.free(self.o.state)) < self.o.min_free_gb:
                reason = f"only {gb:.1f} GB free under {self.o.state}, need {self.o.min_free_gb}"
            else:
                # One slot round: a slot that passed its pause check just before the file appeared is registering
                # a runner and is not in `docker ps` yet.
                self.sleep(self.o.settle_seconds)
                reason = self.drain()
            if reason:
                return self.skipped(reason)
            self.vol.joinpath("work").mkdir(parents=True, exist_ok=True)
            self.rotate_samples()
            facts = self.facts(self.free(self.o.state))
            if facts["governors"] != ["performance"]:
                say(f"WARNING: cpufreq governor of the perf cpuset is {facts['governors']}, not performance; "
                    "this script never changes it (see the README)")
            (self.vol / "work" / "window.json").write_text(json.dumps(facts, indent=2) + "\n")
            sh(["systemctl", "start", UNIT], self.run)  # a SIGTERM from here on finds the unit running: see finally
            ready = True
            (self.vol / "consecutive-skips").write_text("0\n")
            say(f"started {UNIT}: {json.dumps(facts)}")
            return 0
        except WindowError as exc:
            self.skipped(f"error: {exc}")
            raise
        finally:
            # Every way out resumes the PR slots unless the perf unit runs. `ready` is set after `systemctl start`
            # returns, so a signal in between would otherwise resume them under a running perf job: ask systemd.
            if not ready and not self.unit_running():
                self.pause_pr.unlink(missing_ok=True)
                self.route_back()

    def variable(self, method: str, token: str, value: str | None = None) -> dict:
        path = f"/repos/{slot.REPO}/actions/variables/{VARIABLE}"
        return self.api(method, path, token, None if value is None else {"name": VARIABLE, "value": value})

    def route_to_hosted(self) -> None:
        """Night: while the PR slots are paused, PR jobs must not be routed to them (they would queue until morning).
        Always reads the variable. xeon: (re)write route-prev as xeon, then set hosted. hosted: leave route-prev as it
        is (a file left by a failed restore still says xeon). Never raises: a failure is an ERROR line (the night goes
        on; the jobs of that night may queue)."""
        try:
            token = slot.read_token(self.o.token_file)
            now = self.variable("GET", token).get("value")
            if now != "xeon":
                kept = f"; {self.route_file.name} kept" if self.route_file.exists() else ""
                say(f"route: {VARIABLE} is {now!r}: left alone{kept}")
                return
            self.route_file.parent.mkdir(parents=True, exist_ok=True)
            self.route_file.write_text("xeon\n")
            self.variable("PATCH", token, "hosted")
            say(f"route: {VARIABLE} xeon -> hosted for the night")
        except (slot.SlotError, OSError) as exc:
            say(f"ERROR route: cannot set {VARIABLE} to hosted: {exc}; PR jobs started tonight may queue until the PR slots resume")

    def route_back(self) -> None:
        """Morning: restore xeon, only when route-prev says xeon and the variable still is hosted (anyone who changed
        it meanwhile wins). The file is removed once decided; it stays after an API failure so the next call retries."""
        if not self.route_file.exists():
            return
        try:
            if self.route_file.read_text().strip() == "xeon":
                token = slot.read_token(self.o.token_file)
                now = self.variable("GET", token).get("value")
                if now == "hosted":
                    self.variable("PATCH", token, "xeon")
                    say(f"route: {VARIABLE} hosted -> xeon")
                else:
                    say(f"route: {VARIABLE} is {now!r}, changed during the night: left alone")
            self.route_file.unlink()
        except (slot.SlotError, OSError) as exc:
            say(f"ERROR route: cannot restore {VARIABLE} to xeon: {exc}; {self.route_file} kept, set it by hand if needed")

    def rotate_samples(self) -> None:
        """Move last night's cpu-samples.jsonl aside before the unit starts, so tonight's file holds tonight only
        (the sampler appends; a file of many nights would dilute tonight's pollution and carry an old one forward)."""
        f = self.vol / "work" / "cpu-samples.jsonl"
        if f.exists() and f.stat().st_size:
            dest = f.with_name(f"cpu-samples.{time.strftime('%Y%m%dT%H%M%S')}.jsonl")
            f.rename(dest)
            say(f"rotated the previous night's CPU samples to {dest.name}")
            for old in sorted(f.parent.glob("cpu-samples.2*.jsonl"))[:-14]:
                old.unlink()  # keep two weeks

    def facts(self, free_gb: float) -> dict:
        cpus = parse_cpuset(self.o.cpuset)
        root = Path(self.o.sys_cpu)
        found = set()
        for c in cpus:
            f = root / f"cpu{c}" / "cpufreq" / "scaling_governor"
            found.add(f.read_text().strip() if f.exists() else "none")
        turbo = root.parent / "intel_pstate" / "no_turbo"
        return {"started": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "started_epoch": int(time.time()), "cpuset": self.o.cpuset, "cpus": len(cpus),
                "load1": round(os.getloadavg()[0], 2), "free_gb": round(free_gb, 1), "governors": sorted(found),
                "no_turbo": turbo.read_text().strip() if turbo.exists() else "n/a"}

    def perf_busy(self) -> bool:
        """Whether a perf job runs or may be assigned. An idle perf runner is DEREGISTERED first (GitHub answers 422
        for one that has a job), so no job can be handed to it between this look and `systemctl stop`."""
        for name, slot_name in self.containers().items():
            if slot_name != self.o.perf_slot_name:
                continue
            busy = self.has_worker(name)
            if busy is None:
                continue
            if busy or not self.deregister(name):
                return True
        return False

    def stop(self) -> int:
        failure: BaseException | None = None
        try:
            self.o.run_dir.mkdir(parents=True, exist_ok=True)
            self.pause_perf.write_text("perf61k night window over\n")
            self.sleep(self.o.settle_seconds)  # a perf slot mid-registration is not in `docker ps` yet
            deadline = self.clock() + self.o.grace_seconds
            while self.perf_busy():
                if self.clock() >= deadline:
                    say(f"HARD STOP: the perf job still runs after {self.o.grace_seconds}s; killing it")
                    break
                self.sleep(self.o.poll)
            else:
                say("the perf slot is idle: stopping it")
        except BaseException as exc:  # noqa: BLE001 - re-raised below, after the unit is stopped and the PR slots resumed
            failure = exc
            say(f"ERROR while waiting for the perf job: {exc!r}; stopping the unit anyway")
        try:
            sh(["systemctl", "stop", UNIT], self.run)
        except BaseException as exc:  # noqa: BLE001
            failure = failure or exc
        finally:
            self.pause_pr.unlink(missing_ok=True)
            self.route_back()
        say("PR slots resumed")
        if failure:
            raise failure
        return 0

    def guard(self) -> int:
        """Resume the PR slots unless the perf unit is running (ExecStopPost: runs after a crash or a SIGKILL too)."""
        if not self.unit_running():
            self.pause_pr.unlink(missing_ok=True)
            self.route_back()
        return 0

    def unit_running(self) -> bool:
        """Whether the perf unit is running or on its way up (activating, including the auto-restart wait)."""
        return sh_state(self.run) in RUNNING

    def container_id(self) -> str | None:
        names = [n for n, s in self.containers().items() if s == self.o.perf_slot_name]
        if not names:
            return None
        return sh(["docker", "inspect", "--format", "{{.Id}}", names[0]], self.run).strip() or None

    def sample_loop(self, ticks: int | None = None) -> int:
        """Append one line per interval to <work>/cpu-samples.jsonl until stopped."""
        out = self.vol / "work" / "cpu-samples.jsonl"
        out.parent.mkdir(parents=True, exist_ok=True)
        cpus, n = parse_cpuset(self.o.cpuset), 0
        while ticks is None or n < ticks:
            try:
                cid = self.container_id()
            except WindowError as exc:
                if not gone(exc):
                    raise
                cid = None
            s = self.sampler.sample(cpus, self.o.interval, exclude=(cid,) if cid else ())
            with out.open("a") as f:
                f.write(json.dumps({"t": int(time.time()), "job_container": bool(cid), **s}) + "\n")
            n += 1
        return 0


# `systemctl is-active` words for a unit that is running or about to: "activating" includes the auto-restart wait
# after a crash (Restart=always), when the unit is coming back by itself.
RUNNING = {"active", "activating", "reloading"}


def sh_state(run) -> str:
    try:
        return run(["systemctl", "is-active", UNIT], check=False, capture_output=True, text=True).stdout.strip()
    except OSError:
        return "unknown"


def parse(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("command", choices=("start", "stop", "guard", "sample"))
    p.add_argument("--state", type=Path, required=True)
    p.add_argument("--run-dir", type=Path, default=Path("/run/aird-perf61k"), help="where PAUSE-PR and PAUSE-PERF live (tmpfs)")
    p.add_argument("--token-file", type=Path, default=None, help="the GitHub token (default <state>/gh-token)")
    p.add_argument("--perf-slot-name", required=True, help="the slot name of the perf unit (its containers' aird-slot label)")
    p.add_argument("--cpuset", required=True, help="the perf slot's CPUs")
    p.add_argument("--drain-seconds", type=int, default=3600)
    p.add_argument("--grace-seconds", type=int, default=1800)
    p.add_argument("--settle-seconds", type=int, default=45, help="wait after PAUSE-PR for a slot that is mid-registration")
    p.add_argument("--sample-seconds", type=int, default=30, help="how long the CPUs are watched before the start")
    p.add_argument("--max-cpu-util", type=float, default=10.0, help="percent: mean use of the perf CPUs allowed at the start")
    p.add_argument("--max-foreign-cores", type=float, default=0.5, help="cores that other processes allowed on the perf CPUs may use")
    p.add_argument("--min-free-gb", type=float, default=40.0)
    p.add_argument("--alert-after", type=int, default=2, help="consecutive skipped nights that fail the unit")
    p.add_argument("--interval", type=int, default=10, help="seconds per sample line (sample command)")
    p.add_argument("--poll", type=int, default=30)
    p.add_argument("--sys-cpu", default="/sys/devices/system/cpu")
    o = p.parse_args(argv)
    o.token_file = o.token_file or o.state / "gh-token"
    return o


def main(argv: list[str]) -> int:
    opts = parse(argv)
    # systemd's timeout and `systemctl stop` send SIGTERM: leave through the finally blocks.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    w = Window(opts)
    try:
        return {"start": w.start, "stop": w.stop, "guard": w.guard, "sample": w.sample_loop}[opts.command]()
    except WindowError as exc:
        print(f"perf_window: ERROR: {exc}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
