#!/usr/bin/env python3
"""Guards the routing of CI jobs to the self-hosted Xeon runners (label `aird-xeon`).

Reads the workflow files as text; offline, stdlib only. It pins:
  1. every `runs-on` that can resolve to the Xeon label is gated: a CI_PR_RUNNER expression is
     `pull_request` only, same-repository only, behind `vars.CI_PR_RUNNER == 'xeon'`, with the Xeon
     branch on the `&&` side; a CI_LINUX_RUNNER expression excludes fork pull requests;
  2. no workflow that routes to the Xeon triggers on `pull_request_target`;
  3. in dart-ci.yaml the routed set is `test` Ubuntu shards 1 and 2, `e2e-floor` shard 3,
     `flake-sweep`, and nothing else (a pull request must not route more jobs than the PR slots);
     flutter-ci.yaml routes no matrix entry (the `xeon: true` lines were removed; the expression stays); the Windows jobs never carry `xeon` or the label.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
LABEL = "aird-xeon"
FORK_GUARD = "github.event.pull_request.head.repo.full_name == github.repository"
fails = []
# flake-sweep has no matrix; its Xeon branch is dead once #165 (flake-sweep off pull requests) merges.
MATRIX_EXEMPT = {("dart-ci.yaml", "flake-sweep")}
# The routed set of dart-ci.yaml: job -> (matrix entries, entries with `xeon: true`).
ROUTED = {"test": (5, 2), "e2e-floor": (4, 1)}


def fail(msg):
    fails.append(msg)


def jobs_of(text):
    """Map job id -> block text of the top-level `jobs:` section."""
    body = text.split("\njobs:\n", 1)[1]
    parts = re.split(r"^  ([A-Za-z0-9_-]+):\n", body, flags=re.M)
    return {parts[i]: parts[i + 1] for i in range(1, len(parts), 2)}


def runs_on(block):
    """The whole `runs-on` value: the first line plus every continuation line (block scalars)."""
    lines = block.split("\n")
    for i, line in enumerate(lines):
        if line.startswith("    runs-on:"):
            out = [line[len("    runs-on:"):]]
            for nxt in lines[i + 1:]:
                if nxt.strip() and not nxt.startswith("     "):
                    break
                out.append(nxt.strip())
            return " ".join(x for x in out if x)
    return ""


def label_outside_runs_on(block):
    """Lines that name the Xeon label outside `runs-on` and outside comments."""
    bad = []
    in_runs_on = False
    for line in block.split("\n"):
        if line.startswith("    runs-on:"):
            in_runs_on = True
            continue
        if in_runs_on and (line.startswith("     ") or not line.strip()):
            continue
        in_runs_on = False
        if LABEL in line and not line.lstrip().startswith("#"):
            bad.append(line.strip())
    return bad


def check_expression(where, expr, matrix_exempt=False):
    if "CI_PR_RUNNER" in expr:
        need = ("github.event_name == 'pull_request'", FORK_GUARD, "vars.CI_PR_RUNNER == 'xeon'")
        if "matrix.xeon" not in expr and not matrix_exempt:
            fail(f"{where}: Xeon expression does not require `matrix.xeon`")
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


BLOCK_MUTANT = """jobs:
  x:
    runs-on: >-
      ${{ fromJSON('["self-hosted","linux","x64","aird-xeon"]') }}
    steps: []
"""
SPLIT_MUTANT = """jobs:
  x:
    runs-on:
      ${{ github.event_name == 'pull_request' && vars.CI_PR_RUNNER == 'xeon' && fromJSON('["aird-xeon"]') || 'ubuntu-latest' }}
    steps: []
"""
OK_BLOCK = """jobs:
  x:
    runs-on: >-
      ${{ (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository
      && vars.CI_PR_RUNNER == 'xeon' && matrix.xeon && fromJSON('["aird-xeon"]')) || 'ubuntu-latest' }}
    steps: []
