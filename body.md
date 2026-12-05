## What changed

**Before:** every PR ran the whole Dart CI (about 24 jobs, 190 hosted job-minutes) and the whole Flutter CI (about 16 jobs, 135 minutes), whatever it touched. Only the Windows shards had a path filter.

**Now:**
- `.github/ci_scope.sh dart|flutter` classifies a PR's changed paths, default-deny. A path not named on the module's inert list runs the module's jobs. The classifier, its test and both CI workflows are never inert.
- The `changes` job of each workflow runs it on pull requests (merge-commit diff, `--no-renames`). Push, nightly, dispatch and tag runs run everything, as before.
- Every job of `dart-ci.yaml` except `pre-commit`, and every job of `flutter-ci.yaml`, now needs `changes` and skips when its module is inert. `conclusion` already counts `skipped` as passing, and a failed `changes` fails it. The Windows shards follow the same answer (Dart) or both answers (Flutter).
- Dart inert: `rules_flutter/*`, the Flutter workflows, release/floor/perf workflows, the macOS classifier files (#93 legs files included), floor PR files (#100), `ops/`, `.bcr/`, root notes. This is the list that already skipped the Windows shards.
- Flutter inert: rules_dart's docs, e2e, dev, release/perf/inventory/conformance tools, Markdown, the Dart workflows. rules_flutter loads only `@rules_dart//dart` labels. `rules_dart/tools/{e2e_runner,vm,repo_contents_cache}` and `preset.bazelrc` are not listed: Flutter jobs read them.
- Checked and left relevant on purpose: `rules_dart/docs` and `ai-docs` for Dart (`tool/doc_check` reads them), `rules_flutter/docs` as a directory (it has a BUILD with doc-extract tests; only `*.md` is inert), `.github/scripts/*` (the cache steps run them).
- `.pre-commit-config.yaml`: hook for `ci_scope_test.sh`, and a hook for `macos_relevance_legs_test.sh` that had none.

## Hosted PR cost, 3 shapes

Baseline is measured: 60 completed PR runs of each workflow since 2026-12-03 (`gh api .../runs/<id>/jobs`, `completed_at - started_at`, skipped jobs excluded, queue time excluded). After is modelled from the same per-job means by dropping the jobs the classifier skips.

| PR shape | jobs before | job-min before | jobs after | job-min after |
|---|---|---|---|---|
| Dart rules (`rules_dart/dart/**`) | 41 | 325 | 41 | 325 |
| Flutter rules (`rules_flutter/flutter/**`) | 41 | 325 | 20 | 138 |
| rules_dart docs/bench (`rules_dart/docs`, `tools/perf`) | 41 | 325 | 26 | 194 |
| Markdown in rules_flutter only | 41 | 325 | 4 | 4 |

Mean queue time per job over those runs: Dart CI 11.8 min, Flutter CI 5.1 min.

## Checked
- `bash .github/ci_scope_test.sh`: 39 passed, 0 failed.
- `MACOS_RELEVANCE_SKIP_HISTORY=1 bash .github/macos_relevance_legs_test.sh`: 38 passed, 0 failed.
- Both workflow files parse as YAML, and each gated job has the intended `needs`/`if`.

## Not checked here
- The hosted run of this PR. The base has no `ci_scope.sh`, so this PR's own run is the first to use it, and it is relevant for both modules (it edits both workflows).
- A skipped-job run end to end (a PR that really is inert). It needs a follow-up PR.

Changelog: skip

🤖 Generated with [Claude Code](https://claude.com/claude-code)

https://claude.ai/code/session_013dtyrsbgvmhWmM7KXviKbB
