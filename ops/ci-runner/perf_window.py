#!/usr/bin/env python3
"""The night window of the perf61k slot: drain the PR slots, start the perf slot; stop it again in the morning.

Run by systemd timers as root (`aird-perf61k-start.service`, `aird-perf61k-stop.service`). Python standard library only.

  perf_window.py start --state DIR     02:00 EET: stop the PR slots from taking jobs, wait for the running ones, check
                                       the host, start aird-runner-perf.service. If the host is not quiet by the
                                       deadline the night is SKIPPED: the PR slots resume and nothing starts.
  perf_window.py stop  --state DIR     06:30 EET: no new perf job; wait for a running one up to the grace; then stop
                                       the unit (a hard stop kills a running job) and resume the PR slots.

Draining never kills a running job: a PR slot is "idle" when its job container is waiting for a job (it has no
Runner.Worker process), and only an idle one is removed, so it cannot pick a job up; one with a worker is waited for.
The PR slots stop registering runners while `<state>/PAUSE-PR` exists, the perf slot while `<state>/PAUSE-PERF` does.
Every decision is printed with its reason (journalctl -u aird-perf61k-start).
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

UNIT = "aird-runner-perf.service"
WORKER = "Runner.Worker"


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


def job_containers(slot_prefix: str, run=subprocess.run) -> dict[str, str]:
    """{container name: slot name} of the CI job containers (label aird-ci=1)."""
    out = sh(["docker", "ps", "--filter", "label=aird-ci=1", "--format", '{{.Names}} {{.Label "aird-slot"}}'], run)
    rows = (line.split() for line in out.splitlines() if line.strip())
    return {r[0]: (r[1] if len(r) > 1 else "") for r in rows}


def has_worker(name: str, run=subprocess.run) -> bool:
    """Whether the container is running a job: the runner starts Runner.Worker only for one."""
    return WORKER in sh(["docker", "top", name], run)


def pr_state(perf_slot: str, run=subprocess.run) -> tuple[list[str], list[str]]:
    """(idle PR containers, busy PR containers). The perf slot's own container is neither."""
    idle, busy = [], []
    for name, slot in job_containers(perf_slot, run).items():
        if slot == perf_slot:
            continue
        (busy if has_worker(name, run) else idle).append(name)
    return idle, busy


def governors(cpus: list[int], root: Path) -> set[str]:
    """The cpufreq governors of the CPUs in the perf cpuset (read only; this script never changes one)."""
    found = set()
    for c in cpus:
        f = root / f"cpu{c}" / "cpufreq" / "scaling_governor"
        found.add(f.read_text().strip() if f.exists() else "none")
    return found


def parse_cpuset(spec: str) -> list[int]:
    out: list[int] = []
    for part in spec.split(","):
        lo, _, hi = part.partition("-")
        out += range(int(lo), int(hi or lo) + 1)
    return out


def host_facts(opts: argparse.Namespace, load1: float, free_gb: float) -> dict:
    cpus = parse_cpuset(opts.cpuset)
    turbo = Path(opts.sys_cpu).parent / "intel_pstate" / "no_turbo"
    return {
        "started": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "cpuset": opts.cpuset, "cpus": len(cpus), "load1": load1, "free_gb": round(free_gb, 1),
        "governors": sorted(governors(cpus, Path(opts.sys_cpu))),
        "no_turbo": turbo.read_text().strip() if turbo.exists() else "n/a",
    }


