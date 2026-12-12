#!/usr/bin/env bash
# Which module's CI does a pull request's diff need to run?
#
# Usage: ci_scope.sh dart|flutter|lint < changed-paths
#   stdin   the pull request's changed paths, one per line, repository-relative (renames
#           listed as a delete and an add, so both paths are judged)
#   dart    can the diff change anything a job of dart-ci.yaml builds or reads (every host)?
#   flutter the same for flutter-ci.yaml
#   lint    can the diff change the result of the ban-list lint (`bazel run //inventory:lint` in
#           rules_dart/tools)? It reads the checked-in sources of BOTH modules (and every shell,
#           Python and Starlark file of the repository for its long-file report), so a diff that
#           is inert for dart can still be relevant for it. dart-ci.yaml's `ban-list-lint` job
#           runs when dart is inert and lint is not; test shard 1 runs it otherwise.
# Output: `inert` or `relevant <first relevant path>` on stdout.
# Exit:   0  inert (every path is on the module's inert list)
#         1  relevant
#         2  usage error or an empty path list (never a silent "relevant" or "inert")
#
# DEFAULT-DENY: a path no pattern below names is relevant, so a new directory, a new
# workflow or a renamed file runs the module's jobs until a line is added with its
# evidence. Patterns are bash `case` patterns over the path; `*` also matches `/`.
#
# Used by the `changes` jobs of dart-ci.yaml and flutter-ci.yaml (read lazily from a blob-less
# sparse checkout), which skip the module's jobs when the diff is inert for it:
#   - on a pull request: the base commit's copy of this file;
#   - on a push to main: push_skip.sh classifies the whole diff from the newest ancestor whose push
#     run passed, with the copy of this file AT THAT ANCESTOR (never the pushed commits' own).
# Nightly, dispatch and tag runs never call it: they run everything. Editing this file, its test
# or the two CI workflows is never inert, so a change to the classifier runs both modules in full.
set -o errexit -o nounset -o pipefail

die() {
  echo "ci_scope: $*" >&2
  exit 2
}

