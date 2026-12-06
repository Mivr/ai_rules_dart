#!/usr/bin/env bash
# Tests ci_scope.sh: every inert family, the default-deny rule, mixed diffs, the empty list and
# the usage errors. Offline, no git, well under a second.
set -o errexit -o nounset -o pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/ci_scope.sh"
PASS=0
FAILS=0

# expect <name> <module> <want rc> <want first stdout line> <paths, newline separated>
expect() {
  local name="$1" module="$2" want_rc="$3" want_out="$4" paths="$5" rc=0 out
  out="$(printf '%s' "$paths" | bash "$script" "$module" 2>/dev/null)" || rc=$?
  out="${out%%$'\n'*}"
  if [ "$rc" = "$want_rc" ] && [ "$out" = "$want_out" ]; then
    PASS=$((PASS + 1))
  else
    FAILS=$((FAILS + 1))
    echo "FAIL $name: $module rc=$rc out='$out' (want rc=$want_rc out='$want_out')"
  fi
}

# --- dart: the other module and its workflows are inert, everything else is not -------------
expect "dart: flutter-only PR" dart 0 inert $'rules_flutter/flutter/defs.bzl\nrules_flutter/e2e/hello_world/BUILD.bazel\n.github/workflows/flutter-ci.yaml'
expect "dart: release workflows" dart 0 inert $'.github/workflows/dart-release.yaml\n.github/workflows/dart-floor-pr.yaml\n.github/workflows/floor_pr.sh\n.github/workflows/floor_pr_test.sh'
expect "dart: macos classifiers incl. legs" dart 0 inert $'.github/macos_relevance_legs.sh\n.github/macos_relevance_legs.txt\n.github/macos_relevance_legs_test.sh\n.github/macos_inert_paths.txt'
expect "dart: ops and root notes" dart 0 inert $'ops/ci-runner/Dockerfile\nRELEASING.md\nREADME.md\n.bcr/metadata.json'
expect "dart: rules_dart source" dart 1 "relevant rules_dart/dart/defs.bzl" $'rules_flutter/flutter/defs.bzl\nrules_dart/dart/defs.bzl'
expect "dart: rules_dart docs BUILD.bazel is not inert" dart 1 "relevant rules_dart/docs/BUILD.bazel" $'rules_dart/docs/ARCHITECTURE.md\nrules_dart/docs/BUILD.bazel'
expect "dart: rules_dart docs, ai-docs and notes are inert" dart 0 inert $'rules_dart/docs/ARCHITECTURE.md\nrules_dart/docs/adr/0001.md\nrules_dart/ai-docs/performance/kernel-closure.md\nrules_dart/ai-docs/performance/results/main_6d99c78.json\nrules_dart/README.md\nrules_dart/CONTRIBUTING.md\nrules_dart/tools/closed_outlines_survey.sh'
expect "dart: ai-docs harness scripts stay relevant" dart 1 "relevant rules_dart/ai-docs/performance/harness/run.py" "rules_dart/ai-docs/performance/harness/run.py"
expect "dart: another tools script stays relevant" dart 1 "relevant rules_dart/tools/other.sh" "rules_dart/tools/other.sh"
expect "dart: an e2e README stays relevant" dart 1 "relevant rules_dart/e2e/closed_outlines/README.md" "rules_dart/e2e/closed_outlines/README.md"
expect "dart: rules_dart LICENSE is not inert" dart 1 "relevant rules_dart/LICENSE" "rules_dart/LICENSE"
expect "dart: its own workflow" dart 1 "relevant .github/workflows/dart-ci.yaml" ".github/workflows/dart-ci.yaml"
expect "dart: the classifier itself" dart 1 "relevant .github/ci_scope.sh" ".github/ci_scope.sh"
expect "dart: the classifier test" dart 1 "relevant .github/ci_scope_test.sh" ".github/ci_scope_test.sh"
expect "dart: shared CI scripts" dart 1 "relevant .github/scripts/ci_remote_cache.sh" ".github/scripts/ci_remote_cache.sh"
expect "dart: a new top-level directory" dart 1 "relevant newdir/file" "newdir/file"
expect "dart: pre-commit config" dart 1 "relevant .pre-commit-config.yaml" ".pre-commit-config.yaml"
expect "dart: nested README is not a top-level note" dart 1 "relevant rules_dart/dart/README.md" "rules_dart/dart/README.md"

