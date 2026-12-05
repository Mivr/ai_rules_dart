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

## Ban-list lint hole (found in review) and the audit

`test` shard 1 runs `bazel run //inventory:lint` (dart-ci.yaml, step "Ban-list lint"). It reads rules_flutter's sources (`tools/inventory/lib/lint.dart:35-56`: download helpers, action toolchains, `flutter/tests/dependency_floors.json`, Maven locks) and counts every file with a source extension (`subsystems.json:2-16`: dart bzl bazel py sh kt java swift m mm h c cc cpp) for the long-file report. A Flutter-only PR skipped by the gate would have skipped it. Fix: `ci_scope.sh lint` (default-deny: only Markdown, workflow YAML, `.bcr`, repo-level JSON/text are inert), a `lint` output of `changes`, and a job `ban-list-lint` that runs when `dart` is inert and `lint` is not (it is in `conclusion`; skipped counts as passing). Otherwise shard 1 has it, as before. The job is the same one command on a hosted runner; its cost is not measured yet (see Not checked).

Audit of every non-`bazel test` step of Dart CI (does its tool read outside rules_dart?):

| Step | Reads outside rules_dart? | Verdict |
|---|---|---|
| Ban-list lint (`test` shard 1) | yes, rules_flutter and the whole tree | covered by `ban-list-lint` |
| `Test` / Corpus / Consumer query / flake-sweep | no: `bazel test` and `bazel query` in rules_dart, sandboxed; `tools/*/test` use temp dirs (e.g. `refresh_locks_test.dart:10`, `flow_test.dart:96`); `rules_flutter` strings there are fixtures | inert for rules_flutter |
| `tools` folder tests (`inventory`, `release`, `e2e_sweep`, `conformance`, `perf`) | no: synthetic `SourceTree`s (`inventory/test/trees.dart`), only `changelog/BUILD.bazel:10` reads `../cliff.toml` (rules_dart's) | inert |
| `e2e_runner --workspace=../e2e/<ws>` (quick-a, e2e-floor, Windows) | no: rules_dart/e2e staged copies, `local_path_override` to rules_dart | inert |
| `repo_contents_cache:check -- ..` (quick-b) | `..` is rules_dart | inert |
| e2e-floor `yq ../.github/workflows/dart-ci.yaml` (dart-ci.yaml:1012) | reads dart-ci.yaml only | dart-ci.yaml is not inert |
| mod-tidy | rules_dart MODULE.bazel and lock | inert |
| `tool/doc_check` | rules_dart docs only (no rules_flutter reference), via bazel test | docs stay relevant, rules_flutter inert |
| changelog and commit-message checks | run by `dart-commit-messages.yaml`, a separate workflow, not gated here | n/a |
| macOS relevance, floor PR and release-gate tests | only pre-commit hooks (`.pre-commit-config.yaml`) and the release gate; no Dart CI job runs them | pre-commit is not gated |
| `pre-commit` (prek, all files) | the whole tree | never gated |
| `.github/scripts/*` | run by test/e2e-floor/flake-sweep | stay relevant (default-deny) |

Reverse, Flutter CI: its steps read rules_dart only through `@rules_dart//dart` labels (445 loads, `grep '@rules_dart//'` over rules_flutter; the only other mention is the `--@rules_dart//dart:analyzer_summaries` flag, flutter-ci.yaml:462). No Flutter step reads `rules_dart/docs`, `ai-docs`, `tools/perf`, `tools/inventory`, `e2e` or `dev` (grep of flutter-ci.yaml and rules_flutter finds only comments and `tools/vm/run_e2e.dart`, which no CI job runs). The `quick` job's pre-commit step is the same prek run as Dart CI's ungated `pre-commit` job, so skipping it loses nothing. `rules_dart/tools/{e2e_runner,vm,repo_contents_cache}` and `preset.bazelrc` stay relevant on purpose.

## Checked
- `bash .github/ci_scope_test.sh`: 49 passed, 0 failed (10 new `lint` cases).
- `MACOS_RELEVANCE_SKIP_HISTORY=1 bash .github/macos_relevance_legs_test.sh`: 38 passed, 0 failed.
- Both workflow files parse as YAML, and each gated job has the intended `needs`/`if`.

## Not checked here
- The `ban-list-lint` job's cost and success: this PR is relevant for Dart, so the job is skipped in its own run. It needs a Flutter-only PR to run.
- The hosted run of this PR. The base has no `ci_scope.sh`, so this PR's own run is the first to use it, and it is relevant for both modules (it edits both workflows).
- A skipped-job run end to end (a PR that really is inert). It needs a follow-up PR.

Changelog: skip

🤖 Generated with [Claude Code](https://claude.com/claude-code)

https://claude.ai/code/session_013dtyrsbgvmhWmM7KXviKbB
