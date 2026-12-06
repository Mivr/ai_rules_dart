# The nightly 61k performance gate: design

Status: design plus a dispatch-only skeleton. Nothing has run on the Xeon, and no threshold below is measured at
this tier yet. It answers `scale-audit.md` item 7 ("no performance gate") for the 61k-file tier
(`perf-tier-61k.md`, `bench generate --profile=app61k`), which is where the owner wants perf work judged.

What is built (this change): `.github/workflows/dart-perf-61k.yaml` (dispatch only), `bench gate`
(`tools/perf/lib/src/gate.dart`, unit tests in `tools/perf/test/gate_test.dart`), and
`.github/scripts/perf_gate_issue.sh` (test against a fake `gh`: `.github/perf_gate_issue_test.sh`).
What waits for the reference baseline (L5's `t61k-baseline.md`, released rules_flutter 0.48.0 and rules_dart 0.43.0):
every number marked "provisional", the schedule, the `perf61k` slot, the first real nights.

## 1. Where it runs

On the Xeon host that carries the CI slots (.244), as a job that runs alone, at night. Hosted runners are out: the
clean build is 31 minutes and peaks at 15 GB, and a shared 4-core VM cannot hold a 10 % margin.

- **A third, dedicated slot with its own label, and NOT the `aird-xeon` label.** `runs-on` is
  `self-hosted, linux, x64, perf61k`. A runner takes any job whose labels are a subset of its own, so a perf slot
  that also carried `aird-xeon` would pick up PR jobs; it carries `perf61k` only, and a PR job (asking for
  `aird-xeon`) can never land on it. The slot is a separate `aird-runner` unit (`ops/ci-runner`, built in the
  `ops/perf61k-slot` change) with its own cpuset, memory cap, disk-cache volume and warm-workspace volume. `ops/ci-runner/README.md` says "no
  third slot" because the lane agents' Bazel runs on the host; that holds by day. The perf slot is therefore
  **enabled only inside the night window** by a timer (`systemctl start aird-runner-perf@` at 01:30, stop at 06:00),
  so by day the host is as it is today.
- **Isolation for stable timings.** (The unit, the window and the cpuset are in `ops/ci-runner/README.md`, "The
  perf61k night slot".)
  - Exclusive host for the window: before the job starts, a pre-job hook (`flock /run/aird-perf.lock`) stops the
    two PR slots from taking new jobs (they are drained, not killed) and refuses to start while the lane agents'
    Bazel servers or NativeLink workers are busy; the bench's own `--settle` then waits for the 1-minute load to fall
    under the threshold before each timed run. Lane agents are told the window (01:30 to 06:00 local) and keep off it.
  - A dedicated cpuset (`--cpuset-cpus`, whole physical cores, one NUMA node, no SMT siblings shared with anything
    else) and `--cpus` equal to that set, so the timed runs see a fixed CPU count.
  - `nice -n -5` is not used (it needs privilege and changes what is measured); the job runs at normal priority on
    an otherwise idle host. `--noisy-load` is set to the idle level of the host plus headroom (measured, provisional).
  - Frequency: the host governor is `performance` in the window (`cpupower frequency-set -g performance`, set and
    restored by the same timer); turbo stays on (pinning it off makes timings unlike what developers see, and the
    gate judges change, not absolutes). The row notes record the governor and the processor count.
  - Memory: the output base and the workspace live on one local NVMe volume, never tmpfs; the disk cache is private
    to the job. No remote cache, no remote execution: the flows must measure local work.
- **Kept from blocking PR slots** by: the separate label; the night window; `concurrency: perf-gate-61k` with
  `cancel-in-progress: false` (one night at a time, a late run never kills a running one); a 240 minute timeout; and
  a drain that only waits for PR jobs already running (a PR started at 01:29 delays the gate, never the other way
  round). If the host is still busy at 03:00 the job gives up and the night is reported `unusable`, not red.

## 2. What it measures

Every night, on the tip of `main`, in a warm workspace:

| Flow                        | Why                                                                                  |
| --------------------------- | ------------------------------------------------------------------------------------ |
| `app61k.big_body.rules`     | body edit in the 20k-file package, the widest rebuild                                |
| `app61k.models_api.rules`   | API edit behind the 10,082-file barrel, 56 importers                                 |
| `app61k.models_name.rules`  | a name added to the barrel (the P9 cost, about 1 in 20 reruns nearly every importer) |
| `app61k.feature_body.rules` | app widget edit in a feature module, then `//app:app`                                |
| `app61k.test_body.rules`    | a widget test edit, `bazel test` of that one test                                    |
| `app61k.cold_body.rules`    | the big edit after a server restart: the restart / no-op cost                        |

`lint_body` (analyze and format aspects) is added once its figures are stable. About 2 minutes to 10 minutes per
run per flow at 5 runs (provisional; the first baseline says); the six flows are about 1.5 to 2 hours.
**Weekly, not nightly:** the clean build (`setup_build_s`, 31 min) and the `--lint` flow, on Sundays, in the same
job after the edit flows. The clean build is also the one number a night can lose to a cold disk cache, so it has its
own, wider threshold (25 %).

The unit of a night is the median of N alternating runs of one flow (the bench's `--runs`, 5 for now). The metric
set per flow is the median seconds plus the Bazel profile attribution the bench already writes (critical path,
spawns, `handleDiffs`, peak RSS, mnemonics). A new action mnemonic fails the flow, as in `bench check`.

## 3. Noise and thresholds

There is **no variance data at this tier yet.** What exists is at the 2k tier: T10 (`perf-gate.md`) passed a 25 %
margin by 1 point at host load 20 to 38 and marked almost every row noisy, which is why the gate runs on a drained
host. L5's reference baseline must supply, before the schedule is turned on, the repeated same-commit runs below.

**How L5's variance data becomes the thresholds** (`bench calibrate`). L5's reference run takes about 10 repeats of each
flow on one commit (one row per repeat, its median of 5 runs). Then:

1. `bazel run //perf:bench -- calibrate --rows=t61k-repeats.jsonl` prints, per flow, the baseline, the robust sigma
   (and sigma as a percentage), the margin and floor `GateConfig` would hold the flow to, and the number of repeats
   that would FAIL against the median of the others (leave one out). Rows that are noisy or failed are skipped; a flow
   with fewer than 8 usable repeats is listed as too few. Exit 1 when any flow has a false red or too few repeats.
2. A flow with 0 false reds keeps the defaults (10 %, 3 sigma, 0.3 s, 5 %): the table is the evidence. A flow whose
   sigma is large gets its wider margin automatically at gate time from the nights themselves; the calibration only
   shows what that will be.
3. A flow with false reds has noise wider than the margin and floor: raise `sigmas` for the gate (one number, all
   flows), find the cause (the host: `cpu-samples.jsonl`; a flow that lands in one of two states, which no threshold
   can gate: `gate_test.dart` has one), or leave the flow out of `--flows` until it is fixed.
4. The gate's `--pinned` file takes each flow's median from the same table (the released rules' number).
5. The edit flows' sigma at 61k is also the answer to "is 10 % enough": if a flow's sigma percentage is over 3, the
   10 % minimum is below 3 sigma and the margin is already the sigma-based one.

Procedure (the numbers fall out of it, they are not guessed): 10 nights' worth (or one afternoon: 10 repetitions of
each flow's 5-run median with a restart between) on the isolated slot at one commit. For each flow compute the
median of the medians and the robust sigma (`1.4826 * MAD`). The gate's rule is then, per flow:

> fail when `now > baseline * (1 + m)` **and** `now - baseline > f`, with
> `m = max(10 %, 3 sigma / baseline)` and `f = max(0.3 s, 5 % of the baseline, 3 sigma)`.

`m` and `f` follow the flow's own spread and size: a flow with 1 % spread is held to 10 % (the floor of the margin,
so a real 15 % regression is seen), a flow with 8 % spread to 24 %. The floor scales with the flow: a 60 s flow needs
3 s, a 1.2 s edit flow only 0.3 s, so the flows the owner cares about most (edit time, 1 to 2 s) can fail; a fixed
3 s floor would have left them ungated (`gate_test.dart` has a 1.2 s flow). **Provisional defaults** in `GateConfig`:
14 nights, at least 5, 10 %, 3 sigma, 0.3 s, 5 %. Re-derive them from the repeated runs and put the result here.

- **A rolling baseline, not a file.** The baseline of a flow is the median of the medians of its last 14 usable
  nights on main (`--window`). A night is usable when its row is `ok`, not noisy, and the gate did **not** fail it
  (so a regression never becomes the baseline it is judged by). A flow with fewer than 5 usable nights is
  `collecting`: it prints, never fails.
- **A slow creep** (1 % a night forever) is invisible to a moving baseline, so a flow may also carry a **pinned
  reference** (`tools/perf/data/app61k.pinned.json`, `{flow: seconds}`, the released rules' number from
  `t61k-baseline.md`, passed as `--pinned` when the file is not empty) and is red when more than **15 %** over it
  (`--budget`) and more than the same floor. 15 %, not 25 %: the nightly margin is 10 %, so the pin only has to catch
  what a rolling baseline can absorb over weeks (ten 1.5 % nights is a 16 % creep); a looser budget would let a
  regression the gate exists to catch sit under it. The pin is moved by a reviewed change, which is the one place a
  human accepts a slower number (the P9 cost was accepted that way). The file is `{}` until the baseline exists.
- **Confirmation: 2 of the last 3 nights.** A flow that is red tonight is **suspect** (reported, never fails the run,
  never a baseline, no issue) unless it was red or suspect on one of the two calendar nights before; then it is **red**, the
  run fails and the issue is opened or updated. One noisy night therefore costs one table line, not an issue. The
  price is a regression is reported on the second red night, not the first; the first night's rows are in the table.
- **Accepted slowdowns clear.** Some slowdowns are accepted on purpose (the P9 cost was). A flow's entry in
  `tools/perf/data/app61k.accepted.json` (`{"<flow id>": "<ISO date>"}`, changed by a reviewed commit) restarts that
  flow's baseline at the date: earlier nights are not compared with, the flow is `collecting` (never red) until it
  has 5 nights again, and then it is judged against the new level. **The same commit must move the flow's pinned
  reference** (`app61k.pinned.json`): the acceptance restarts the rolling baseline only, so a flow whose pin was not
  moved stays red against the pin (the 15 % budget) however long it is accepted.
- **Polluted nights.** The perf slot samples the CPU time of everything that is not the job but is allowed on its CPUs (`ops/ci-runner`, `cpu-samples.jsonl`); `bench gate --samples` makes the night unusable when 20 % of the samples taken during the job show more than 0.5 cores of it. Never red, never a baseline.
- **Noisy or unfinished nights** are `unusable`: reported in the table, never red, never a baseline.
- **Alternating runs:** `bench run --runs=N` already alternates when a pair is measured (`--arm`); for the gate the
  alternation that matters is baseline-vs-head on a suspected red. On a red night the follow-up (a manual dispatch
  with `head_ref=<last green sha>` against `head_ref=<red sha>`, 2 times each, alternating) confirms or clears it
  before anyone is assigned; that is a human step, not part of the nightly.

## 4. Output

1. **Step summary**: one line per flow, red first: result, now, baseline, change, the margin and floor in force,
   nights in the baseline, and the reasons (`bench gate` writes `gate-summary.markdown`; the workflow appends it).
2. **Trend artifact** `perf61k-night` (90 days): `rows.jsonl`, `night.json` (the rows and the per-flow outcomes),
   `verdict.json`, `gate-summary.markdown`. The next night downloads the last 30 completed runs' `night-*.json` as its history.
   (An artifact is the first cut; a `perf-trend` branch or a release asset keeps longer than 90 days and is the
   upgrade when the trend page is wanted.)
3. **A red nightly** (confirmed, see section 3) fails the run and `perf_gate_issue.sh` opens, or comments on, the
   issue "Perf gate 61k: nightly regression" (label `perf-gate-61k`, created with `--force` first): per flow the
   change, the reasons, and **the newest night on which that flow passed** (`last_pass`). That is where to start
   looking, not a proven good commit: the nights after it had the flow red, suspect, noisy or still collecting. The
   issue also names the last earlier night on which no flow at all was red or suspect (`all_pass`), as that. The open
   issue is found by its exact title among the open issues (a search qualifier cannot match `61k:`). A night with
   nothing red and an open issue comments and closes it. Two red nights in a row are one issue with two comments.
4. **Guards.** `report=true` is refused unless `head_ref=main`, before anything is measured, so a branch cannot
   enter the baseline. The history step (`perf_gate_history.sh`) fails when `gh run list` fails (a 403 would
   otherwise give an empty history and a silent "collecting" every night) and skips only a run whose artifact has
   expired. It reads COMPLETED runs, not successful ones: a night with a confirmed-red flow ends in failure, and reading only successes would store nothing for any flow while one is red, freezing every baseline and keeping every suspect from being confirmed. While `app61k.pinned.json` is empty the summary says "No pinned references: creep not checked". The issue closes only when every flow it names passed tonight (a noisy, collecting or suspect night does not close it). The job has `actions: read`, and `shell: bash` (pipefail) for every step.

## 5. Cost

- **.244 hours:** about 2 hours a night for the edit flows (6 flows), plus about 1 hour on Sundays for the clean
  build and the lint flow; roughly 17 host-hours a week, all inside 01:30 to 06:00 when the lanes are idle. While it
  runs the host's two PR slots are drained, so a PR opened in the window waits (it would otherwise wait on the
  hosted queue for a similar time, and the window is when none are normally open).
- **Warm workspace on disk:** the generated app (61,000 files, about 2.5 million lines, about 150 MB of source), its
  Bazel output base after one clean build (the 15 GB peak is memory; the on-disk base is of the order of 20 to 30 GB,
  provisional), and a private disk cache (10 to 20 GB). In total about 60 GB, kept in `/var/lib/aird-perf61k` between
  nights, outside the job container. It is **not** rebuilt nightly: the edit flows restore their edit and rebuild, so
  they measure the edit loop. It is regenerated when the generator's seed or `app61k` profile changes (the workspace
  records the generator's hash; a mismatch regenerates, loudly) and weekly with the clean build. The disk hygiene
  rule applies: 15 GB free on `/` is checked first, and the job fails with that sentence rather than fill the disk.
- **Runner minutes:** none (self-hosted); no change to the hosted-minutes budget.

## Open items (need the baseline or the owner)

0. (this change) the workflow and thresholds above are built and unit tested; nothing has run on the Xeon.

1. The repeated-run variance at 61k and the thresholds it gives (section 3). Owner: L5's baseline run.
2. The `perf61k` slot unit and the night-window timer in `ops/ci-runner` (a change to the host install: reviewed
   by the manager, not in this change). Until then the workflow cannot find a runner, by design.
3. The workspace volume and its generator-hash guard (a small step in the workflow, left out until the volume exists).
4. The pinned references (`--pinned`), after the first week of nights.
5. The history download step in the workflow is written but has never run; it needs one dry dispatch.
6. Turning on `schedule:` (a single cron line, suggested `30 1 * * *`) once items 1 to 3 are done.
