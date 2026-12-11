# PERF-61k-A: `dart analyze` at 61k, where the time goes and how to cut it

Design note, 2026-12-11. Nothing is built. Read from the code on `main` (5a89d29d); no 61k analysis number exists
yet (see F7), so every expected effect below is an estimate until Phase 0 replaces it.

## Summary

The analysis pipeline is well shaped at the Bazel level: the aspect checks only named targets, summaries cut a
leaf body edit from 61 analyses to 1, summary actions prune unused inputs, staging is one manifest per action. What
it does not have is any incrementality **inside** an action, and no parallelism inside a target. Every
`DartAnalyzerSummary` and `DartAnalyze` request starts the analyzer from nothing and throws everything away at the end.
At 61k that cost is paid on the biggest units there are: a one-line edit in `core_big` re-summarizes and
re-analyzes all ~20,000 of its files, one file after another, in one isolate. The kernel side solved the same
problem with kept module state (P10); the analysis side has no equivalent.

The dramatic lever is to give the analyzer worker the cache the analysis server already uses (a byte store that
lives across requests, keyed by content), salted so it is correct under Bazel. That turns a big-target edit from
O(files in the target) into O(files the edit touches). The second lever is sharding big targets' analysis so a cold
run uses the cores. The rest is smaller.

## Findings

**F1. No state survives a request.** `_summarizeStaged` and `_analyze` (`dart/private/tools/analyzer_summary.dart`)
build a new `AnalysisContextCollectionImpl` per request without a `byteStore`, so the analyzer falls back to a fresh
`MemoryByteStore`, and `disposeContextCollection` drops it. The only thing kept across requests is the raw `.sum`
bytes (`SummaryByteCache`, 256 MB split over 4 workers, 64 MB each). So per request the analyzer re-reads, re-parses,
re-links and re-resolves (with lints) every file of the target. For `core_big` that is ~20k files twice per edit:
once in its summary action, once in its analyze action.

**F2. One target is analyzed serially.** `_collectAnalyzeFindings` awaits `driver.getErrors(path)` for each file in
turn in one isolate. Bazel runs targets in parallel but not files of one target, so `core_big` (~20k files) and
`api_models` (~10k) are the critical path of any cold `bazel test //...` with the aspect.