# --- flutter: rules_dart outside dart/ is inert, rules_flutter and shared code are not -------
expect "flutter: dart docs and bench PR" flutter 0 inert $'rules_dart/docs/perf-gate.md\nrules_dart/tools/perf/lib/bench.dart\nrules_dart/tools/perf/test/bench_test.dart\nrules_dart/ai-docs/performance/cold-edit.md'
expect "flutter: dart e2e and dev" flutter 0 inert $'rules_dart/e2e/hello_world/BUILD.bazel\nrules_dart/dev/BUILD.bazel\nrules_dart/tool/x.dart'
expect "flutter: the survey script and rules_dart/.github" flutter 0 inert $'rules_dart/tools/closed_outlines_survey.sh\nrules_dart/.github/scripts/ci_disk_report.sh\nrules_dart/.github/workflows/release_gate.sh'
expect "flutter: rules_flutter/.github is not inert" flutter 1 "relevant rules_flutter/.github/scripts/with_resource_sampler.sh" "rules_flutter/.github/scripts/with_resource_sampler.sh"
expect "flutter: dart workflows" flutter 0 inert $'.github/workflows/dart-ci.yaml\n.github/workflows/dart-full.yaml\n.github/workflows/flutter-full.yaml'
expect "flutter: rules_flutter/docs BUILD is not inert" flutter 1 "relevant rules_flutter/docs/BUILD.bazel" "rules_flutter/docs/BUILD.bazel"
expect "flutter: docs of both modules" flutter 0 inert $'rules_flutter/docs/android-model.md\nrules_flutter/README.md\nrules_dart/README.md\nCHANGELOG.md\nrules_dart/LICENSE'
expect "flutter: release tooling" flutter 0 inert $'rules_dart/tools/release/lib/floor.dart\nrules_dart/tools/changelog/bin/x.dart\n.github/release.json'
expect "flutter: rules_dart/dart is a dependency" flutter 1 "relevant rules_dart/dart/private/dart_kernel.bzl" $'rules_dart/docs/a.md\nrules_dart/dart/private/dart_kernel.bzl'
expect "flutter: third_party is a dependency" flutter 1 "relevant rules_dart/third_party/dart_linter/x.dart" "rules_dart/third_party/dart_linter/x.dart"
expect "flutter: rules_dart root files" flutter 1 "relevant rules_dart/MODULE.bazel" "rules_dart/MODULE.bazel"
expect "flutter: e2e_runner is read" flutter 1 "relevant rules_dart/tools/e2e_runner/lib/a.dart" "rules_dart/tools/e2e_runner/lib/a.dart"
expect "flutter: repo_contents_cache is read" flutter 1 "relevant rules_dart/tools/repo_contents_cache/a" "rules_dart/tools/repo_contents_cache/a"
expect "flutter: rules_flutter source" flutter 1 "relevant rules_flutter/flutter/defs.bzl" "rules_flutter/flutter/defs.bzl"
expect "flutter: rules_flutter e2e" flutter 1 "relevant rules_flutter/e2e/hello_world/BUILD.bazel" "rules_flutter/e2e/hello_world/BUILD.bazel"
expect "flutter: its own workflow" flutter 1 "relevant .github/workflows/flutter-ci.yaml" ".github/workflows/flutter-ci.yaml"
expect "flutter: the classifier itself" flutter 1 "relevant .github/ci_scope.sh" $'rules_dart/docs/a.md\n.github/ci_scope.sh'
expect "flutter: shared CI scripts" flutter 1 "relevant .github/scripts/ci_cache_report.sh" ".github/scripts/ci_cache_report.sh"
expect "flutter: a new top-level directory" flutter 1 "relevant newdir/file" "newdir/file"
expect "flutter: pre-commit config" flutter 1 "relevant .pre-commit-config.yaml" ".pre-commit-config.yaml"

expect "flutter: module compiler unit tests only" flutter 0 inert $'rules_dart/dart/private/tools/module_compiler_test.dart\nrules_dart/dart/private/tools/module_closure_test.dart'
expect "flutter: runner_training_test.dart trains every runner" flutter 1 "relevant rules_dart/dart/private/tools/runner_training_test.dart" "rules_dart/dart/private/tools/runner_training_test.dart"
expect "flutter: other dart tests stay relevant" flutter 1 "relevant rules_dart/dart/pub/private/pub_scan_test.dart" "rules_dart/dart/pub/private/pub_scan_test.dart"