"""
NO_MATRIX = OK_BLOCK.replace(" && matrix.xeon", "")


def selftest():
    """The guard itself: each mutant must be rejected, the well-formed block scalar accepted."""
    global fails
    saved, results = fails, {}
    for name, text in (("block", BLOCK_MUTANT), ("split", SPLIT_MUTANT), ("ok", OK_BLOCK), ("nomatrix", NO_MATRIX)):
        fails = []
        block = jobs_of("\n" + text)["x"]
        expr = runs_on(block)
        if LABEL in expr:
            check_expression(name, expr)
        results[name] = list(fails)
    fails = saved
    for name in ("block", "split", "nomatrix"):
        if not results[name]:
            fail(f"selftest: the `{name}` mutant is not rejected")
    if results["ok"]:
        fail(f"selftest: a well-formed block scalar is rejected: {results['ok']}")


SLOT_MB = 8192
BUDGET_MB = 7680  # 7.5 GB of the 8 GB slot: heap + scheduled + workers per server, plus 1 GB of JVM off-heap
OFF_HEAP_MB = 1024
HOSTED = "runner.environment == 'github-hosted'"


def heap_mb(text):
    m = re.fullmatch(r"(\d+)([gm])", text)
    return int(m.group(1)) * (1024 if m.group(2) == "g" else 1)


def frac_mb(text):
    m = re.fullmatch(r"HOST_RAM\*(\.\d+)", text)
    return float(m.group(1)) * SLOT_MB


def check_slot_memory(dart):
    """A Xeon slot is 8 GB and Bazel sizes itself from it: the routed jobs' heaps, scheduled RAM and workers must fit."""
    test, floor = dart["test"], dart["e2e-floor"]
    for flag, hosted, xeon in (("worker_max_instances", "'4'", "'2'"), ("experimental_shrink_worker_pool", "'false'", "'true'")):
        for name, block in (("test", test), ("e2e-floor", floor)):
            if f"--{flag}=${{{{ {HOSTED} && {hosted} || " not in block or xeon not in block:
                fail(f"dart-ci.yaml:{name}: the bazelrc does not set --{flag} for Xeon slots only (hosted {hosted}, Xeon {xeon})")
    if f"--experimental_total_worker_memory_limit_mb=${{{{ {HOSTED} && '0' ||" not in test or "xeon_worker_mb" not in test:
        fail("dart-ci.yaml:test: no worker memory limit for Xeon slots (hosted '0')")
    if f"--experimental_total_worker_memory_limit_mb=${{{{ {HOSTED} && '0' || '" not in floor:
        fail("dart-ci.yaml:e2e-floor: no worker memory limit for Xeon slots")
    m = re.search(r"-Xmx\$\{\{ " + re.escape(HOSTED) + r" && '2g' \|\| '(\d+[gm])' \}\}", floor)
    mem = re.search(r"memory=\$\{\{ " + re.escape(HOSTED) + r" && 'HOST_RAM\*\.15' \|\| '(HOST_RAM\*\.\d+)' \}\}", floor)
    wk = re.search(r"total_worker_memory_limit_mb=\$\{\{ " + re.escape(HOSTED) + r" && '0' \|\| '(\d+)' \}\}", floor)
    if not (m and mem and wk):
        fail("dart-ci.yaml:e2e-floor: the runner.environment heap/memory/worker expressions changed")
    else:
        per = heap_mb(m.group(1)) + frac_mb(mem.group(1)) + int(wk.group(1))
        servers = 3  # e2e-floor runs three servers at a time (three folders)
        if servers * per + OFF_HEAP_MB > BUDGET_MB:
            fail(f"dart-ci.yaml:e2e-floor: {servers} x {per:.0f} MB + {OFF_HEAP_MB} exceeds {BUDGET_MB} MB")
    for e in routed(test):
        vals = {k: re.search(rf"^ +{k}: (\S+)$", e, flags=re.M) for k in ("xeon_heap", "xeon_memory", "xeon_worker_mb", "parallelism")}
        if not all(vals.values()):
            fail("dart-ci.yaml:test: a routed entry lacks xeon_heap, xeon_memory, xeon_worker_mb or parallelism: " + e.splitlines()[0])
            continue
        servers = int(vals["parallelism"].group(1))
        per = heap_mb(vals["xeon_heap"].group(1)) + frac_mb(vals["xeon_memory"].group(1)) + int(vals["xeon_worker_mb"].group(1))
        if servers * per + OFF_HEAP_MB > BUDGET_MB:
            fail(f"dart-ci.yaml:test: {servers} x {per:.0f} MB + {OFF_HEAP_MB} exceeds {BUDGET_MB} MB: " + e.splitlines()[0])
    corpus = "[ \"$RUNNER_ENVIRONMENT\" = github-hosted ] || ram='HOST_RAM*.3'"
    if "ram='HOST_RAM*.7'" not in test or corpus not in test:
        fail("dart-ci.yaml:test: the Corpus step no longer switches to HOST_RAM*.3 off hosted runners")


