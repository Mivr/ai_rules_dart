# The 61k-file tier

A generated Flutter workspace shaped like the app behind the scale audit
(`scale-audit.md`), which is not available to us. It replaces the uniform
layered graphs (2k and 10k libraries) as the size to optimise for: the owner's
app is about 61,000 `.dart` files, and a uniform chain of tiny libraries does
not behave like it.

```sh
cd rules_dart/tools
bazel run //perf:bench -- generate --profile=app61k --out=DIR   # [--seed=N]
bazel run //perf:bench -- run --flows=app61k.big_body.rules --runs=5 --scratch=DIR
bazel run //perf:bench -- list        # app61k.* flows, all on_request
```

`--profile=app61k-tiny` writes the same shape 100 times smaller (610 files) for
a smoke test. The generator is `tools/perf/lib/src/profile.dart`; one seed
gives the same bytes. The pinned pub lock is
`tools/perf/data/app61k.pubspec.lock` (49 packages, written by
`flutter pub get` of a pubspec naming 25 common packages; offline once the
repositories are fetched).

## What each knob reproduces

### Audit facts

These come from `scale-audit.md`; the audit's own workspaces are not
available, so only the sizes and counts are reproduced, not the files.

| Knob (default)                                  | Audit fact                                              |
| ----------------------------------------------- | ------------------------------------------------------- |
| `files` 61,000 `.dart` files                    | "about 61k `.dart` files" (#28)                         |
| `bigFiles` 20,000 in one `dart_library`         | "20k-file package" edit, 260 s to 59 s (#28)            |
| `modelsFiles` 10,082 behind a barrel            | "10,082 files, 56 importers of `api_models`" (P9, #37)  |
| `modelImporters` 56, the big package among them | same                                                    |
| `appFiles` 15,000 in feature modules            | dev-loop app, 15k files (P11, #34)                      |
| `tests` 500 `flutter_test` targets              | "`flutter_test` bench, 25k files, 500 tests" (P12, #30) |
| srcs by glob, a few huge targets, many small    | mixed target granularity                                |

### Guesses

None of these is in the audit. Each one shapes the numbers, so a result at this
tier is about this shape, not about the owner's app until someone compares them.

| Guess (default)                                                                                                         | Effect on the numbers                                                                   |
| ----------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| The 61,000 include the 500 test files and the barrels                                                                   | The audit says "about 61k"; whether tests are in it is unknown                          |
| All 60 features depend on `core_big`                                                                                    | An edit in `core_big` is the widest invalidation in the tier: every feature and the app |
| Each feature also takes 2 to 4 random small packages                                                                    | Sets how far a small-package edit reaches                                               |
| A third of the small packages are `flutter_library`, the rest plain Dart                                                | Sets how much compiles with the Flutter platform                                        |
| The app package depends on all 60 features                                                                              | Every feature edit reaches `//app:app`                                                  |
| Tests live only in the feature modules, 1 or more each                                                                  | A test edit rebuilds a feature library, never `core_big` or a small package             |
| 60 feature modules                                                                                                      | The audit gives 15k files, not the module count                                         |
| About 154 small packages with a long tail (3 to a few hundred files)                                                    | "Many small packages for the rest": count and sizes are ours                            |
| The `api_models` barrel exports every hand-written file (about 9.2k); other packages export a tenth (and their widgets) | P9 names a barrel; its width is ours. Every model edit is seen through the barrel       |
| Every tenth file has a 45-line `part` `.g.dart` companion                                                               | "Generated-looking big files": the share and shape are ours                             |
| A file imports 1 or 2 earlier files of its package (a tree, about 14 deep)                                              | Not stated: sets the in-package dependency shape                                        |
| 25 pub packages named, 49 in the lock                                                                                   | "A realistic pub dependency set": names and count are ours                              |
| Files are 20 to 60 lines (about 2.5 million lines in all)                                                               | The audit gives no file sizes                                                           |

### Names

The first version of the profile (`--names=v1`, the workspace `app61000-s61`)
gave every package the same top-level names: `C0..Cn`, `g0..gn`, `W0..Wn`. A
dependant's compile resolves each name it looks up to every library of a
dependency that declares it, so every package "used" the first libraries of
`api_models` by name, and an edit of one of them recompiled all 50 importers
whether or not they used it. That is an artifact of the generator, not of the
audit's app. The default (`--names=v2`, the workspace `app61000-s61-n2`) tags a
package's names (`Cb_10`, `gb_10`, `Wb_12`) and lets a share of files take a
common name (`Config`, `Logger`, one file per name and package) from a pool of 60.

| Knob (default)       | What it is                                                         |
| -------------------- | ------------------------------------------------------------------ |
| `--shared-rate` 0.05 | A guess: the share of a package's files that take a common name    |
| `--shared-pool` 60   | How many common names exist; a package shares at most this many    |
| `--names=v1`         | The first version's names, byte for byte, to reproduce its numbers |

The rate is a guess: the audit does not say how often two packages declare the
same name. With the pool at 60, a package of ten thousand files shares 60 names,
not 5% of its files. The names compose with `--structure=real`: the directory is
`app61000-s61-n2-v3-<hash>`. The pool holds no name `package:flutter/widgets.dart`
exports, and a test pins that.

What the names change, measured at 61k (v2 names, `DartKernel` recompiles of the
last edit; wall times are the median of 3 on a loaded shared host, so noisy). Measured on the generator of
the #162 branch (c75bab25), before #171 (no unused meta import) and #172 (guarded g calls) merged, and not re-measured
since:

| Flow                   | Recompiles, closed outlines off | on  | Median, off | Median, on |
| ---------------------- | ------------------------------- | --- | ----------- | ---------- |
| `app61k.models_name`   | 1                               | 1   | 16.9 s      | 15.4 s     |
| `app61k.models_member` | 1                               | 1   | 15.3 s      | 15.2 s     |
| `app61k.models_api`    | 50                              | 50  | 64.8 s      | 66.7 s     |

On v1 the name edit recompiled the colliding dependants too (about 60 s). On v2
a name or a member nobody calls recompiles only `api_models`. `models_api`
keeps its 50: the 56 importers call through the edited class, so their digests
really change, with closed outlines on or off. That fan-out is legitimate.

What is not reproduced: plugins and native code, assets, flavours, generated
code that reads the environment, `part of` chains and conditional imports.

## Determinism

One seed gives the same plan and the same files on one Dart SDK: the sizes and
dependencies come from `Random(seed)`, whose sequence is only guaranteed within
an SDK version. The `--repo` path is written into `MODULE.bazel` and `.bazelrc`
(the `local_path_override` and the `consumer.bazelrc` import), so two
workspaces generated with different `--repo` values differ in those two files
and only those.

## Flows

All are `on_request` and use `//app:app` with `-c dbg` unless said.

| Flow                        | Edit                                                                 |
| --------------------------- | -------------------------------------------------------------------- |
| `app61k.big_body.rules`     | body edit of a leaf file of the 20k-file package, then the app       |
| `app61k.models_api.rules`   | a member added to a model class the 56 importers call (outline edit) |
| `app61k.models_name.rules`  | a public function added to a file the barrel exports                 |
| `app61k.feature_body.rules` | body edit in a feature module, then the app                          |
| `app61k.test_body.rules`    | a widget test edited, `bazel test` of that one test                  |
| `app61k.lint_body.rules`    | the big-package edit with the analyze and format aspects             |
| `app61k.cold_body.rules`    | the big-package edit after a server restart                          |

The first build of a fresh scratch is the clean build (`setup_build_s` in the
first row). Use `--profile` for attribution, `--disk_cache` in a private
directory, and one output base.

## `--dep-edit-seed` at 61k (generator v3, v2 names)

Measured 2026-12-07 on main f0e214c4 (before #137, which makes `auto` a linked kernel in fastbuild and dbg; not
re-measured since) with the local rules, on one Xeon (62 GB), in a 16 GB scope
on CPUs 0-25, `--jobs=12`, `-c dbg`, `consumer_big_module.bazelrc` imported,
`--worker_extra_flag=DartKernelBig=--worker-timing` in both arms. The workspace is
`bench generate --profile=app61k --structure=real` (61,000 files, 217 packages; `core_big` is 19,513 libraries
in 10,665 SCC groups, 442 of them cycles, the largest 8,399 libraries), placed where `bench run` finds its scratch
(`gen/app61000-s61-n2`; `run` itself writes the flat structure, so the stamp was written by hand). Arm (b) adds
`--worker_extra_flag=DartKernelBig=--dep-edit-seed` and nothing else.

Pairing: two arms in one Bazel server (`bench run --arm=a: --arm=b:...`) keep two `DartKernelBig` workers, and at 61k
that did not fit the 16 GB scope: the server was killed on the first `models_api` run. The arms ran as four blocks
with one server each, **a b b a**, 3 runs per flow per block, `bazel shutdown` between blocks, so n = 6 per flow per
arm (`models_name`: a in blocks 4 and 5, b in blocks 3 and 6). Seconds are Bazel's "Elapsed time". p90 is the linear
interpolation over 6 runs, i.e. between the two slowest. Load is the 1-minute load at the start of each run
(the arms themselves are most of it; the load of other lanes was not separated).

| flow            | (a) median / p90 | (b) median / p90 | delta (medians) | recompiles (a and b)                | load a / b (min-max, median) |
| --------------- | ---------------- | ---------------- | --------------- | ----------------------------------- | ---------------------------- |
| `models_api`    | 60.4 / 62.0      | 48.6 / 49.3      | -19.5 %         | 48 `DartKernel` + 2 `DartKernelBig` | 11-16 (16) / 14-15 (15)      |
| `models_name`   | 63.2 / 63.7      | 47.5 / 48.1      | -24.9 %         | 48 + 2                              | 11-18 (16) / 11-16 (14)      |
| `models_member` | 60.1 / 61.4      | 49.5 / 50.7      | -17.7 %         | 48 + 2                              | 3-15 (7) / 5-15 (12)         |
| `big_body`      | 12.2 / 12.8      | 13.1 / 13.9      | +7.7 %          | 1 `DartKernelBig`                   | 3-14 (8) / 5-15 (10)         |
| `feature_body`  | 3.2 / 3.5        | 3.6 / 3.7        | +11.2 %         | 1 `DartKernel`                      | 2-15 (9) / 7-15 (12)         |
| `cold_body`     | 51.6 / 52.8      | 53.7 / 54.8      | +4.2 %          | 1 `DartKernelBig`                   | 2-19 (9) / 7-18 (14)         |

The three body flows involve no seed (a body edit keeps the module); the 0.4 to 0.9 s they differ by sits on the
higher load of the (b) blocks, not on the flag. They are in the table as the control. The model flows differ by
10 to 15 s, far above the 1-3 s spread between blocks.

Where the 11 to 15 s go (models flows): `core_big` is the only module that gets a seed (it is the only kept module
beside `api_models`, which keeps its body-edit path). Its largest action is 34-35 s in (a) and 21-23 s in (b), and
the `DartKernelBig` share of the critical path 53-55 s against 40-41 s. The other 48 `DartKernel` recompiles
(importers: small modules and features, nothing kept) are the same in both arms; they are the rest of the 48 s.

What the seed did, per `core_big` request (worker timing lines of 15 seeded requests of `models_api`, `models_name`
and `models_member`, 5 each, one fresh server per flow):

| fallback or counter                                                                                                     | count                                                  |
| ----------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------ |
| requests seeded (`seed=used`)                                                                                           | 15 of 15                                               |
| `seedskip=` of any reason (`closure`, `mixin-application`, `errors`, `failed`, `own-key`, `no-kernels`, `no-used-sets`) | 0                                                      |
| libraries affected (A)                                                                                                  | 0 in all 15                                            |
| importer closure                                                                                                        | 0 of 19,513 in all 15                                  |
| libraries recompiled (`seedrecompiled`)                                                                                 | 0 in all 15                                            |
| changed dependency libraries (`seedchanged`)                                                                            | 1 (14 requests), 2 (1 request, the `models_name` edit) |

So the "copied" rule (any change to a mixin's library counts as moved) and the mixin-application skip never
fired: the edited `api_models` libraries declare no mixin that `core_big` applies, and `core_big` names nothing the
edits touch. Each seeded request cost 16-20 s (one at 28 s under load) against about 29 s for the compile that
starts over (the first request of a fresh worker, 28.6-30.8 s): `seedload` 7-10 s (19,513 kernels), `seeddecide`
4-6 s of that, write 6-7 s (outline again from the libraries), compile 0.4-0.5 s. The cost left is the load and the
write, not the front end.

### `--verify-dep-edit`: 27 groups differ (stop; not for default-on)

`--worker_extra_flag=DartKernelBig=--dep-edit-seed` with `--worker_extra_flag=DartKernelBig=--verify-dep-edit`, the
`models_api` and `models_name` flows, 1 run each: **both actions fail at the first seeded `core_big` request**
(`exit=1`, seed `used`, A = 0, closure 0 of 19,513, `seedchanged` 1 and 2). The report lists `index.json` and
`k*.bin` of `core_big` as different (seeded 14,441,320 bytes in `k0.bin`, from scratch 14,448,304). The index has
27 of 10,665 SCC groups of different length (from scratch 56 or 64 bytes longer); the other 10,638 have the same
length (their bytes were not compared one by one; the verify report lists every differing file). All 27 are among the 442 groups of more than one library (2 to 21 libraries, and the
8,399-library group); none of the 10,223 single-library groups differs. The 27 groups declare no mixin and no
named mixin application (classes only; `core_big` has none), so this is not the mixin-application case the design names.

It is the seed's output that differs, not a nondeterminism of the compile: three compiles from scratch of
`core_big` on an unedited, an `api_models`-edited and an edit-reverted tree (seed off, one server) write 10,665
identical groups each (0 differences between any two). Not found by the randomized series in
`module_compiler_test.dart`, whose 36-library modules have few cycles. A reproducer: generate as above, then
`bench run --flows=app61k.models_api.rules --runs=1` with `--bazelrc-line="common --worker_extra_flag=DartKernelBig=--dep-edit-seed"`
and a second line with `--verify-dep-edit`; the report names the files.

Until this is understood and the verify run is clean on this tree, the flag stays off and is not recommended even
as an opt-in on a tree with cycles in a kept module: a wrong kernel byte is a wrong build.

Reproduce the timings: `bench run --flows=app61k.models_api.rules,... --runs=3 --scratch=S --repo=R` once per block,
with the lines above as `--bazelrc-line` (and the (b) line in the b blocks), `bazel shutdown` between blocks.