# Paths no job of either module reads: the release, publish, tag and perf workflows, the
# macOS classifiers (read by the Full workflows only), the floor pull request, the runner
# image sources (ops/ci-runner: no job of dart or flutter reads it; its own tests run in the `ops-tests`
# job of dart-ci.yaml, selected by the `ops` step of `changes`, not by this file), the Bazel Central
# Registry metadata, repository-level notes, and the agent pipeline.
inert_both() {
  case "$1" in
    .bcr/* | LICENSE | renovate.json | README.md | RELEASING.md) return 0 ;;
    ops/*) return 0 ;;
    .github/workflows/*-release.yaml | .github/workflows/*-tag.yaml | .github/workflows/*-publish.yaml) return 0 ;;
    .github/workflows/*-auto-release.yaml | .github/workflows/*-commit-messages.yaml) return 0 ;;
    .github/workflows/dart-perf-*.yaml | .github/workflows/flutter-perf-*.yaml) return 0 ;;
    .github/workflows/dart-floor-pr.yaml | .github/workflows/floor_pr.sh | .github/workflows/floor_pr_test.sh) return 0 ;;
    .github/workflows/release_prep.sh | .github/workflows/release_prep_test.sh) return 0 ;;
    .github/workflows/macos_skip.sh | .github/workflows/macos_skip_test.sh) return 0 ;;
    .github/workflows/push_skip.sh | .github/workflows/push_skip_test.sh) return 0 ;;
    .github/workflows/xeon_route_test.py) return 0 ;;
    # The agent pipeline (.github/agents/README.md): the dispatcher, the agent run, the reviewer,
    # the Mac mini route they and the Full workflows call, and the instructions they hand to a
    # model at run time. No job of dart-ci.yaml or flutter-ci.yaml reads or calls one of them
    # (their `conclusion` jobs only cite agents/README.md in a comment), and actionlint and the
    # workflow-permission hook still check the YAML in dart-ci's unconditional `pre-commit` job.
    .github/agents/* | .github/workflows/agent-*.yaml | .github/workflows/runner-route.yaml) return 0 ;;
    .github/workflows/full_legs.sh | .github/workflows/full_legs_test.sh | .github/workflows/flake_sweep_scope_test.sh | .github/workflows/disk_cache_save_test.sh) return 0 ;;
    .github/macos_relevance.sh | .github/macos_relevance_test.sh | .github/macos_inert_paths.txt) return 0 ;;
    .github/macos_relevance_legs.sh | .github/macos_relevance_legs_test.sh | .github/macos_relevance_legs.txt) return 0 ;;
    rules_dart/.github/workflows/release_gate.sh | rules_dart/.github/workflows/release_gate_test.sh) return 0 ;;
    rules_flutter/.github/workflows/release_gate.sh | rules_flutter/.github/workflows/release_gate_test.sh) return 0 ;;
  esac
  return 1
}

# dart-ci.yaml: no rules_dart test on any host reads the other module or the Flutter
# workflows (the same list that skipped the Windows shards since CI-09).
#
# rules_dart's own prose and measurements are inert too (CI-QUEUE2). Evidence, from the
# 2026-12-06 tree: no BUILD file, .bzl file, test or e2e spec of rules_dart names a Markdown
# file under docs/ or ai-docs/ or one of its top-level notes as an input (`grep` for `.md`,
# `docs/` and `ai-docs` in BUILD.bazel, *.bzl, *.dart, *.sh and e2e.yaml finds comments and
# one rules_flutter path in tools/release, which tests it in a temporary tree);
# `dart/tests/dev_bazelrc_test.dart` only cites README.md in a comment. docs/BUILD.bazel (the
# Starlark doc extraction) is NOT inert: only the `.md` files are listed. The perf result JSON
# under ai-docs/performance/results/ is read by no tool. `tools/closed_outlines_survey.sh`
# is a manual survey script that nothing runs or loads. ai-docs/performance/harness/ holds
# the Python scripts a reviewer ran from a scratch directory (its README says they are not
# repository tooling): no BUILD file, test, e2e spec or workflow names one, and the 15 .py
# files already there are not run by CI. The ban-list lint still sees these
# paths through `ci_scope.sh lint`, which has its own list.
inert_dart() {
  case "$1" in
    rules_flutter/* | .github/workflows/flutter-*.yaml) return 0 ;;
    rules_dart/docs/*.md | rules_dart/ai-docs/*.md | rules_dart/ai-docs/performance/results/*.json) return 0 ;;
    rules_dart/README.md | rules_dart/AGENTS.md | rules_dart/CLAUDE.md | rules_dart/CONTRIBUTING.md | rules_dart/SECURITY.md) return 0 ;;
    rules_dart/tools/closed_outlines_survey.sh) return 0 ;;
    rules_dart/ai-docs/performance/harness/*) return 0 ;;
  esac
  return 1
}

# flutter-ci.yaml: rules_flutter loads `@rules_dart//dart/...` labels only (445 loads, none
# of another rules_dart package), through the sibling-directory local_path_override. So
# rules_dart's docs, e2e and dev workspaces, its release/perf/inventory tools and the Dart
# workflows cannot change a Flutter job. Markdown is no label of any rules_flutter graph
# (the evidence of macos_inert_paths.txt); rules_flutter/docs is NOT inert as a directory: it has a
# BUILD.bazel whose doc-extract tests `bazel test //...` runs. rules_dart/tools/{e2e_runner,vm,
# repo_contents_cache} and preset.bazelrc are NOT listed: Flutter jobs read them.
inert_flutter() {
  case "$1" in
    *.md | rules_dart/LICENSE | rules_flutter/LICENSE | rules_dart/cliff.toml | rules_flutter/cliff.toml) return 0 ;;
    .github/release.json) return 0 ;;
    rules_dart/docs/* | rules_dart/ai-docs/*) return 0 ;;
    rules_dart/e2e/* | rules_dart/dev/* | rules_dart/tool/*) return 0 ;;
    rules_dart/tools/changelog/* | rules_dart/tools/conformance/* | rules_dart/tools/e2e_sweep/*) return 0 ;;
    rules_dart/tools/inventory/* | rules_dart/tools/perf/* | rules_dart/tools/refresh_locks/*) return 0 ;;
    rules_dart/tools/release/*) return 0 ;;
    rules_dart/tools/closed_outlines_survey.sh) return 0 ;;
    rules_dart/.github/*) return 0 ;;
    # Unit tests of the module compiler: each is the `main` of one dart_test of its package and named
    # nowhere else (ci_scope_test.sh checks that against the BUILD files). A Flutter job loads the package
    # but builds no test of it. NOT a pattern over *_test.dart: runner_training_test.dart trains every
    # dart_test's runner, and other test files are exported or passed to macros.
    rules_dart/dart/private/tools/module_compiler_test.dart | rules_dart/dart/private/tools/module_closure_test.dart) return 0 ;;
    .github/workflows/dart-*.yaml | .github/workflows/flutter-full.yaml) return 0 ;;
  esac
  return 1
}

# The legs of flutter-ci.yaml that build no Apple code and load none of these files' features:
# Android, the examples, web and Linux integration, Windows. Unit tests, the quick checks, the small
# legs (they hold the Apple workspaces that Linux can analyse) and the app leg (it loads every
# extension, so a file that does not load still fails) run for any relevant file.
# Listed: workspaces and tools only Apple jobs run, and the SwiftPM model's own files, which an app
# reaches only through a `swiftpm_model.json` that no workspace of those legs has. NOT listed:
# flutter/private/swiftpm_{manifest,package,translate,...}.bzl and flutter_pub_apple*.bzl (but for the
# model's), which every plugin repository of every platform loads and runs, and extensions.bzl.
inert_flutter_others() {
  ! inert_flutter "$1" || return 0
  case "$1" in
    rules_flutter/e2e/ios_*/* | rules_flutter/e2e/swiftpm_*/* | rules_flutter/e2e/macos_example/* | rules_flutter/e2e/apple_pin/*) return 0 ;;
    rules_flutter/tools/ios_bundle/* | rules_flutter/tools/apple_pin/* | rules_flutter/tools/swiftpm_pin/*) return 0 ;;
    rules_flutter/flutter/private/apple_pin.bzl | rules_flutter/flutter/private/swiftpm_pin*.bzl) return 0 ;;
    rules_flutter/flutter/private/swiftpm_model/* | rules_flutter/tests/swiftpm_*/*) return 0 ;;
    rules_flutter/docs/swiftpm-model-data/*) return 0 ;;
  esac
  return 1
}

# The ban-list lint (rules_dart/tools/inventory/lib/lint.dart) reads rules_flutter's flutter/
# sources, flutter/tests/dependency_floors.json and its Maven locks, and counts every file
# with a source extension (subsystems.json: dart bzl bazel py sh kt java swift m mm h c cc cpp)
# for the long-file report. So only files that are not sources and that no rule opens are
# inert: Markdown, workflow YAML, the Registry metadata and the repository-level JSON/text.
inert_lint() {
  case "$1" in
    *.md | LICENSE | rules_dart/LICENSE | rules_flutter/LICENSE | renovate.json) return 0 ;;
    .bcr/* | .github/release.json | .github/macos_inert_paths.txt | .github/macos_relevance_legs.txt) return 0 ;;
    .github/workflows/*.yaml) return 0 ;;
  esac
  return 1
}

[ "$#" -eq 1 ] || die "usage: ci_scope.sh dart|flutter|flutter-others|lint < changed-paths"
module="$1"
case "$module" in
  dart | flutter | flutter-others | lint) ;;
  *) die "module '$module' is not dart, flutter, flutter-others or lint" ;;
esac

seen=0
while IFS= read -r path || [ -n "$path" ]; do
  [ -n "$path" ] || continue
  seen=$((seen + 1))
  if [ "$module" = lint ]; then
    ! inert_lint "$path" || continue
  elif inert_both "$path" || "inert_${module//-/_}" "$path"; then
    continue
  fi
  echo "relevant $path"
  exit 1
done
[ "$seen" -gt 0 ] || die "the path list is empty"
echo inert