def main():
    selftest()
    for path in sorted(WORKFLOWS.glob("*.yaml")):
        text = path.read_text()
        if LABEL not in text:
            continue
        if re.search(r"^\s*pull_request_target:", text, flags=re.M):
            fail(f"{path.name}: routes to the Xeon and triggers on pull_request_target")
        for jid, block in jobs_of(text).items():
            expr = runs_on(block)
            if LABEL in expr:
                check_expression(f"{path.name}:{jid}", expr, (path.name, jid) in MATRIX_EXEMPT)
            for line in label_outside_runs_on(block):
                fail(f"{path.name}:{jid}: label outside runs-on: {line[:60]}")
    dart = jobs_of((WORKFLOWS / "dart-ci.yaml").read_text())
    for jid, block in dart.items():
        label = LABEL in runs_on(block)
        want = jid in ("test", "e2e-floor", "flake-sweep")
        if label != want:
            fail(f"dart-ci.yaml:{jid}: Xeon routing is {label}, expected {want}")
        if jid.startswith("test-windows") and ("xeon" in block.split("steps:")[0]):
            fail("dart-ci.yaml:test-windows names xeon")
    for jid, (nall, n) in ROUTED.items():
        es, ex = entries(dart[jid]), routed(dart[jid])
        if len(es) != nall or len(ex) != n:
            fail(f"dart-ci.yaml:{jid}: {len(ex)} of {len(es)} entries routed, expected {n} of {nall}")
        if jid == "test" and any("os: ubuntu-latest" not in e for e in ex):
            fail("dart-ci.yaml:test routes a non-Ubuntu entry")
        if jid == "test":
            # A Xeon slot has 8 GB and Bazel sizes itself from it: a routed entry that runs the 4 GB heap
            # or HOST_RAM*.7 of the hosted values would be killed. Each sets the slot's own values.
            for e in ex:
                if "xeon_heap:" not in e or "xeon_memory:" not in e:
                    fail("dart-ci.yaml:test: a routed entry has no xeon_heap/xeon_memory: " + e.splitlines()[0])
    check_slot_memory(dart)
    if "runner.environment == 'github-hosted' &&" not in dart["test"] or "xeon_heap" not in dart["test"]:
        fail("dart-ci.yaml:test: the bazelrc no longer switches heap and memory on runner.environment")
    if "xeon" in dart["test-windows"]:
        fail("dart-ci.yaml:test-windows must stay hosted")
    flutter = jobs_of((WORKFLOWS / "flutter-ci.yaml").read_text())
    for jid, block in flutter.items():
        if routed(block):
            fail(f"flutter-ci.yaml:{jid}: {len(routed(block))} routed entries, expected none")
    if fails:
        print("\n".join("FAIL " + f for f in fails))
        return 1
    print("xeon_route_test: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
