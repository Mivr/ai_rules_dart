# The scale audit (December 2026)

Between 2026-12-01 and 2026-12-03 both rule sets were audited at about 61,000
`.dart` files, the size of the app behind issues #15 to #26, and the fixes
shipped in batches. The audit's own reports and its list of findings lived
on one developer machine and are gone. This file rebuilds the plan from what
is in the repository and on GitHub: the pull requests below, their commits,
the issues, the release tags and the perf harness. Where a source does not
say, this file says "unknown" and does not guess.

Sources, by pull request: #27 (user issues), #28 (batch 1), #30 (batch 2),
#33 (runner-provided plugins), #34 (batch 3), #36 (batch 4), #37 (P9),
#38 (P9 test fix), #39 (batch 5), #41 (batch 6, open) and #43 (batch 7,
open). Every number below is the one the pull request states; none was
re-measured when this file was written.

## What the audit measured

| Workspace               | Size                                       | Used by                  | Reproducible from the repo? |
| ----------------------- | ------------------------------------------ | ------------------------ | --------------------------- |
| The user's app          | about 61k `.dart` files                    | all "61k" numbers of #28 | No                          |
| Large package edit      | 20k-file package                           | #28                      | No                          |
| Dev-loop app            | 15k files                                  | P11 (#34, #36)           | No                          |
| Barrel workspace        | 10,082 files, 56 importers of `api_models` | P9 (#37)                 | No                          |
| Direct-import workspace | 19k files                                  | P9 (#37)                 | No                          |
| `flutter_test` bench    | 25k files, 500 tests                       | P12 (#30)                | No                          |
| ws10k                   | 11,750 files, one 10,201-file package      | P10, batch 7             | No                          |
| Synthetic Flutter app   | 2k files, 68 modules, six flavours         | P2b, P2c                 | Partly                      |
| Generated workspace     | 932 files                                  | #28 byte-identity check  | Unknown                     |

"No" means the pull request names the workspace but the repository has no
script that writes it, and none of them says how it was made. "Partly" and
"Unknown" are explained below.

### What can be regenerated

The bench harness in `rules_dart/tools/perf` writes layered library graphs.
From `rules_dart/tools`:

```sh
bazel run //perf:bench -- generate --libraries=2000 --shape=deep \
  --out=DIR [--twin=DIR2] [--flutter=true] [--package-test=true] \
  [--lines=N]
```

- `--shape` is `deep` (layers of 20 libraries) or `wide` (four layers).
  Each library imports three of the layer below.
- `--flutter=true` makes `flutter_library` targets, a widget each, with an
  app on top. `--lines` sets the body size; `--twin` also writes the
  workspace for the stock tools.
- The graph is a fair stand-in for the synthetic Flutter app (2k files). The
  pull requests do not say that the 68 modules and six flavours of #34 and
  #41 came from this generator, so that match is unconfirmed.
- The 932-file workspace of #28 is not named in the repo. `e2e/smoke` is
  the other workspace #28 compared against main.

The nightly workflow `.github/workflows/dart-perf-scale-linux.yaml` ("Dart
Perf Scale Linux") runs only the flows `analysis.` and `actions_per_source.`
without the stock ones, on generated deep and wide graphs of 2,000 and 5,000
libraries, and uploads a table. It measures the analysis phase. It does not
measure kernel compile, edit or link times, so it covers none of the batch
1 to 7 timings. `perf-gate.md` says what a gate on these flows would need.

## How to re-measure a number

- **Edit flows on a generated graph.** `bench run --flows=dart.body.500k.rules`
  and `dart.api.500k.rules` run a body edit and an API edit on a generated
  2,000-library, 500,000-line graph (`bench list` shows all flow ids).
  `--scratch=DIR` is required, and a baseline needs at least 5 runs.
- **Worker timing.** `--worker_extra_flag=DartKernel=--worker-timing` and
  `--worker_extra_flag=DartKernelLink=--worker-timing` make the kernel
  workers log per-request phase times and why cached state was dropped
  (added for #17 in #27).
- **Compile counts.** The P2b, P2c and P9 tables count front-end compiles.
  Count `DartKernel` actions in the build's action summary or in
  `--profile`, on a workspace with the same shape.
- **Memory.** `--max-rss-mb` and `--evict-others-above-mb` bound workers;
  peak memory in #39 is per worker.
- **Byte identity.** Compare the kernel, outline and app files of two
  builds. #28, #34, #37, #39 and #41 each state they did this.

The big workspaces cannot be rebuilt, so a re-measure at 61k needs the
user's own app. Compare shapes (importer counts, package size) rather than
absolute seconds.

## Releases

A pull request is "released in" the first tag whose history contains its
merge commit (`git tag --contains`). `rules_flutter` needs a minimum
`ai_rules_dart`; those floor commits (#35, #40, #42) are release plumbing.

| PR                          | Merged     | rules_dart     | rules_flutter  |
| --------------------------- | ---------- | -------------- | -------------- |
| #27 user issues             | 2026-12-01 | 0.33.0         | 0.36.0         |
| #28 batch 1                 | 2026-12-02 | 0.34.0         | 0.37.0         |
| #30 batch 2                 | 2026-12-02 | 0.35.0         | 0.38.0         |
| #33 runner_provided_plugins | 2026-12-02 | 0.36.0         | 0.39.0         |
| #34 batch 3                 | 2026-12-02 | 0.36.0         | 0.40.0         |
| #36 batch 4                 | 2026-12-03 | 0.37.0         | 0.41.0         |
| #37 P9                      | 2026-12-03 | 0.37.0         | 0.42.0         |
| #38 P9 test fix             | 2026-12-03 | 0.37.0         | 0.42.0         |
| #39 batch 5                 | 2026-12-03 | 0.38.0         | not yet        |
| #41 batch 6                 | open       | planned 0.39.0 | planned 0.44.0 |
| #43 batch 7                 | open       | after 0.39.0   | after 0.44.0   |

The "not yet" and "planned" cells come from the pull request bodies. #39
asks to merge after rules_dart 0.37.0 and rules_flutter 0.42.0 are
released, so that those tags do not contain it; rules_dart 0.38.0 has it,
and its rules_flutter side (the pin check) is in no rules_flutter tag yet.
#41 asks to merge after rules_dart 0.38.0 and rules_flutter 0.43.0, and #43
after #41 and after rules_dart 0.39.0 and rules_flutter 0.44.0. So the
planned tags are: #41 in rules_dart 0.39.0 and rules_flutter 0.44.0; #43 in
the release after those. Treat them as unconfirmed.

## Findings and items

Ids: P- and B-numbers are the audit's own, as the pull requests print
them. A pull request prints some ids for a whole section: P13 and P14 for the
project index and pub hub, B10 and P15 for the extensions, B11 and B12 for
hermetic outputs, P4b and B9 for the app rules. The sources do not match
those to single items, so they are not matched here. P1, P3 and P5 to P8
appear in no source, and no source defines the audit's list: unknown. Other
item names are short names made up for this table. The "Released" column
gives the first rules_dart and rules_flutter tag that contains the pull
request's merge commit, from the table above.

Statuses: released, merged (not yet released), open PR, held back, not
started.

| Id or item                           | Area                | PR   | Released (dart / flutter) | Status             |
| ------------------------------------ | ------------------- | ---- | ------------------------- | ------------------ |
| Worker timing (#17)                  | kernel              | #27  | 0.33.0 / 0.36.0           | released           |
| Plugin hop (#20)                     | plugins             | #27  | 0.33.0 / 0.36.0           | released           |
| Overlay shape (#21)                  | plugins             | #27  | 0.33.0 / 0.36.0           | released           |
| `manifest_values` (#24)              | Android             | #27  | 0.33.0 / 0.36.0           | released           |
| Android model without SDK (#25)      | Android             | #27  | 0.33.0 / 0.36.0           | released           |
| Stale `const` (B1)                   | kernel              | #28  | 0.34.0 / 0.37.0           | released           |
| Hidden compile errors                | kernel              | #28  | 0.34.0 / 0.37.0           | released           |
| Plugin reached through own library   | plugins             | #28  | 0.34.0 / 0.37.0           | released           |
| Plugins in pub cycles                | pub                 | #28  | 0.34.0 / 0.37.0           | released           |
| Params files for long argument lists | layering            | #28  | 0.34.0 / 0.37.0           | released           |
| Kernel writing, large packages       | kernel              | #28  | 0.34.0 / 0.37.0           | released           |
| `_makeStable`, large closures        | kernel              | #28  | 0.34.0 / 0.37.0           | released           |
| Link cache sizing                    | kernel              | #28  | 0.34.0 / 0.37.0           | released           |
| Shared compiler for flavours         | kernel              | #28  | 0.34.0 / 0.37.0           | released           |
| Worker memory eviction               | kernel              | #28  | 0.34.0 / 0.37.0           | released           |
| Import check without VM module       | layering            | #28  | 0.34.0 / 0.37.0           | released           |
| App.framework.zip stored             | macOS               | #28  | 0.34.0 / 0.37.0           | released           |
| Debug web build                      | web                 | #28  | 0.34.0 / 0.37.0           | released           |
| Lint summary fast path               | lint                | #28  | 0.34.0 / 0.37.0           | released           |
| Tools out of flavour configs         | kernel              | #30  | 0.35.0 / 0.38.0           | released           |
| Constants read before strip          | kernel              | #30  | 0.35.0 / 0.38.0           | released           |
| P13, P14 project index, pub hub      | pub                 | #30  | 0.35.0 / 0.38.0           | released           |
| B10, P15 reproducible extensions     | pub                 | #30  | 0.35.0 / 0.38.0           | released           |
| B11, B12 hermetic outputs            | hooks, web, Android | #30  | 0.35.0 / 0.38.0           | released           |
| P12 `flutter_test` analysis          | kernel              | #30  | 0.35.0 / 0.38.0           | released           |
| P4b, B9 app rules                    | macOS, desktop      | #30  | 0.35.0 / 0.38.0           | released           |
| `runner_provided_plugins` (#32)      | Apple               | #33  | 0.36.0 / 0.39.0           | released           |
| P2b shared Apple modules             | flutter             | #34  | 0.36.0 / 0.40.0           | released           |
| P11 dev loop seed                    | flutter_dev         | #34  | 0.36.0 / 0.40.0           | released           |
| Batch 3 loose ends                   | pub, Android        | #34  | 0.36.0 / 0.40.0           | released           |
| P11 follow-up: defines               | flutter_dev         | #36  | 0.37.0 / 0.41.0           | released           |
| P9 library outlines                  | kernel              | #37  | 0.37.0 / 0.42.0           | released           |
| P9 test isolation                    | kernel              | #38  | 0.37.0 / 0.42.0           | released           |
| P10 kept module state                | kernel              | #39  | 0.38.0 / not yet          | released           |
| Pin check reverse case               | Android             | #39  | 0.38.0 / not yet          | merged, unreleased |
| Release rate-limit wait (900 s)      | release             | #39  | 0.38.0 / not yet          | released           |
| P2c flavours share modules           | flutter             | #41  | planned 0.39.0 / 0.44.0   | open PR            |
| Digest write in sequence             | kernel              | #41  | planned 0.39.0 / 0.44.0   | open PR            |
| Release wait up to an hour           | release             | #41  | planned 0.39.0 / 0.44.0   | open PR            |
| P10 write reuse (batch 7)            | kernel              | #43  | later                     | open PR            |
| x64 crash fix (hoisted load)         | kernel              | #43  | later                     | open PR            |
| Issues #15, #16, #19, #22, #23, #26  | kernel, Android     | none | unknown                   | unknown            |

Issues #15 to #26 are all closed; #27 fixes #17, #18 and #20, #21, #24,
#25 (#18 is a CONTRIBUTING change). #27 says #15, #16, #19, #22, #23 and #26
"describe code v0.31.0 replaced and are answered separately". No pull request
in this list changes them, so how they were closed is unknown here.

### Before and after, per item

Each entry gives the problem, the fix, and the numbers the pull request
states. A number with no pull request after it is from the entry's own pull
request. "Audit" means a 61k-file prototype that the pull request says was
not re-measured on its branch (#28).

**Correctness**

- **Stale `const` (B1), #28.** A module kept a stale `const` after a super
  class's const constructor changed, because the unused-inputs list dropped
  the outline. Fixed by keeping the input (commit 42fed31d). New `e2e/codegen`
  step. P9 and P10 later reuse this as "the B1 rule".
- **Hidden compile errors, #28.** A compile error in a library's own sources
  left the library out and the action exited 0, so the degraded module was
  cached. Now that library's `DartKernel` action fails (27cc4fe2). New step
  in `e2e/kernel_dep_shape`; #30 runs it as an expected failure in CI.
- **Plugin through a library (#20, #27, #28).** Plugins reached only through
  a plain `dart_library` are registered on every platform, and their native
  code and assets are bundled. #28 makes such a plugin count as direct, so
  the app's chosen federated implementation wins. Behaviour change: an app
  can now hit a federation error or build plugin native code that was hidden.
- **Plugins in pub cycles, #28.** A federated implementation in a pub cycle
  keeps its `implements`, and the cycle member declares its own plugin.
- **Overlay shape (#21), #27.** `plugin_platforms_json` accepts the pubspec
  shape and fails analysis on unknown keys; it used to drop every platform
  silently.
- **`manifest_values` (#24), #27.** `flutter_android_app.manifest_values`
  sets manifest placeholders in Bazel. #24 also asked for `exclude_plugins`
  and a `flutter_android_bundle` Dart side; #27 does not mention them:
  unknown.
- **Android model without the SDK (#25), #27.** A workspace with an Android
  model loads without the SDK; Android targets fail when built, with the
  `ANDROID_HOME` message. README notes `rules_android_ndk` 0.1.5 minimum.
- **Long argument lists, #28.** The import check, link check,
  `DartBaselineSlice` and link-hook actions always use params files. The
  import check had failed on any package of about 5k files or more.
- **Hook kernels, #30.** Compiled with `org-dartlang-root` URIs so they are
  identical across machines (`:hook_kernel_test`).
- **Web service worker, #30.** Version is the SHA-256 of the bundle, so
  `pwa = True` bundles are byte-identical.
- **Android, #30.** The Gradle fallback's AAR is `no-cache`. The debug
  `_apk` and `_bundle` Dart parts store `kernel_blob.bin` uncompressed.
- **Desktop bundles, #30.** Linux and Windows bundles nest at
  `<label>/<app_name>`, so two apps with one `app_name` in a package no
  longer conflict.
- **`runner_provided_plugins` (#32), #33.** Since #20, plugins reach the app
  through every plain library that depends on their package, which brought
  hub Apple libraries into builds that need the runner's own CocoaPods. The
  new attribute leaves a named package's Apple libraries out; a typo fails
  at analysis. Three new analysis tests; with the filter disabled, two of
  them fail.
- **Pin check, #34 and #39.** #34 says to fix the overlay when it leaves out
  a plugin's Android side. #39 adds `lock_packages` to the pin so an overlay
  that adds an Android side is told to remove `android` from the overlay.
  Existing pins pass; pinning once adds the list; `android_pin --check`
  ignores it.
- **Flutter dev defines, #36.** `flutter_dev run` and `attach` pass the
  app's `defines`, `dart_defines` file and `//flutter:extra_dart_defines` to
  the stock tool, so the seed applies with no user flags. `--flavor` is not
  added automatically. `--norun_validations` was measured (saves 0.1 to
  0.3 s per edit) and not adopted, since it hides import and layering
  errors.

**Performance, kernel**

| Item                                                | Before                   | After                         | PR  |
| --------------------------------------------------- | ------------------------ | ----------------------------- | --- |
| Edit in a 20k-file package (audit)                  | 260 s                    | 59 s                          | #28 |
| Clean build compiler time (audit)                   | 261 s                    | 140 s                         | #28 |
| Link: leaf edit (audit)                             | 7.9 s                    | about 2 s                     | #28 |
| Link: target switch (audit)                         | 5.3 s                    | about 1.3 s                   | #28 |
| P12: `flutter_module_tools` at 25k files, 500 tests | about 0.6 s              | 0.1 s                         | #30 |
| P9: API edit nobody uses, 10,082-file barrel ws     | 56 compiles, 7.5 s       | 1 compile, 1.6 s              | #37 |
| P9: added top-level function                        | 56 compiles, about 7.5 s | 1 to 3 compiles, 1.5 to 2.2 s | #37 |
| P9: body-only edit                                  | 1 compile, 1.1 s         | 1 compile, 1.8 s              | #37 |
| P9: clean build, wall                               | 14.2 s                   | 18.1 s (+27%)                 | #37 |
| P9: API edit, 19k direct-import ws                  | 174 compiles, 15 s       | 1 compile, 0.6 s              | #37 |
| P10: body edit, ws10k, module action                | 15.8 / 17.1 s            | 5.5 / 5.6 s                   | #39 |
| P10: body edit, ws10k, wall                         | 18.2 / 19.4 s            | 7.5 / 7.7 s                   | #39 |
| P10: API edit, leaf file, wall                      | about 19 s               | 8.1 s                         | #39 |
| P10: API edit, mid-chain, wall                      | about 19 s               | 13.2 s                        | #39 |
| P10: API edit at the root of every import chain     | 16.1 s                   | 16.1 s                        | #39 |
| P10: clean build, wall                              | 20.8 to 21.5 s           | 20.8 s                        | #39 |
| P10 write reuse: body edit, worker write            | 3.9 to 4.0 s             | 0.7 to 0.8 s                  | #43 |
| P10 write reuse: body edit, worker total            | 5.3 to 5.6 s             | 2.3 to 2.4 s                  | #43 |
| P10 write reuse: API edit nobody imports, write     | 4.0 s                    | 1.0 to 1.3 s                  | #43 |
| P10 write reuse: API edit nobody imports, total     | 5.9 s                    | 3.0 to 3.8 s                  | #43 |

Notes on the table.

- #28's kernel items (the 260 and 261 s rows) come from the audit, not from
  that branch. #28 says it checked byte-identical kernel outputs against
  main on a 932-file generated workspace and on `e2e/smoke`.
- P9 (#37): the added-name case reran 3.8 of 56 importers on average. About
  1 in 20 names lands in a shard most importers look up, and then nearly all
  rerun. All 11,458 kernel, outline and app files were byte-identical to
  main. The accepted cost is the clean-build and body-edit slowdown, mostly
  from writing about 29k small fingerprint and shard files.
- P9 was first ready on `batch3/outlines` and held back from #34: no gain
  for apps importing packages through barrels, and 4 to 7% on clean builds.
  #37 states it covers barrels. The branch measurement (+4 to 7%) and the
  shipped one (+27% clean, barrel workspace) are of different code and
  workspaces; both are as stated.
- P10 (#39): peak worker memory 3.3 to 6.8 GB on main and 3.8 to 6.4 GB with
  the change. One worker passing 3 GB on a 10k-file package predates it.
  `--keep-module-min-sources=N` (default 256; 0 turns it off) sets the
  threshold.
- Batch 7 (#43): the numbers were taken before two later changes (all
  libraries stripped up front; kept kernels read once before the loop) and
  are being re-measured. They are not final.

**Performance, flavours, Apple and dev loop**

| Item                                                          | Before                     | After                              | PR  |
| ------------------------------------------------------------- | -------------------------- | ---------------------------------- | --- |
| P2b: `app_dev_ios_sim` after `app_dev_macos`, module compiles | 69                         | 1                                  | #34 |
| P2b: second flavour's iOS build                               | 69 compiles, 24 s          | 1 compile, 2 s                     | #34 |
| P2c: second flavour's first build, front-end compiles         | 68                         | 5 (63 copied)                      | #41 |
| P2c: second flavour's first build, wall                       | 13 to 46 s (median 20.6 s) | 10 to 14 s (median 12.2 s)         | #41 |
| P11: first compile at 15k files                               | 16.2 s                     | 2.4 s plus 0.6 s to write the seed | #34 |
| P11: peak memory                                              | 4.5 GB                     | 2.6 GB                             | #34 |
| Digest writes, 10,000 files of 2 KB                           | 620 ms                     | 360 ms                             | #41 |

- P2b (#34): measured on a 2k-file synthetic app. App kernels are
  byte-identical to main and release (`-c opt`) action keys are unchanged.
  Kept separate on purpose: defines cannot leave library compiles, because
  libraries read `fromEnvironment` at compile time. That is P2c.
- P2c (#41): the five that still compile are `flutter` and its registrant
  twin (both read `appFlavor`), and three web plugins that leave a library
  out, so every input counts as used; those three compile to the shared
  bytes. Kernels are byte-identical for all six flavours of the synthetic app
  and for `linux_example`'s three apps with defines. `--@rules_flutter//
flutter:share_flavour_modules=false` restores the old configuration.
- Digest writes (#41): a module with a 10k-file package writes about 24,000
  small files. dart:io's async writes, 32 at a time, were slower than
  synchronous ones.
- P11: the seed applies only when the stock tool would compile the same
  thing. Without a stock `flutter`, no real `run`, hot reload or device
  install was done; the seed was proven against the stock frontend server
  directly.

**Performance, packaging, pub and lint**

| Item                                                     | Before | After                  | PR  |
| -------------------------------------------------------- | ------ | ---------------------- | --- |
| macOS `App.framework.zip` action (`macos_example`)       | 833 ms | 111 ms                 | #28 |
| Lint of Flutter libraries, small workspace, Starlark CPU | 1.44 s | 0.41 s                 | #28 |
| Lint at 61k (audit)                                      | 95 s   | 1.9 s                  | #28 |
| Extension lockfiles                                      | n/a    | about 364k lines fewer | #30 |

- Lockfiles (#30): the flutter and pub extensions are `reproducible` and
  keep only their facts, so lockfiles no longer differ between macOS and
  Linux. Watches, `Podfile.lock` slicing and the pub.dev per-version query
  are also in #30, and #34 extends the per-version query to the plan tool.
- #30 breaking change (`perf(flutter)!`): the default `pub_packages` is
  `@<hub>//packages:main`, and NOTICES leaves out dev-only licences unless
  `pub_packages = "@<hub>//packages"`.
- Web (#28): `js_fallback = "auto"` skips the dart2js fallback in debug, and
  web compiles book memory with `resource_set`. No numbers stated.
- Other #28 items without stated numbers: worker memory (workers drop other
  flavours' state above 2048 MB; `--max-rss-mb` is a hard budget), the
  import check's VM module, and the shared flavour compiler.
- Release plumbing: rules_flutter 0.40.0's release build failed on an
  anonymous 403 from the releases API. #39 makes `release_prep.sh` wait for
  the reset when it is within 15 minutes
  (`RELEASE_PREP_RATE_LIMIT_MAX_WAIT`). rules_dart 0.38.0's release then
  stopped on a reset 957 s away, so #41 raises the default to 3,660 s.

## Open follow-ups

Ranked by value, highest first. The ranking is the judgement of the author
of this file; the sources do not rank them.

1. **Re-measure batch 7 (#43).** Its timings predate two changes (all
   libraries stripped up front, kept kernels read once before the loop) and
   its body says they are being re-measured. Do this on ws10k-like input
   (a 10k-file package) before #43 merges. The ws10k workspace is not in the
   repo, so a stand-in must be generated or supplied.
2. **Flavour-module sharing (P2c, #41) on other platforms.** Byte identity
   was checked on Linux and on the synthetic app only. Android, iOS, macOS,
   Windows and web apps are explicitly not checked. The off switch is
   `--@rules_flutter//flutter:share_flavour_modules=false`.
3. **The user's own 61k workspace.** No pull request ran it. Every 61k
   figure comes from the audit's prototypes (#28), and #37 lists it as not
   checked. Until someone runs it, the real gain of batches 1 to 7 on the
   app behind issues #15 to #26 is unknown.
4. **The AOT hoisted-load VM bug (#43).** The AOT compiler hoisted the load
   of `before.groups` above a bool-promoted null test, loading a field of
   `null` into a stack slot that x64's scavenger then followed. #43 works
   around it (9acc61e6, reading through a nullable `_Written?`); #43 says no
   dartbug has been filed. Evidence to attach: a replay of hello_world's 41
   module requests in one x64 worker under Rosetta crashed in 11 of 34 runs of
   the variants that kept the promoted read, in none of 32 without it, and in
   none of 16 with the fix. The crash was a segfault in the VM's scavenger on
   Linux and macOS x64 and an access violation on Windows, never on arm64.
5. **Android coverage.** Android was not run in #28, #30, #34, #37 and #39:
   no SDK on the author's machine. Open items: the pin check on a real app
   and the Android e2e (#34), and the Gradle side that writes
   `lock_packages` (#39). Windows was not run for P10 (#39) or #37.
6. **Other "Not checked here" items.**
   - #28: `:verify_macos_app_test` needs Accessibility permission; the app
     was launched and checked by hand. The 61k numbers were not re-measured
     on its branch.
   - #30: Linux and Windows bundle paths could not be run there.
   - #34, #36: no stock `flutter`, so no real `run`, `attach`, hot reload or
     device install.
   - #37: the `kernel_dep_shape` steps ran by hand on a copy, not through
     the e2e harness.
   - #39: P10 on a Flutter target was not run; the `reused-wrong` fallback
     never triggered; the rate-limit wait was tested against a faked `curl`
     only.
7. **No performance gate.** `perf-gate.md` lists what a CI gate lacks:
   baselines taken on the gate's runner type, a quiet runner, a
   pull-request trigger, pinned actions and a first baseline. None of the
   timings above is guarded by a check, and the nightly scale workflow
   covers only the analysis phase, so a regression in compile or edit times
   would not fail CI.
8. **The cost P9 accepted (#37).** A clean build is 27% slower and a body
   edit 0.7 s slower on the barrel workspace, and a new name that lands in a
   popular shard reruns nearly every importer (about 1 name in 20). The
   "barrel follow-up" that #34 held P9 for is, as far as #37 states, done:
   it covers importers through a barrel. No source plans work on the cost.
9. **Items the sources leave open.** The audit's finding list itself (P1,
   P3 and P5 to P8 and any other ids) is in no source. How issues #15, #16,
   #19, #22, #23 and #26 were resolved is unstated, and #24's
   `exclude_plugins` and `flutter_android_bundle` Dart side are not in #27.
   If the audit reports turn up, add them here.
