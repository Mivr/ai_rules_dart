# The 61k tier: baseline of the released rules (generator v1)

What a developer pays at the audit-shaped 61,000-file Flutter app, measured with the released rules. The tier is
described in the perf tier doc (`docs/perf-tier-61k.md`): which facts come from the audit and which are guesses. The
numbers here are the "before" for every later perf card. **Generator v1:** all packages declare the same top-level
names (`C0..C299`, `g0..g299`), so the two `models_*` rows are probably an artifact of the generator (see "Known
artifact"); do not use them to size a fix until they are re-run on the next generator.

## Setup

| what           | value                                                                                                                                                               |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| rules_dart     | 0.43.0 via `archive_override`, `sha256-1tbs4dP7uPW+xVcAqME/P5NRsZChLMjD96gUEQoGbSo=`, hex sha256 `d6d6ece1d3fbb8f5bec55700a8c13f3f9351b190a12cc8c3f7a814110a066d2a` |
| rules_flutter  | 0.48.0 via `archive_override`, `sha256-b9Kb3rgjVt+H98PUxNXh6Ij48Vs8DzwW3FNR3g3FKD0=`, hex sha256 `6fd29bdeb82356df87f7c3d4c4d5e1e888f8f15b3c0f3c16dc5351de0dc5283d` |
| prebuilt tools | used: the rules' prebuilt tool table is populated in the release; `aquery //app:app` shows no `module_compiler` build action                                        |
| Flutter / Dart | Flutter 3.47.7, its bundled Dart SDK 3.13.5                                                                                                                         |
| Bazel          | 9.3.0                                                                                                                                                               |
| workspace      | `bench generate --profile=app61k --rules-archives=dart@0.43.0:...,flutter@0.48.0:...`: 61,000 files, 217 packages, 500 tests                                        |
| host           | one Xeon, 62 GB; rounds ran in a 16 GB cgroup scope pinned to CPUs 0-35, `--jobs=36`, `--local_resources=memory=14000`, own disk cache; neighbours had CPUs 36-55   |
| measure        | `bench run`, one run per invocation, `-c dbg //app:app` (test and lint flows as in the flow table), client wall                                                     |

Generator: `rules_dart/tools/perf` (`bench generate --profile=app61k`), seed 61, deterministic per SDK version and
`--repo` path.

## Clean build (consumer-equivalent)

Empty output base and empty disk cache, `-c dbg //app:app`: **287 s** client wall, Bazel elapsed 249 s, critical path 115 s,
619 actions (206 worker, 198 sandbox, 204 local, 11 internal). Server peak 5.0 GB, workers peak 10.0 GB.

| part                                                                     | cost                                                                                                                                     |
| ------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------- |
| one-time repository fetch (2,062 repository events, union of their time) | 54 s, all in the first 65 s of the build; largest: `flutter_linux-x64` 26 s, `flutter_linux_sysroot_x64` 15 s, `flutter_assets_tool` 7 s |
| DartKernel                                                               | 205 actions, 748 s summed                                                                                                                |
| DartOutline (publish Flutter outline)                                    | 82 actions, 167 s summed                                                                                                                 |
| DartImportCheck                                                          | 194 actions, 97 s summed                                                                                                                 |
| link                                                                     | 1 action, 5.5 s                                                                                                                          |

The same workspace with the 3.13.5 SDK built from source (`local_path_override`, no prebuilt tools): 1,848 s, of which
the module compiler build was 783 s. That column is **not comparable**: it measures a setup a consumer of the release
never has. It is kept only so nobody mistakes it for the product.

## Edit flows

Seconds, `n=5` per flow, five rounds of the seven flows in a rotated order (below), with the other perf lanes paused (other projects' processes were not). `max` is the slowest of the five runs; with five runs there is no
meaningful p90. `cpu 0-35` is the mean busy percent of the pinned CPUs over the run, from `/proc/stat`
deltas at 10 s; whole-host load is recorded for each run but includes the neighbours.

| flow           | what is edited                                 | median | max of 5 | min-max   | spawns (critical path)                      |
| -------------- | ---------------------------------------------- | ------ | -------- | --------- | ------------------------------------------- |
| `feature_body` | body of a file in one feature module           | 5.5    | 6.2      | 4.8-6.2   | 1 DartKernel, 1 link (1.5 s + 1.8 s)        |
| `test_body`    | body of a widget test, `bazel test`            | 7.0    | 15.1     | 4.8-15.1  | 1 DartKernel, 1 link, 1 TestRunner (2.6 s)  |
| `big_body`     | body of a leaf file in the 20k-file `core_big` | 18.5   | 19.6     | 15.8-19.6 | 1 DartKernel (14.1 s), 1 link               |
| `cold_body`    | the same edit after `bazel shutdown`           | 58.3   | 59.6     | 56.0-59.6 | 1 DartKernel (35.6 s), 1 link               |
| `models_api`   | a member added to a model in `api_models`      | 60.7   | 61.2     | 58.8-61.2 | **50 DartKernel** + outline + link (57.5 s) |
| `models_name`  | a public function added in `api_models`        | 60.2   | 61.7     | 52.6-61.7 | **50 DartKernel** + outline + link (56.0 s) |

Per run (seconds, load1 at the start, mean cpu 0-35 percent), in execution order:

| flow           | runs                                                                      |
| -------------- | ------------------------------------------------------------------------- |
| `feature_body` | 4.8 (70, 22), 6.2 (18, 16), 5.0 (18, 20), 5.5 (16, 19), 5.8 (19, 15)      |
| `test_body`    | 4.8 (54, 20), 15.1 (51, 15), 6.2 (37, 17), 7.4 (32, 12), 7.0 (33, 16)     |
| `cold_body`    | 57.8 (22, 21), 56.0 (10, 16), 59.6 (16, 19), 58.3 (21, 20), 59.0 (17, 18) |
| `big_body`     | 17.2 (18, 19), 15.8 (9, 12), 18.5 (34, 15), 18.6 (38, 16), 19.6 (24, 12)  |
| `models_api`   | 60.7 (42, 20), 58.8 (7, 17), 61.2 (19, 15), 60.8 (19, 17), 59.7 (21, 16)  |
| `models_name`  | 60.2 (16, 15), 61.7 (16, 17), 52.6 (36, 16), 61.5 (19, 17), 60.1 (20, 17) |

The pinned CPUs were 12-22 percent busy on average and never saturated: Bazel's actions on these edits are mostly
serial, so the host's other load did not decide these numbers. The `test_body` outlier (15.1 s, round 2) was at 15
percent CPU and load 51 (shared memory or disk); it was not redone. Its other four runs are 4.8-7.4 s, so the max of
that flow is one run, not a spread.

Flow order, which changes the numbers (the earlier run of one flow leaves its edit and its workers behind):
round 1: `feature_body, test_body, lint_body, cold_body, big_body, models_api, models_name`; round 2: `cold_body, big_body,
models_api, models_name, feature_body, test_body, lint_body`; round 3: `models_name, feature_body, test_body, lint_body,
cold_body, big_body, models_api`; round 4: `lint_body, cold_body, big_body, models_api, models_name, feature_body,
test_body`; round 0 (run last): `big_body, models_api, models_name, feature_body, test_body, lint_body, cold_body`. Each
round starts from the server of the round before; `cold_body` shuts the server down itself. The flow `lint_body` is in
the order but not in the table, see below. The lint flow runs the analyze aspect only, without the format group
(which fails on unformatted generated files).

**`lint_body` is excluded from this reference set.** It failed in all five rounds: the generator wrote an unused
`import 'package:meta/meta.dart'` into the 364 files whose class extends Equatable, and the analyze aspect exits 1 on a
warning. That is a generator bug, not a rule cost. The fix is PR #171 (it rebases after #162 and #167). The lint flow
will be measured on the next generator.

## What a developer pays per day

An assumed day, so the ranking is by cost and the assumptions can be changed: 60 edits of feature files, 10 of
`core_big`, 8 edits of the shared models, 30 test runs, 4 server restarts, one clean build (the first of the day or CI).

| rank    | what                                             | per occurrence           | per day     | evidence                                                                                                                                                                               |
| ------- | ------------------------------------------------ | ------------------------ | ----------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1       | shared-model edit (`models_api` / `models_name`) | 60 s                     | about 480 s | 50 DartKernel actions on every run; probably the generator artifact, see below                                                                                                         |
| 2       | feature-module edit                              | 5.5 s                    | about 330 s | 1 kernel + 1 link, 1.5 s + 1.8 s on the critical path; the rest is Bazel's fixed cost per command                                                                                      |
| 3       | test run                                         | 7 s                      | about 210 s | 2.6 s of test runner on top of 1 kernel + 1 link                                                                                                                                       |
| 4       | `core_big` edit                                  | 18.5 s                   | about 185 s | DartKernel 14.1 s on one 20k-file package; how much of it is worker eviction (the kept state of `core_big` evicted when `api_models` compiles in the same worker) is not measured here |
| 5       | server restart, then the first edit              | 58 s against 18.5 s warm | about 160 s | `cold_body` critical path: DartKernel 35.6 s against 14.1 s warm; the restart itself is cheap, see (a)                                                                                 |
| (daily) | clean build                                      | 287 s                    | 287 s       | 54 s of it is the one-time fetch                                                                                                                                                       |

## Analysis (loading and analysis phases)

Light measurements, 4 GB cgroup scope on CPUs 46-55 (`--jobs=4`), beside another lane's build, on the 61k workspace after a
warm-up. `--nobuild //app:app` means no action runs: the cost is the Bazel server start, loading and analysis.

| measure                                                           | command                                                              | runs (s, whole command) |
| ----------------------------------------------------------------- | -------------------------------------------------------------------- | ----------------------- |
| (a) no-op after `bazel shutdown`                                  | `bazel build --nobuild //app:app`                                    | 11.3, 13.4, 11.3        |
| (b) no-op after one changed build option (`--define=bench_opt=N`) | `bazel build --nobuild --define=bench_opt=N //app:app`               | 4.9, 4.4, 4.3           |
| (c) profile of the restart no-op                                  | (a) with `--profile=... --experimental_profile_include_target_label` | 14.5                    |

The (c) profile: Bazel launch 2.1 s; module processing 4.1 s; package loading 3.7 s summed over threads (431 packages);
repository fetch 2.2 s summed (everything cached); Starlark user functions 22.4 s summed (78 calls, nested ones counted
twice; the heaviest, `_dart_library_impl`, is 11 calls, 2.6 s). The loading and analysis phases are therefore not a
bottleneck of the released rules here: a restart costs about 11-14 s and an option change about 4-5 s, so the 61k tier does not show a
500 s analysis phase; the large "analysis" time of the first 61k run was the source build of the module compiler (783 s), not analysis.

## Known artifact: the `models_*` rows

All packages of generator v1 declare the same top-level names. The module compiler resolves a looked-up name to every
library that declares it, so an importer's own `C5` counts as a use of `api_models`' `C5`; all 50 importers then
recompile for a member nobody calls. The `.unused_inputs` of one importer (not part of these runs) would show it: it should list the shared names as used. If a v2 generator with
per-package unique names (plus a realistic share of common names) drops those rows, the 480 s per day of rank 1 shrinks
accordingly and the feature edit, the test run and the `core_big` edit become the top three. Re-run the `models_*` flows on the new generator before acting on rank 1.

## Not done in this document

The offline proof (a clean build with the network blocked, or a seeded `MODULE.bazel.lock`) is not in this document; it
needs a fresh fetch and runs after the other lanes' builds. The `test_body` outlier was not redone.

## Reproduce

```text
bench generate --profile=app61k --out=DIR --repo=REPO \
  --rules-archives=dart@0.43.0:sha256-1tbs4dP7uPW+xVcAqME/P5NRsZChLMjD96gUEQoGbSo=,flutter@0.48.0:sha256-b9Kb3rgjVt+H98PUxNXh6Ij48Vs8DzwW3FNR3g3FKD0=
bench run --flows=app61k.big_body.rules --runs=1 --scratch=SCRATCH --repo=REPO \
  --option=rules_archives=dart@0.43.0:...,flutter@0.48.0:... --bazel="BAZEL" --out=rows.jsonl
```

The scratch directory holds `gen/app61000-s61-release`, the workspace made by `generate` (a symlink to it works).