# The evidence of the two test files above: no BUILD file or .bzl file of either module names them except as
# the `main` of a dart_test, in the one BUILD file of their package. Skipped outside a git checkout.
root="$(git -C "$here" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -n "$root" ]; then
  for t in module_compiler_test.dart module_closure_test.dart; do
    other="$(git -C "$root" grep -n -F "$t" -- '*.bazel' '*.bzl' 'BUILD' | grep -v "rules_dart/dart/private/tools/BUILD.bazel:[0-9]*:    main = \"$t\"," || true)"
    if [ -n "$other" ]; then
      FAILS=$((FAILS + 1))
      echo "FAIL $t is named outside its dart_test main: $other"
    else
      PASS=$((PASS + 1))
    fi
  done
fi

# --- The pull requests that ran CI on 2026-12-06 (ci_scope_fixtures/pr-<n>.files, their final diffs) -------------
# expected.txt pins what each one would run. A hand-reviewed table: a verdict that changes here changes what CI runs.
while read -r n dart_want flutter_want; do
  case "$n" in '#'* | '') continue ;; esac
  for module in dart flutter; do
    want="${dart_want#dart=}"
    [ "$module" = flutter ] && want="${flutter_want#flutter=}"
    rc=0
    got="$(bash "$script" "$module" <"$here/ci_scope_fixtures/pr-$n.files" 2>/dev/null)" || rc=$?
    got="${got%% *}"
    if [ "$got" = "$want" ]; then PASS=$((PASS + 1)); else FAILS=$((FAILS + 1)); echo "FAIL PR #$n $module: $got (want $want)"; fi
  done
done <"$here/ci_scope_fixtures/expected.txt"

# --- lint: the ban-list lint reads the sources of both modules -----------------------------------
expect "lint: flutter source" lint 1 "relevant rules_flutter/flutter/defs.bzl" "rules_flutter/flutter/defs.bzl"
expect "lint: dependency floors table" lint 1 "relevant rules_flutter/flutter/tests/dependency_floors.json" "rules_flutter/flutter/tests/dependency_floors.json"
expect "lint: a Maven lock" lint 1 "relevant rules_flutter/flutter/private/android_model/maven_install.json" "rules_flutter/flutter/private/android_model/maven_install.json"
expect "lint: a shell script counts for the long-file report" lint 1 "relevant .github/workflows/release_prep.sh" ".github/workflows/release_prep.sh"
expect "lint: ops python" lint 1 "relevant ops/ci-runner/pins.py" "ops/ci-runner/pins.py"
expect "lint: e2e workspace" lint 1 "relevant rules_flutter/e2e/hello_world/BUILD.bazel" "rules_flutter/e2e/hello_world/BUILD.bazel"
expect "lint: unknown path" lint 1 "relevant newdir/file" "newdir/file"
expect "lint: markdown and workflows only" lint 0 inert $'rules_flutter/docs/android-model.md\n.github/workflows/flutter-ci.yaml\nREADME.md\n.bcr/metadata.json'
expect "lint: one source among inert files" lint 1 "relevant rules_flutter/flutter/a.bzl" $'README.md\nrules_flutter/flutter/a.bzl'
expect "lint: empty list" lint 2 "" ""

# --- both modules read the same diff differently ------------------------------------------------
expect "both: a rules_flutter-only PR is inert for dart, relevant for flutter" dart 0 inert "rules_flutter/flutter/a.bzl"
expect "both: a bench-only PR is relevant for dart" dart 1 "relevant rules_dart/tools/perf/lib/bench.dart" "rules_dart/tools/perf/lib/bench.dart"

# --- errors are named, never a silent verdict ----------------------------------------------------
expect "empty list" dart 2 "" ""
expect "empty list (flutter)" flutter 2 "" $'\n\n'
expect "unknown module" both 2 "" "a"
expect "no trailing newline" dart 1 "relevant rules_dart/dart/a" "rules_dart/dart/a"
rc=0
bash "$script" >/dev/null 2>&1 </dev/null || rc=$?
if [ "$rc" = 2 ]; then PASS=$((PASS + 1)); else FAILS=$((FAILS + 1)); echo "FAIL no argument: rc=$rc"; fi

echo "ci_scope_test: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
