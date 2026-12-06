#!/usr/bin/env python3
"""Guards the routing of CI jobs to the self-hosted Xeon runners (label `aird-xeon`).

Reads the workflow files as text; offline, stdlib only. It pins:
  1. every `runs-on` that can resolve to the Xeon label is gated: a CI_PR_RUNNER expression is
     `pull_request` only, same-repository only, behind `vars.CI_PR_RUNNER == 'xeon'`, with the Xeon
     branch on the `&&` side; a CI_LINUX_RUNNER expression excludes fork pull requests;
  2. no workflow that routes to the Xeon triggers on `pull_request_target`;
  3. in dart-ci.yaml the routed set is `test` Ubuntu shards 1-5 and `e2e-floor` shards 1-4 (set B),
     `flake-sweep`, and nothing else; the Windows jobs never carry `xeon` or the label.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
LABEL = "aird-xeon"
FORK_GUARD = "github.event.pull_request.head.repo.full_name == github.repository"
fails = []


def fail(msg):
    fails.append(msg)


def jobs_of(text):
    """Map job id -> block text of the top-level `jobs:` section."""
    body = text.split("\njobs:\n", 1)[1]
    parts = re.split(r"^  ([A-Za-z0-9_-]+):\n", body, flags=re.M)
    return {parts[i]: parts[i + 1] for i in range(1, len(parts), 2)}


def runs_on(block):
    m = re.search(r"^    runs-on: (.*)$", block, flags=re.M)
    return m.group(1) if m else ""


def check_expression(where, expr):
    if "CI_PR_RUNNER" in expr:
        need = ("github.event_name == 'pull_request'", FORK_GUARD, "vars.CI_PR_RUNNER == 'xeon'")
        for n in need:
            if n not in expr:
                fail(f"{where}: Xeon expression lacks `{n}`")
        head = expr.split(LABEL)[0]
        if "||" in head:
            fail(f"{where}: an OR precedes the Xeon branch")
        if any(n not in head for n in need):
            fail(f"{where}: the Xeon branch is not behind all three conditions")
    elif "CI_LINUX_RUNNER" in expr:
        guard = "(github.event_name != 'pull_request' || " + FORK_GUARD + ")"
        if guard not in expr or "vars.CI_LINUX_RUNNER == 'xeon'" not in expr:
            fail(f"{where}: CI_LINUX_RUNNER expression does not exclude fork pull requests")
    else:
        fail(f"{where}: Xeon label without CI_PR_RUNNER or CI_LINUX_RUNNER")


def entries(block):
    """Matrix `include` entries of a job block as lists of lines."""
    m = re.search(r"^        include:\n(.*?)(?=^    \S|\Z)", block, flags=re.M | re.S)
    if not m:
        return []
    chunks = re.split(r"^          - ", m.group(1), flags=re.M)[1:]
    return ["          - " + c for c in chunks]


def routed(block):
    return [e for e in entries(block) if re.search(r"^ +xeon: true$", e, flags=re.M)]


def main():
    for path in sorted(WORKFLOWS.glob("*.yaml")):
        text = path.read_text()
        if LABEL not in text:
            continue
        if re.search(r"^\s*pull_request_target:", text, flags=re.M):
            fail(f"{path.name}: routes to the Xeon and triggers on pull_request_target")
        for jid, block in jobs_of(text).items():
            expr = runs_on(block)
            if LABEL in expr:
                check_expression(f"{path.name}:{jid}", expr)
            elif LABEL in block and "runs-on" not in block:
                fail(f"{path.name}:{jid}: label outside runs-on")
    dart = jobs_of((WORKFLOWS / "dart-ci.yaml").read_text())
    for jid, block in dart.items():
        label = LABEL in runs_on(block)
        want = jid in ("test", "e2e-floor", "flake-sweep")
        if label != want:
            fail(f"dart-ci.yaml:{jid}: Xeon routing is {label}, expected {want}")
        if jid.startswith("test-windows") and ("xeon" in block.split("steps:")[0]):
            fail("dart-ci.yaml:test-windows names xeon")
    for jid, n, nall in (("test", 5, 5), ("e2e-floor", 4, 4)):
        es, ex = entries(dart[jid]), routed(dart[jid])
        if len(es) != nall or len(ex) != n:
            fail(f"dart-ci.yaml:{jid}: {len(ex)} of {len(es)} entries routed, expected {n} of {nall}")
        if jid == "test" and any("os: ubuntu-latest" not in e for e in ex):
            fail("dart-ci.yaml:test routes a non-Ubuntu entry")
    if "xeon" in dart["test-windows"]:
        fail("dart-ci.yaml:test-windows must stay hosted")
    flutter = jobs_of((WORKFLOWS / "flutter-ci.yaml").read_text())
    for jid, block in flutter.items():
        if routed(block) and LABEL not in runs_on(block):
            fail(f"flutter-ci.yaml:{jid}: `xeon: true` entries without the Xeon expression")
    if fails:
        print("\n".join("FAIL " + f for f in fails))
        return 1
    print("xeon_route_test: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
