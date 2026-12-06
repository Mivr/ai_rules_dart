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

| Knob (default)                                                                       | Audit fact                                                           | Status       |
| ------------------------------------------------------------------------------------ | -------------------------------------------------------------------- | ------------ |
| `files` 61,000 `.dart` files, tests included                                         | "about 61k `.dart` files" (#28)                                      | fact         |
| `bigFiles` 20,000 in one `dart_library`                                              | "20k-file package" edit, 260 s to 59 s (#28)                         | fact         |
| `modelsFiles` 10,082 behind a barrel                                                 | "10,082 files, 56 importers of `api_models`" (P9, #37)               | fact         |
| `modelImporters` 56, the big package among them                                      | same                                                                 | fact         |
| `appFiles` 15,000 in `featureModules` 60 + the app                                   | dev-loop app, 15k files (P11, #34); 60 modules is a guess            | fact / guess |
| `tests` 500 `flutter_test` targets, one per test file                                | "`flutter_test` bench, 25k files, 500 tests" (P12, #30)              | fact         |
| the remaining 15,418 files in about 154 small packages                               | "many small packages for the rest"; the count and tail are not given | guess        |
| srcs by `glob(["lib/**/*.dart"])`, one target per package                            | mixed granularity: a few huge targets, many small ones               | fact (shape) |
| `lib/<pkg>.dart` barrel exporting every file of `api_models`, a tenth of the others' | P9: importers through a barrel                                       | fact / guess |
| every tenth file a `part` with a 45-line `.g.dart`                                   | generated-looking big files (`*.g.dart`)                             | guess        |
| files import 1 or 2 earlier files of their package                                   | not stated: a tree, so import chains are about 14 deep               | guess        |
| 25 pub packages, 49 in the lock                                                      | "a realistic pub dependency set"; names and count are ours           | guess        |

What is not reproduced: real file sizes (ours are 20 to 60 lines, 2.5 million
lines in all), plugins and native code, assets, flavours, generated code that
reads the environment, `part of` chains and conditional imports.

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