def drain(opts: argparse.Namespace, clock=time.monotonic, sleep=time.sleep, run=subprocess.run,
          load=lambda: os.getloadavg()[0], free=lambda p: shutil.disk_usage(p).free / 2**30) -> str | None:
    """Pause the PR slots and wait until no PR job runs and the host is quiet. Returns None when ready, or the
    reason the night must be skipped (the deadline passed while a PR job still ran, the load stayed high, or the
    disk is too full)."""
    (opts.state / "PAUSE-PR").write_text("perf61k night window\n")
    (opts.state / "PAUSE-PERF").unlink(missing_ok=True)
    deadline = clock() + opts.drain_seconds
    reason = "not started"
    while True:
        idle, busy = pr_state(opts.perf_slot_name, run)
        for name in idle:  # waiting for a job, none running: remove it so it cannot take one now
            say(f"removing idle PR runner container {name}")
            sh(["docker", "rm", "-f", name], run)
        if busy:
            reason = f"{len(busy)} PR job(s) still running: {', '.join(busy)}"
        elif load() > opts.max_load:
            reason = f"1-minute load {load():.1f} is above {opts.max_load}"
        elif free(opts.state) < opts.min_free_gb:
            return f"only {free(opts.state):.1f} GB free under {opts.state}, need {opts.min_free_gb}"
        else:
            return None
        if clock() >= deadline:
            return f"{reason} at the deadline ({opts.drain_seconds}s)"
        sleep(opts.poll)


def start(opts: argparse.Namespace, **kw) -> int:
    if (opts.state / "PAUSE").exists():
        say(f"SKIP the night: {opts.state / 'PAUSE'} exists (all slots paused by hand)")
        return 0
    run = kw.get("run", subprocess.run)
    skip = drain(opts, **kw)
    if skip:
        (opts.state / "PAUSE-PR").unlink(missing_ok=True)
        say(f"SKIP the night, PR slots resumed: {skip}")
        return 0
    load = kw.get("load", lambda: os.getloadavg()[0])()
    free = kw.get("free", lambda p: shutil.disk_usage(p).free / 2**30)(opts.state)
    facts = host_facts(opts, load, free)
    if facts["governors"] != ["performance"]:
        say(f"WARNING: cpufreq governor of the perf cpuset is {facts['governors']}, not performance; "
            "this script never changes it (see the README)")
    work = opts.state / "perf61k" / "work"
    work.mkdir(parents=True, exist_ok=True)
    (work / "window.json").write_text(json.dumps(facts, indent=2) + "\n")
    try:
        sh(["systemctl", "start", UNIT], run)
    except WindowError:
        (opts.state / "PAUSE-PR").unlink(missing_ok=True)  # never leave the PR slots drained
        raise
    say(f"started {UNIT}: {json.dumps(facts)}")
    return 0


def stop(opts: argparse.Namespace, clock=time.monotonic, sleep=time.sleep, run=subprocess.run, **_) -> int:
    (opts.state / "PAUSE-PERF").write_text("perf61k night window over\n")
    deadline = clock() + opts.grace_seconds
    while True:
        running = [n for n, s in job_containers(opts.perf_slot_name, run).items()
                   if s == opts.perf_slot_name and has_worker(n, run)]
        if not running:
            say("the perf slot is idle: stopping it")
            break
        if clock() >= deadline:
            say(f"HARD STOP: {', '.join(running)} still running after {opts.grace_seconds}s; killing it")
            break
        sleep(opts.poll)
    try:
        sh(["systemctl", "stop", UNIT], run)
    finally:
        (opts.state / "PAUSE-PR").unlink(missing_ok=True)  # the PR slots resume whatever happened above
    say("PR slots resumed")
    return 0


def parse(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("command", choices=("start", "stop"))
    p.add_argument("--state", type=Path, required=True)
    p.add_argument("--perf-slot-name", required=True, help="the slot name of the perf unit (its containers' aird-slot label)")
    p.add_argument("--cpuset", required=True, help="the perf slot's CPUs, for the governor check")
    p.add_argument("--drain-seconds", type=int, default=3600)
    p.add_argument("--grace-seconds", type=int, default=1800)
    p.add_argument("--max-load", type=float, default=8.0, help="1-minute load the host must be under before the perf job starts")
    p.add_argument("--min-free-gb", type=float, default=40.0)
    p.add_argument("--poll", type=int, default=30)
    p.add_argument("--sys-cpu", default="/sys/devices/system/cpu")
    return p.parse_args(argv)


def main(argv: list[str]) -> int:
    opts = parse(argv)
    try:
        return start(opts) if opts.command == "start" else stop(opts)
    except WindowError as exc:
        print(f"perf_window: ERROR: {exc}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
