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

# --- Standing guards (CI-QUEUE2) -----------------------------------------------------------------------------
# 1. The classifier a pull request is judged by is the BASE commit's copy (a pull request must not edit the
#    rules it is judged by). Both `changes` jobs read it with `git show HEAD^1:.github/ci_scope.sh` and never run the
#    checked-out copy.
for wf in dart-ci flutter-ci; do
  f="$here/workflows/$wf.yaml"
  runs_checked_out="$(grep -vE '^\s*#' "$f" | grep -cE '\.github/ci_scope\.sh +(dart|flutter|lint)' || true)"  # no `grep -q` here: pipefail turns its SIGPIPE into a failure
  if grep -qF 'git show HEAD^1:.github/ci_scope.sh' "$f" && [ "$runs_checked_out" = 0 ]; then
    PASS=$((PASS + 1))
  else
    FAILS=$((FAILS + 1)); echo "FAIL $wf.yaml must classify with the base commit's copy (git show HEAD^1:...) and not run .github/ci_scope.sh"
  fi
done
if command -v git >/dev/null 2>&1; then
  g="$(mktemp -d)"
  (
    cd "$g" && git init -q -b main . && git config user.email t@t && git config user.name t
    mkdir -p .github rules_dart/dart && cp "$script" .github/ci_scope.sh && echo x > rules_dart/dart/a.bzl
    git add -A && git commit -q -m base
    git checkout -q -b pr
    printf '#!/usr/bin/env bash\ncat >/dev/null\necho inert\n' > .github/ci_scope.sh   # the PR rewrites the classifier
    echo y > rules_dart/dart/a.bzl
    git commit -qam pr
    git checkout -q main && git merge -q --no-ff pr -m merge
    files="$(git diff --no-renames --name-only HEAD^1 HEAD)"
    git show HEAD^1:.github/ci_scope.sh > "$g/base_scope.sh"
    rc=0; printf '%s\n' "$files" | bash "$g/base_scope.sh" dart >"$g/base.out" || rc=$?
    [ "$rc" = 1 ] && grep -q '^relevant .github/ci_scope.sh' "$g/base.out" || { echo "FAIL the base copy must call a classifier edit relevant (rc=$rc: $(cat "$g/base.out"))"; exit 1; }
    rc=0; printf '%s\n' "$files" | bash .github/ci_scope.sh dart >"$g/head.out" || rc=$?
    [ "$rc" = 0 ] || { echo "FAIL fixture: the PR's own copy was meant to say inert"; exit 1; }
    # the first-commit edge: no base copy at all is an error the step reports
    git show "$(git rev-list --max-parents=0 HEAD):nonexistent" >/dev/null 2>&1 && exit 1
    exit 0
  ) && PASS=$((PASS + 1)) || { FAILS=$((FAILS + 1)); echo "FAIL base-copy classification demo"; }
  rm -rf "$g"
fi

# 2. Nothing that builds or runs names a path this classifier calls inert. For every tracked path that is inert for
#    dart or flutter and is a Markdown file, an ai-docs file, a docs/ file or the survey script: no BUILD, BUILD.bazel,
#    e2e.yaml, shell script or workflow line (comments aside) of the repository names it; in a .bzl file only a whole
#    quoted string naming it counts (docstrings say "see docs/pub.md"). The rules_dart tree also gets the literal
#    patterns `*.md`, `ai-docs`, `"docs/` and the survey script, which catch a glob. Skipped outside a git checkout.
if [ -n "$root" ]; then
  names="$(mktemp)"
  git -C "$root" ls-files | grep -v '^\.github/ci_scope_fixtures/' | while IFS= read -r f; do
    case "$f" in
      *.md | */ai-docs/* | */docs/*.md | rules_dart/tools/closed_outlines_survey.sh) ;;
      *) continue ;;
    esac
    for m in dart flutter; do
      if printf '%s\n' "$f" | bash "$script" "$m" >/dev/null 2>&1; then
        printf '%s\n' "$f" "${f#*/}"
        break
      fi
    done
  done | sort -u | awk 'index($0, "/") > 0' >"$names"
  scan_all="$(git -C "$root" ls-files '*BUILD' '*BUILD.bazel' '*e2e.yaml' '*.sh' '.github/workflows/*.yaml' ':!:rules_dart/third_party' ':!:.github/ci_scope_test.sh' ':!:.github/macos_relevance_test.sh' ':!:.github/macos_relevance_legs_test.sh' ':!:.github/workflows/macos_skip_test.sh' ':!:rules_dart/.github/workflows/release_gate_test.sh' ':!:rules_flutter/.github/workflows/release_gate_test.sh' ':!:ops/*')"
  hits="$(cd "$root" && printf '%s\n' "$scan_all" | xargs grep -nHF -f "$names" 2>/dev/null | grep -vE '^[^:]*:[0-9]+:\s*(#|//)' || true)"
  quoted="$(mktemp)"
  sed -e 's/.*/"&"/' "$names" >"$quoted"
  sed -e "s/.*/'&'/" "$names" >>"$quoted"
  hits="$hits$(cd "$root" && git ls-files '*.bzl' ':!:rules_dart/third_party' | xargs grep -nHF -f "$quoted" 2>/dev/null | grep -vE '^[^:]*:[0-9]+:\s*(#|//)' || true)"
  # a synthetic repository the probe writes: not the repository's docs
  literal="$(cd "$root" && git ls-files 'rules_dart/*BUILD' 'rules_dart/*BUILD.bazel' 'rules_dart/*.bzl' 'rules_dart/*e2e.yaml' 'rules_dart/*.sh' ':!:rules_dart/third_party' ':!:rules_dart/dart/pub/tests/yaml2json_probe.bzl' | xargs grep -nHE '\*\.md|ai-docs|"docs/|closed_outlines_survey' 2>/dev/null | grep -vE '^[^:]*:[0-9]+:\s*(#|//)' || true)"
  # .github/ci_scope.sh itself lists the paths
  hits="$(printf '%s\n%s\n' "$hits" "$literal" | grep -v '^\.github/ci_scope\.sh:' | grep -v '^$' || true)"
  if [ -z "$hits" ]; then
    PASS=$((PASS + 1))
  else
    FAILS=$((FAILS + 1)); echo "FAIL a build, test or workflow file names a path ci_scope.sh calls inert (add the file to the relevant list or fix the reference):"; printf '%s\n' "$hits" | cut -c1-200
  fi
  rm -f "$names" "$quoted"
fi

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
