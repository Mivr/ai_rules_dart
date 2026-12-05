# T2 cold-server edit: where the 26 s go, and the cuts to build

Why the first edit after a Bazel server start costs 26.3 s at 10,000 libraries (T2) while the same edit on a warm
server costs 2.7 s, and which changes would cut it. Experiments DEV-18a (attribution) on the DEV-15c tree (stable
outline copy merged). Bazel 9.3.0, Dart SDK 3.13.5, one Xeon (56 threads, 62 GB, shared with other lanes), flags
`--jobs=12 --local_resources=cpu=12 --local_resources=memory=20000`, no remote cache. Raw logs, scripts and profiles:
see "Reproduce".

**Answer in one paragraph.** A cold server rebuilds Skyframe from nothing, and `bazel build` then has to validate 30,020
actions against the on-disk action cache. Nothing is compiled (one module and the link run), but the 10,000 `DartKernel`
actions each declare the whole outline closure (about 5,000 tree artifacts on average, 9,900 at the top layer: some 50
million declared inputs in all), and Bazel flattens and checks that input set once per action on a cold server. That
is 15.5 s of the 26.3 s, and it grows with the square of the library count. Loading and analysis is 7.1 s and a server
start 2.2 s. The Starlark the card asked about (`library_kernel_info`, `closure_facts`, `lib_kernel_graph`) is 3.3 s of
CPU in total, spread over many threads: cutting it all would save well under a second of wall time. Cutting Starlark and
analysis, which is what 18b is scoped to (`dart_kernel.bzl`, `kernel_library_state.bzl`, `closure_facts.bzl`,
`dart_library.bzl`), is worth under a second. The only cut with real gain, about 11 s of the cold edit, declares less
than the whole closure on each module action; that is a design question (15b's candidate 7), not a Starlark cut, and
the obvious version of it is unsound (below). 18b as scoped should be re-scoped or closed.

## Baseline on current main (DEV-02a flows, 5 runs each)

`bench run --flows=dart.body.2m.rules,dart.api.2m.rules,dart.cold_body.2m.rules --runs=5 --reuse-scratch`, repo at
`389bba59` (main with #97 and #90), T2 scratch kept from DEV-02a, its output base rebuilt for this tree by the bench's first set-up build (about 17 min,
not in the table), `//bin:kernel`. One other Bazel server (a different lane) was alive on the host in every run.

| flow                        | runs (s)                           | median | load1 at the runs  |
| --------------------------- | ---------------------------------- | ------ | ------------------ |
| `dart.body.2m.rules` (warm) | 2.912 2.656 2.561 2.661 2.574      | 2.66   | 18.7-19.7          |
| `dart.api.2m.rules` (warm)  | 6.295 6.580 6.385 6.232 6.187      | 6.30   | 16.8-18.6          |
| `dart.cold_body.2m.rules`   | 26.695 26.118 26.308 26.421 26.288 | 26.31  | 18.8-26.6 (rising) |

Before DEV-15c, from the DEV-02a run on the same scratch (load 13-14): body 6.25 s, API 6.15 s, cold body median 26.11
s (25.73-27.41). So 15c took the warm body edit from 6.25 s to 2.66 s as designed, left the API edit alone, and did
not change the cold edit (26.11 s before, 26.31 s now, within the 1 s spread): the 10,000 extra `DartOutlineStable`
copy actions are checked on a cold server and cost nothing measurable. The bench rows are in
`DEV-18a-artifacts/rows-base.jsonl`; every row is flagged noisy by the harness because the host load was above its
threshold (a quarter of the 56 threads is 14), and the load is listed above.

Reference points on the same host and day (load 13-26, `DEV-18a-artifacts/batch*.log`):

| command                                                                      | wall (s)               |
| ---------------------------------------------------------------------------- | ---------------------- |
| `bazel shutdown; bazel info output_base` (server start only)                 | 2.05, 2.08, 2.24, 2.23 |
| cold `bazel build --nobuild //bin:kernel` (start included)                   | 9.16, 9.22, 9.28       |
| the same, after a server start (loading and analysis only)                   | 7.03, 7.11, 7.19       |
| re-analysis on a warm JVM (`--compilation_mode=opt` or `dbg`, packages kept) | 4.02-4.42, 3.18, 4.58  |
| cold edit build, analysis done by an earlier `--nobuild` on the same server  | 19.4 (with a profile)  |
| cold edit build, no edit at all                                              | 25.3 (profile on)      |

The edit does not matter: a cold build with no edit costs the same as with the body edit, because the check of every
action happens either way.

## Where the cold edit goes

One cold edit run with a full profile (`--noslim_profile` plus the additional tasks of `DEV-18a-artifacts/pf.sh`; the
profile run took 26.6 s, the same as without), cross-checked against two more profile runs (26.0 and 25.5 s) and against
the `--nobuild` and "analysis done first" runs above.

| phase                                                                                         | starts | seconds | share |
| --------------------------------------------------------------------------------------------- | ------ | ------- | ----- |
| server start: JVM, install unpack, `Launch Blaze`, init                                       | 0.0    | 2.2     | 8%    |
| loading and analysis (10,114 packages, 23,818 configured targets, 20,058 aspect applications) | 2.2    | 7.1     | 27%   |
| action-cache validation of 30,020 actions (leaf compile and import check inside it)           | 9.35   | 15.9    | 60%   |
| link on a cold worker                                                                         | 25.25  | 0.89    | 3%    |
| finish (`checkOutputs`, save the action cache)                                                | 26.14  | 0.4     | 2%    |

(The link is 0.9 s cold against 0.2-0.3 s warm; that 0.6 s is the cold worker start-up, see below. 15.9 s is the whole
execution phase up to the link; the validation itself is about 15.5 s of it.)

**Top three costs**

1. **Action-cache validation with the declared closure: about 15.5 s (59%).** Skyframe runs 60,000 `ACTION_EXECUTION`
   evaluations (two per action) for 172-187 s of thread time over the 12 `--jobs` threads, between second 9.4 and 25.2,
   and starts the only real spawns (one `DartKernel`, one import check) at second 10.8 and 11.8 as part of it.
   Evidence it is the closure and not the action count:
   - Java Flight Recorder on the same cold edit (JDK 21 server, `--server_javabase`; the wall time was the same,
     26.8 s): of 2,254 samples from second 9.3 to 25.3, 66% are in `ActionCacheChecker`, `ActionExecutionFunction` and
     `NestedSet.walk`; `NestedSet.walk` into `CompactHashSet.add` (flattening a module's declared input depset) alone is
     about half of all samples. The stacks are deeper than JFR keeps (2,048 frames), so the callers are not named; the
     recursion depth itself is the 500 chained layers of nested sets.
   - Scaling: the same cold build of `//sx:kK` (a kernel binary over the 20 libraries of layer K, closure 20 x (K+1)
     libraries) after a `--nobuild` on the same server. Execution time 2.42, 5.95, 10.09, 14.15, 21.04 s for 2,000,
     4,000, 6,000, 8,000 and 10,000 libraries (`batch3.log`). That fits `0.98 ms x N + 0.11 us x N^2` (N libraries;
     fit through the 2,000 and 10,000 points, it predicts 5.7, 9.8 and 14.8 s at 4,000, 6,000 and 8,000, the measured
     values are 5.95, 10.09 and 14.15): at 10,000 libraries about 11 s of the 21 s is the quadratic term, which is the
     declared closure.
   - Dropping a third of the actions changes nothing: the same cold edit with `--norun_validations` (no
     `DartImportCheck`, 20,016 action-cache hits instead of 30,020) took 24.83, 25.02, 25.30 and 25.37 s against 24.36,
     24.87 and 24.98 s without it, measured alternately in one batch (load 17-20). The 20,000 other actions carry it.
   - `--jobs` moves it as expected for work that is parallel but chained layer by layer (20 modules per layer): cold edit
     44.7 s at `--jobs=4`, 26.3 s at 12, 22.4 s at 48 (a loaded host; layer width 20 caps the gain).
   - Not in `action_check`: the profile's `action dependency checking` event (`action_check`) accounts for 4-5 s
     summed over threads, `VFS md5` 3-4 s. The flatten and the action-cache entry decode are not profiler tasks, which is
     why the card's `action_check,discover_inputs,vfs_*` set does not show them. The 246 MB of `.unused_inputs`
     files are not it either: `VFS read` is 0.5 s in the profile, and `ActionCacheChecker.getCachedInputs` (the stored
     input list of each entry) is 6-9% of the samples.
2. **Loading and analysis: 7.1 s (27%).** 10,114 packages, 23,818 configured targets, 20,058 aspect applications.
   The skyfunction thread time is `CONFIGURED_TARGET` 64-68 s, `ASPECT` 33-34 s, `PACKAGE` 14-16 s, `BZL_LOAD` 3 s
   over about 12 threads, 2.3 s to 9.3 s. The starlark profile of the same stage (`--starlark_cpu_profile`, 2 cold runs,
   4.07 s and 3.26 s total CPU) ranks:

   | function (cumulative CPU)                        | cold edit run | `--nobuild` run |
   | ------------------------------------------------ | ------------- | --------------- |
   | `_dart_library_impl`                             | 2.50 s        | 2.42 s          |
   | `library_kernel_info`                            | 1.77 s        | 1.68 s          |
   | `kernel_module_action`                           | 0.54 s        | 0.62 s          |
   | `_import_check_aspect_impl`                      | 0.63 s        | 0.28 s          |
   | `_kmod_args`                                     | 0.28 s        | 0.29 s          |
   | `closure_facts`                                  | 0.18 s        | 0.15 s          |
   | `_lib_kernel_graph_fast` / `lib_kernel_closures` | 0.12 s        | 0.12 s          |
   | `_closure_scan`                                  | not seen      | not seen        |

   So the Starlark the card names is 3.3-4.1 s of CPU (all rule and aspect implementations), and
   `library_kernel_info` plus `closure_facts` plus `lib_kernel_graph` is about 2.1 s CPU. On the 7.1 s wall the JFR
   samples at 2.3-9.3 s split 20% Starlark evaluation, 32% Java configured-target and aspect machinery (rule
   construction, action registration, toolchain resolution), 38% Skyframe bookkeeping and the rest parsing, package
   loading and conflict checking. Cutting the three named functions to nothing would save at most 2.1 s of CPU, about
   0.2-0.3 s of wall on 12 threads. Removing the import-check aspect altogether (probe: `aspects = [dart_kernel_module_aspect]`,
   `dart_binary.bzl`, analysis only) took the cold `--nobuild` from 9.16-9.28 s to 8.67, 8.79 and 9.05 s, 0.2-0.6 s.
   A JVM that has already run an analysis redoes it in 3.2-4.6 s (flag flip with the packages kept), so about 2.5-4 s of
   the 7.1 s is first-time package loading and JIT warm-up. They cannot be separated with the tools on the Xeon; `PACKAGE`
   (14-16 s thread time, 10,144 `package creation` events) is the part a server cannot avoid.
3. **Server start: 2.2 s (8%).** `bazel info output_base` after a shutdown 2.05-2.24 s (four runs); the profile's
   `Launch Blaze` is 1.6-1.7 s and the first Skyframe work starts at 2.2 s. Out of this repo's reach.

**Not in the top three, measured**

- **Worker start-up (Dart VM JIT warm-up): about 0.6 s.** On a cold server the link worker request takes 0.83-0.89 s
  against 0.17-0.29 s warm (profiles `c1`, `c3`, `x1` against `w1`, `w2`), and it sits on the critical path after the
  500-layer chain. The leaf `DartKernel` compile in a fresh worker takes 0.09-0.10 s against 0.14 s warm (the first
  request runs while Bazel is still validating, so it is hidden) and the import check 0.08 s against 0.20 s: no visible
  start-up cost. One warm-up worth keeping in mind, not worth a card: 0.6 s.
- **JVM garbage collection: about 1 s in all** (`-Xlog:gc` on the embedded JDK: 52 pauses, 961 ms, the largest 59 ms;
  the 1.36 s pauses that appear in the JFR runs come from JFR on the JDK 21 server, not from the stock server). The
  server heap grows to 4.3 GB during the check.
- **Repository rules**: `REPOSITORY_DIRECTORY` 260 nodes, 0.97 s of thread time, `SINGLE_EXTENSION_EVAL` 47 nodes,
  0.06 s, `bzlmod` 2.7 s summed over threads in the first 2.3 s. Not a cost at T2. The 2,000-pub-package hub test of the
  card is **not run here** (no 2k-package fixture on the Xeon; the T2 corpus has no pub hub); the hypothesis stays
  "none".

## Cuts for DEV-18b, with expected gains

| #   | cut                                                             | cold edit (26.3 s) | other effect                | risk |
| --- | --------------------------------------------------------------- | ------------------ | --------------------------- | ---- |
| 1   | declare less than the whole closure on each `DartKernel` action | up to -11 s [H]    | API edit up to -3.9 s [M]   | high |
| 2   | Starlark cuts on the three named functions                      | -0.2 to -0.3 s     | none                        | low  |
| 3   | drop the import-check aspect for a rule-side check              | -0.2 to -0.6 s     | none measurable on the edit | low  |
| 4   | docs: `startup --max_idle_secs`, no code                        | avoids the 26 s    | see the last section        | none |

1. **Declare less than the whole closure (the only cut with real gain, and a design problem).** The quadratic term is 11 s
   of the 21 s execution phase at T2, and the same declared input set is why the T2 API edit is 6.3 s. 15b measured
   the floor of the idea: direct deps only, no closure declared, API edit 2.4 s, body edit 2.1 s (`t2-cone.md`, arm
   (b)); its clean build was 57% slower (1,751 s against 1,113 s) because the worker hashes each undeclared file on
   every request, and it is not hermetic. The obvious sound repair does not work: a per-module closure digest
   (own outline plus the digests of the direct deps' digests) as the only declared stand-in for the transitive
   outlines changes for every transitive dependent on every API edit, so an API edit recompiles the whole cone, which
   is arm (a) of 15b (1,000 s, 9,901 recompiles). `.unused_inputs` exists to avoid exactly that. A usable design must
   key a dependent on what its compile actually read, or make the modules coarser so that N falls (the cost grows as
   N^1.35 here); both are research, and both give up something the owner must accept (15b chose "hermetic, closure
   declared in full" for 15c). Expected gain if one works: up to 11 s cold [H, from the scaling fit, not run] and, from
   arm (b), up to 3.9 s on an API edit. Recommendation: a research card (15b's candidate 7) with T1 prototypes, not
   18b.
2. **Starlark** is not where the cold edit goes. The three named functions are 2.1 s CPU, 0.2-0.3 s of wall; do it only
   if it comes free with another edit of the same files.
3. **Import check as an aspect** costs 0.2-0.6 s of analysis. The 10,000 `DartImportCheck` actions are not what the
   cold check spends its time on (probe above: no change without them), so dropping the aspect is a behaviour
   change (it checks libraries a binary does not reach) for no edit-time gain. Leave it.
4. **`--jobs`** is a user setting: 12 to 48 saved 3.9 s on a loaded host and 4 costs 18 s more; the graph is 20 wide, so
   more than 20 does not help. Nothing for the rules to set.

What the three named cuts add up to: 26.3 s to about 25.5 s. The plan's 22 s to 12-14 s needs cut 1 or nothing.

## Does `--config=dev` with a persistent server change this for users?

Only the server half does. `--config=dev` today is one line (`--watchfs`), which speeds the warm edit and does nothing
for a cold start. The cold cost is paid once per server life, not per edit: a Bazel server stays up for 10,800 s (3 h)
of idleness by default and a user who edits all day pays the 26 s (at T2; 8.6 s at 2,000 libraries, 12.9 s at 4,000,
17.7 s at 6,000 from the scaling runs, which include a separate `--nobuild` command of about 1 s) at the first build
of the morning, after a lunch break of over 3 h, after a reboot, and whenever a startup option changes (`bazel
--host_jvm_args`, another output base, another Bazel version through bazelisk). A `--config=dev` cannot set a startup
option, but the same `.bazelrc` can: `startup --max_idle_secs=43200` (12 h) or a larger value removes the lunch-break
and overnight case; the price is a resident server (5.2 GB RSS in the dev plan's T2 measurement). Changing build flags between commands (`-c opt` after
`-c fastbuild`) is not a cold start but a re-analysis on a warm JVM: 3.2-4.6 s at T2, which a user who alternates
configurations pays at every switch. The README could state both; neither is measured as an A/B here (there is no flow
that idles a server), so they are recommendations, not bench-admitted settings, and `dart/dev.bazelrc` rightly takes only
`--watchfs` now. For repositories well below T2 the cold-edit problem is small (about 9 s at 2,000 libraries); the
quadratic term is a large-monorepo issue.

## Reproduce

Host Xeon `10.42.0.244`, `~/aird-L3/dev18a/` (repo clone, scripts and logs); the T2 scratch is kept at
`~/aird-L3/dev02a/scratch/` (`gen/deep-10000-m30-bin`, its output base is in `~/.cache/bazel`), so the 18-minute clean
build is not paid again by DEV-18b or DEV-16 (their `.bazelrc` and `MODULE.bazel` point at the clone that built them; edit
those two paths to the new clone). Files are in `DEV-18a-artifacts/` (manager scratchpad `reports/`, not in the repository):

- baseline: `base.log`, `rows-base.jsonl` (bench, `--reuse-scratch`, `--repo=` the clone)
- profile runs: `exp.sh NAME MODE FLAGS` with `pf.sh` (the `--experimental_profile_additional_tasks` set); `c1`/`c2`/`c3`
  cold, `n1` cold `--nobuild`, `x1` cold build after that `--nobuild`, `w1`/`w2` warm, `f1`/`f2` re-analysis
- `an.py`, `sky.py`, `conc.py` read a profile (phases, skyfunction families, thread-seconds per second); `pprof.py` reads
  the `--starlark_cpu_profile` output (`s1`, `s2`); `jfr.py` reads `jfr print` text
- scaling: `batch3.log` (`sx/BUILD.bazel` of one `dart_binary(compile_mode = "kernel")` per layer K, written by hand
  into the scratch workspace; removed afterwards); `batch5.log` (`--norun_validations`); `batch6.log` (no import-check aspect, a
  one-line edit of `dart_binary.bzl` in the clone, reverted)
- JFR: `bazel --server_javabase=$JDK21 --host_jvm_args=-XX:FlightRecorderOptions:stackdepth=2048
  --host_jvm_args=-XX:StartFlightRecording=filename=X.jfr,settings=profile build //bin:kernel`, then
  `jfr print --events jdk.ExecutionSample --stack-depth 2048 X.jfr` (the Bazel-embedded JDK has no `jdk.jfr` module)

Limits: one cold profile run per kind plus two repeats (all within 1 s); the host stayed at load 13-26 with another
Bazel server running, so absolute seconds carry about 1 s of noise; the quadratic fit has three data points beyond the
two it was fitted through; cut (1)'s gain is an upper bound from that fit and from 15b's arm (b), not a run; the JFR stacks are
cut at 2,048 frames, so the name of the code that calls `NestedSet.walk` is inferred (`ActionCacheChecker` and
`ActionExecutionFunction` are the frames that appear), not read; GC is from the stock server, the JFR numbers from a JDK
21 server.

