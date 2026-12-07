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