**F3. What is already good, and stays.** No propagation along `deps`; summary mode (a body edit leaves the summary
bytes unchanged, so dependants cut off: 61 → 1 analysis on the 2k tier, 41.7 s → 11.7 s, plan.md #17);
`unused_inputs_list` on summary actions (DEV-13b); format stages only own files; manifest + symlink staging;
proto workers for analyze, summary and format.

**F4. API-edit fan-out re-analyzes dependants from scratch.** Every target whose closure holds a changed summary
reruns its whole analysis (ADR 0009, Consequences). `DartAnalyze` has no `unused_inputs_list`, and summaries are per
package, so `api_models`' one summary of ~10k libraries is read by all 56 importers whatever they use.

**F5. The analyzer's cache key does not see summaries.** In `package:analyzer` a resolved unit's key comes from the
library cycle's API signature (`library_graph.dart`, `evaluateScc`), built from the API signatures of _source_ files
and of the cycles they reference. Libraries served from `librarySummaryPaths` are not source files and contribute
nothing. Checked on analyzer 10.1.0 in the local pub cache; the pinned version must be re-checked. Consequence: a
byte store reused across requests is only correct if each request's keys are namespaced by the digests of its
summary inputs (they are in `WorkRequest.inputs`). Without that, a dependency API edit would serve stale
diagnostics.

**F6. Worker affinity.** With `--worker_max_instances` 4, the next `core_big` request lands on whichever worker is
idle, so any in-memory state is likely in another process. `DartKernelBig` with `max_instances=1`
(`consumer_big_module.bazelrc`) exists for exactly this reason; analysis has no big-target mnemonic.

**F7. Nobody has measured analysis at 61k.** `app61k.lint_body.rules` failed in all five rounds of the 61k baseline
(the generator's unused `meta` import, fixed in a2c599d1 / #171) and was never re-run; `perf-gate-61k.md` defers
it. The only analysis numbers are from the 2k tier.

**F8. Format checks every file every time.** `format_runner.dart` formats each listed file per request. A `core_big`
edit format-checks ~20k files to learn about one. Cheaper per file than analysis, but the same O(target) shape.

## Plan

Each step lands on its own, measured before and after at 61k with the bench, as the review process in `README.md`
requires.

### Phase 0: measure (do first; everything else is sized by it)

- Re-run `app61k.lint_body.rules` on the current generator, n = 5, analyze group alone and with format.
- Add flows: `lint_clean` (empty caches, `bazel build //... ` with the aspect), `lint_models_api` (API edit in
  `api_models`, aspect over its 56 importers), `lint_feature_body`, `lint_cold_body` (edit after `bazel shutdown`).
- Add `--worker-timing` to `analyzer_summary` (phases: layout, collection open, summary load, file states, link,
  resolve + lints per file, lint share, write), as `DartKernel` has.
- Write `t61k-lint-baseline.md`: per flow the wall, critical path, `DartAnalyze` / `DartAnalyzerSummary` /
  `DartFormat` time and count, peak worker RSS.

Decides: how much of a `core_big` edit is summary vs analysis vs format, and how much of analysis is lints.

### Phase 1: a salted byte store across requests (the big lever)

1. Keep one `MemoryCachingByteStore` per worker process (budget by flag, e.g. 1-2 GB), and pass it as `byteStore`
   to every `AnalysisContextCollectionImpl` the worker opens, summarize and analyze alike.
2. Wrap it so each request's keys are prefixed with a salt: SHA-256 of the tool version, the SDK summary digest,
   every `--summary` input's (path, digest) sorted, the options files' digests and the declared variables. Within a
   salt the analyzer's own content keys handle the target's own files (F5).
3. Route big targets to a `DartAnalyzeBig` / `DartAnalyzerSummaryBig` mnemonic with `max_instances=1` above a file
   threshold, as `DartKernelBig` does, so the same process sees every request for `core_big` (F6).
4. A `--verify-analysis-cache` flag that analyzes each request both ways and fails on any difference in findings or
   summary bytes, and a randomized edit-series test. Default-on only after a clean verify run at 61k: the
   `--dep-edit-seed` lesson (27 wrong groups found only at 61k) applies here.

Expected: a body edit in `core_big` re-parses and re-resolves the edited file; every other file's linked bundle and
diagnostics come from the store. The summary action likewise re-links only cycles whose API signature moved (none for
a body edit). What remains is per-request fixed cost: reading and hashing 20k files to rebuild file states. Estimate:
from the full target to a few seconds. Phase 0 says what the full target costs today.

**1b, only if Phase 0 + 1 show the fixed cost is large:** keep the live collection per target in a small LRU and
call `changeFile` only for inputs whose digest changed. The staged path (`<name>.analyze.stage`) is stable per target,
so paths match across requests.

**1c, cold server (needs an owner decision):** back the memory store with a `FileByteStore` under the output base, as
the IDE does in `~/.dartServer`, so the first edit after `bazel shutdown` is as fast as a warm one. It is state
outside Bazel's action graph; the keys are content-addressed and salted, so it is a cache, never an input. Opt-in
flag first. Compare `restart-persist.md`, which reached the same question for kernels.

### Phase 2: use the cores on big targets

Shard the analyze action of a target above N files (e.g. 2,000) into K actions over a stable partition of its own
files (by directory, then hash). Every shard reads the same summaries and own sources but reports only its own files;
the stamp is the union. Resolution and lints, the bulk of the cost, divide by K; parsing and linking repeat per shard
but come from the Phase 1 store after the first. Expected: `core_big`'s share of a cold lint's critical path roughly
divided by min(K, free cores). In-worker isolates were considered and set aside: an analysis driver is not shared
across isolates, so each would rebuild the element model anyway, with none of Bazel's scheduling.

### Phase 3: narrow the API-edit fan-out (research, after Phase 0 says it matters)

- `unused_inputs_list` on `DartAnalyze`, as the summary actions have: an edit of a summary no library of the target
  read stops rerunning it. Small while summaries are per package.
- Per library cycle salts instead of one salt per request: an importer's files that cannot reach the edited library
  keep their cached diagnostics. Needs the per-library reachability the summary action already computes for its
  digests.
- Split very large summaries (`api_models`, `core_big`) into per-SCC summaries, as the kernels are split. Makes the
  two items above bite.

### Phase 4: small items

- Format verdict cache in the format worker, keyed by (file digest, formatter options, language version, formatter
  version) from `WorkRequest.inputs`: a `core_big` edit formats 1 file, not 20k (F8).
- Size the `.sum` cache (64 MB per worker) against the real summary sizes at 61k, or let the Phase 1 store subsume
  it.
- Bound memory per worker for 16 GB machines: Phase 1's budget × worker instances must fit beside the kernel workers.

## Expected effect (to be replaced by Phase 0 and each phase's numbers)

| Case                                | Today                                             | After                                                  |
| ----------------------------------- | ------------------------------------------------- | ------------------------------------------------------ |
| Body edit in `core_big`, lint       | full 20k summary + full 20k analysis + 20k format | edited file only + fixed per-request cost (Phase 1, 4) |
| Same edit after a server restart    | as above, plus worker start                       | as warm, with 1c                                       |
| Cold `bazel test //...` with aspect | critical path = serial `core_big` analysis        | divided by shard count (Phase 2)                       |
| API edit in `api_models`            | 56 importers analyzed from scratch                | unchanged until Phase 3                                |
| Feature or test edit                | one small target, already cheap                   | slightly cheaper                                       |

## Risks

- **Stale results.** F5 is the trap; the salt and the verify mode are the answer, and default-on waits for a clean
  verify at 61k.
- **Analyzer internals.** `MemoryCachingByteStore` and `FileByteStore` are under `src/`, as `AnalysisContextCollectionImpl`
  already is; the SDK bump checklist must cover them.
- **Memory.** A store sized for `core_big` beside four workers and the kernel workers can exceed a 16 GB laptop;
  the big mnemonic with one instance and a budget flag bound it.
- **Determinism.** Findings from the store must print identically; they are already sorted before printing.
