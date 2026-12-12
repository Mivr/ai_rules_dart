#!/usr/bin/env bash
# Tests macos_relevance.sh: synthetic repositories for each rule, then the last 100 first-parent
# commits of main (pinned results plus an independent path oracle). Offline, seconds.
# The history part needs a clone with that history (a shallow checkout fails it by name);
# MACOS_RELEVANCE_SKIP_HISTORY=1 leaves it out.
set -o errexit -o nounset -o pipefail
# A commit hook run from a linked worktree passes these on; with them the fixtures below would be
# written into the real repository (its config and index), not into the temporary one.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR GIT_PREFIX

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/macos_relevance.sh"
rules="$here/macos_inert_paths.txt"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
PASS=0
FAILS=0

ok() { PASS=$((PASS + 1)); }
bad() {
  FAILS=$((FAILS + 1))
  echo "FAIL $*"
}

# expect <name> <want rc> <want stdout> <git dir> <args...>
expect() {
  local name="$1" want="$2" out="$3" dir="$4" rc=0 got
  shift 4
  got="$(cd "$dir" && bash "$script" "$@" 2>"$work/err")" || rc=$?
  if [ "$rc" -ne "$want" ]; then
    bad "$name: exit $rc, want $want ($got / $(cat "$work/err"))"
  elif [ "$got" != "$out" ]; then
    bad "$name: stdout '$got', want '$out'"
  else ok; fi
}

repo="$work/repo"
git init -q "$repo"
git -C "$repo" config user.email t@example.invalid
git -C "$repo" config user.name t

# commit_files <message> <path=content>...: writes the files, commits, sets $C to the commit.
commit_files() {
  local msg="$1" spec
  shift
  for spec in "$@"; do
    mkdir -p "$repo/$(dirname "${spec%%=*}")"
    printf '%b\n' "${spec#*=}" >"$repo/${spec%%=*}"
  done
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "$msg"
  C="$(git -C "$repo" rev-parse HEAD)"
}

dep() { printf 'module(name = "x")\nbazel_dep(name = "ai_rules_dart", version = "%s", repo_name = "rules_dart")' "$1"; }
floors() { printf '{\\n  "floor": "%s",\\n  "current": "%s",\\n  "resolved": "%s"\\n}' "$1" "$1" "$1"; }

commit_files base \
  "README.md=a" "rules_flutter/MODULE.bazel=$(dep 0.39.0)" "rules_flutter/e2e/hello_world/MODULE.bazel=$(dep 0.39.0)" \
  "rules_flutter/flutter/tests/dependency_floors.json=$(floors 0.39.0)" \
  "rules_flutter/MODULE.bazel.lock={}" "rules_dart/dart/defs.bzl=x" "rules_flutter/flutter/private/android_model/a.bzl=x" \
  "rules_flutter/e2e/android_example/BUILD.bazel=x" "rules_dart/e2e/hello_world/BUILD.bazel=x" \
  "rules_dart/e2e/pub_lock/BUILD.bazel=x" "rules_flutter/docs/a.txt=x" "newdir/file.txt=x"
base="$C"

# --- synthetic cases --------------------------------------------------------------------------
commit_files md "README.md=b" "rules_flutter/docs/a.txt=y" "rules_dart/ai-docs/x.txt=y"
expect "docs and markdown are inert (dart)" 0 "" "$repo" "$C^" "$C" --module dart
expect "docs and markdown are inert (flutter)" 0 "" "$repo" "$C^" "$C" --module flutter
expect "docs and markdown are inert (no module)" 0 "" "$repo" "$C^" "$C"

expect "empty diff is inert" 0 "" "$repo" "$base" "$base" --module flutter

commit_files rules "rules_dart/dart/defs.bzl=y"
expect "a rule file is relevant for dart" 1 "rules_dart/dart/defs.bzl" "$repo" "$C^" "$C" --module dart
expect "a rules_dart rule file is relevant for flutter" 1 "rules_dart/dart/defs.bzl" "$repo" "$C^" "$C" --module flutter
expect "relevant for either module without --module" 1 "rules_dart/dart/defs.bzl" "$repo" "$C^" "$C"

commit_files android "rules_flutter/flutter/private/android_model/a.bzl=y"
expect "android_model is relevant for flutter (loaded by the rules)" 1 "rules_flutter/flutter/private/android_model/a.bzl" "$repo" "$C^" "$C" --module flutter
expect "rules_flutter is inert for dart" 0 "" "$repo" "$C^" "$C" --module dart
expect "rules_flutter is not inert without --module" 1 "rules_flutter/flutter/private/android_model/a.bzl" "$repo" "$C^" "$C"

commit_files e2e "rules_flutter/e2e/android_example/BUILD.bazel=y" "rules_dart/e2e/pub_lock/BUILD.bazel=y"
expect "workspaces outside the legs are inert" 0 "" "$repo" "$C^" "$C" --module flutter
commit_files e2e2 "rules_flutter/e2e/hello_world/BUILD.bazel=y"
expect "a core flutter workspace is relevant" 1 "rules_flutter/e2e/hello_world/BUILD.bazel" "$repo" "$C^" "$C" --module flutter
expect "a core flutter workspace is inert for dart" 0 "" "$repo" "$C^" "$C" --module dart
commit_files e2e3 "rules_dart/e2e/hello_world/BUILD.bazel=y"
expect "a core dart workspace is relevant for dart" 1 "rules_dart/e2e/hello_world/BUILD.bazel" "$repo" "$C^" "$C" --module dart
expect "a dart workspace is inert for flutter" 0 "" "$repo" "$C^" "$C" --module flutter

commit_files unknown "newdir/file.txt=y"
expect "an unlisted path is relevant (default-deny)" 1 "newdir/file.txt" "$repo" "$C^" "$C" --module dart

# Files no macOS leg reads (CI-MAC3): the runner image, prek, the Linux CI scripts and the two CI workflows.
commit_files ciscaffold \
  "ops/ci-runner/Dockerfile=y" "ops/ci-runner/tests/test_x.py=y" ".pre-commit-config.yaml=y" \
  ".github/scripts/ci_cache_report.sh=y" ".github/workflows/dart-ci.yaml=y" ".github/workflows/flutter-ci.yaml=y"
expect "ops, prek, CI scripts and the CI workflows are inert (flutter)" 0 "" "$repo" "$C^" "$C" --module flutter
expect "ops, prek, CI scripts and the CI workflows are inert (dart)" 0 "" "$repo" "$C^" "$C" --module dart
expect "ops, prek, CI scripts and the CI workflows are inert (no module)" 0 "" "$repo" "$C^" "$C"
# CI plumbing only the CI workflows, prek and the perf gate read (CI-MAC cut 2).
commit_files plumbing \
  ".github/ci_scope.sh=y" ".github/ci_scope_test.sh=y" ".github/ci_scope_fixtures/pr-1.files=y" \
  ".github/ci_retry_on_fetch_failure_test.sh=y" ".github/perf_gate_history_test.sh=y" ".github/perf_gate_issue_test.sh=y" \
  ".github/workflow_permissions_test.py=y" ".github/patches/apple-hooks-on.patch=y" \
  ".github/workflows/flutter-perf-macos.yaml=y" ".github/workflows/flutter-perf-linux.yaml=y" \
  "rules_flutter/.github/scripts/with_resource_sampler.sh=y" "rules_flutter/.github/scripts/host_memory_report.sh=y"
expect "CI plumbing is inert (flutter)" 0 "" "$repo" "$C^" "$C" --module flutter
expect "CI plumbing is inert (dart)" 0 "" "$repo" "$C^" "$C" --module dart
# What the legs do read stays relevant, next to the plumbing: the diff names only the relevant paths.
commit_files plumbing_and_leg_files \
  ".github/ci_scope.sh=z" ".github/workflows/flutter-full.yaml=z" "rules_flutter/.github/actions/android-ndk/action.yaml=z" \
  "rules_flutter/.github/scripts/enable_linux_sandbox.sh=z"
expect "plumbing beside a leg's own files names only the leg's files" 1 \
  ".github/workflows/flutter-full.yaml
rules_flutter/.github/actions/android-ndk/action.yaml
rules_flutter/.github/scripts/enable_linux_sandbox.sh" "$repo" "$C^" "$C" --module flutter
# The Full workflows hold the legs' steps; the dedupe step and its classifier decide what runs. All stay relevant.
for rel in .github/workflows/dart-full.yaml .github/workflows/flutter-full.yaml .github/workflows/macos_skip.sh \
  .github/scripts_extra/a.sh .github/actions/x/action.yaml ops_extra/a.txt; do
  commit_files "keep $rel" "$rel=y"
  expect "$rel is relevant (default-deny)" 1 "$rel" "$repo" "$C^" "$C"
done

# Floor commit shapes.
commit_files floor \
  "rules_flutter/MODULE.bazel=$(dep 0.40.0)" "rules_flutter/e2e/hello_world/MODULE.bazel=$(dep 0.40.0)" \
  "rules_flutter/flutter/tests/dependency_floors.json=$(floors 0.40.0)" "README.md=c"
floor="$C"
expect "a floor commit is inert for flutter" 0 "" "$repo" "$floor^" "$floor" --module flutter
expect "a floor commit is inert for dart" 0 "" "$repo" "$floor^" "$floor" --module dart

commit_files floor_extra "rules_flutter/MODULE.bazel=$(dep 0.41.0)\nbazel_dep(name = \"foo\", version = \"1\")"
expect "a MODULE.bazel with another line is relevant for flutter" 1 "rules_flutter/MODULE.bazel" "$repo" "$C^" "$C" --module flutter
commit_files floor_lock "rules_flutter/MODULE.bazel.lock={\"a\": 1}"
expect "a lockfile change is relevant for flutter" 1 "rules_flutter/MODULE.bazel.lock" "$repo" "$C^" "$C" --module flutter
commit_files floor_json2 "rules_flutter/flutter/tests/dependency_floors.json={\\n  \"floor\": \"0.41.0\",\\n  \"extra\": \"x\"\\n}"
expect "a floor table with another key is relevant" 1 "rules_flutter/flutter/tests/dependency_floors.json" "$repo" "$C^" "$C" --module flutter
commit_files floor_other "rules_flutter/e2e/hello_world/MODULE.bazel=$(dep 0.42.0)\nbazel_dep(name = \"bar\", version = \"1\")"
expect "an e2e MODULE.bazel with another line is relevant" 1 "rules_flutter/e2e/hello_world/MODULE.bazel" "$repo" "$C^" "$C" --module flutter

# Renames judge both paths; deletions count.
git -C "$repo" checkout -q -b ren "$base"
mkdir -p "$repo/rules_dart/docs"
git -C "$repo" mv rules_dart/dart/defs.bzl rules_dart/docs/defs.txt
git -C "$repo" commit -q -m rename
expect "a rename out of a rule directory is relevant" 1 "rules_dart/dart/defs.bzl" "$repo" "$base" HEAD --module dart
git -C "$repo" checkout -q -

# Errors name what failed and exit 2.
expect "a bad revision exits 2" 2 "" "$repo" nonexistent "$base" --module dart
expect "a bad module exits 2" 2 "" "$repo" "$base" "$base" --module windows
expect "missing args exit 2" 2 "" "$repo" "$base"
expect "an unknown option exits 2" 2 "" "$repo" "$base" "$base" --frobnicate
got="$(cd "$repo" && MACOS_INERT_PATHS="$work/missing.txt" bash "$script" "$base" "$base" --module dart 2>&1)" && rc=0 || rc=$?
if [ "$rc" -eq 2 ] && grep -q "missing.txt" <<<"$got"; then ok; else bad "a missing rules file exits 2 naming it: rc=$rc $got"; fi
printf 'inert both\n' >"$work/badrules.txt"
got="$(cd "$repo" && MACOS_INERT_PATHS="$work/badrules.txt" bash "$script" "$base" "$base" --module dart 2>&1)" && rc=0 || rc=$?
if [ "$rc" -eq 2 ] && grep -q "bad inert line" <<<"$got"; then ok; else bad "a malformed rule exits 2: rc=$rc $got"; fi

# Every rule names a scope and shape the script knows (a typo would otherwise be silent).
if grep -vE '^(#|$)' "$rules" | awk '$1 == "inert" && ($2 ~ /^(both|dart|flutter)$/) && NF == 3 {next} $1 == "floor" && ($2 ~ /^(both|dart|flutter)$/) && ($4 == "dep" || $4 == "json") && NF == 4 {next} {print; bad = 1} END {exit bad}'; then ok; else bad "macos_inert_paths.txt has a malformed line (above)"; fi

# Evidence guard: no CI-plumbing name is mentioned by a file a macOS leg runs or reads: the Full workflows, the
# actions a leg uses, the dedupe step's scripts (macos_skip.sh, full_legs.sh, the classifier) and the shared
# helpers in .github/scripts. A name grep, not a Bazel query: it catches a leg that starts to call one of them
# by name, which is the way a script gets reached from a workflow. A hit means the file is not inert; take its
# line out of macos_inert_paths.txt.
top="$(git -C "$here" rev-parse --show-toplevel)"
# The plumbing: each file name, and the stem of each pattern entry (a pattern is checked by what it would match).
plumbing="ci_scope.sh ci_scope_test.sh ci_scope_fixtures ci_retry_on_fetch_failure_test.sh perf_gate_history_test.sh perf_gate_issue_test.sh workflow_permissions_test.py apple-hooks-on.patch flutter-perf-macos flutter-perf-linux with_resource_sampler.sh host_memory_report.sh"
# guard_hits <readers...>: the plumbing names those files mention, one "file: name" line each.
guard_hits() {
  local f name
  for f in "$@"; do
    for name in $plumbing; do
      if grep -qF -- "$name" "$f" 2>/dev/null; then echo "$f: $name"; fi
    done
  done
}
readers=("$top/.github/workflows/flutter-full.yaml" "$top/.github/workflows/dart-full.yaml"
  "$top/.github/workflows/macos_skip.sh" "$top/.github/workflows/full_legs.sh"
  "$top/.github/macos_relevance.sh" "$top/.github/macos_relevance_legs.sh")
while IFS= read -r f; do readers+=("$f"); done < <(find "$top/.github/scripts" "$top/rules_flutter/.github/actions" "$top/rules_dart/.github/actions" -type f 2>/dev/null | sort)
hits="$(guard_hits "${readers[@]}")"
if [ -z "$hits" ]; then ok; else bad "a file a macOS leg reads names a plumbing file, which is then not inert: $hits"; fi
# Mutations: the guard must see a plumbing name in each kind of reader (a guard that never fires proves nothing).
mutate() { # mutate <reader copy path> <name>: a copy of a real reader that also names <name>
  mkdir -p "$work/mut"
  cp "$1" "$work/mut/$(basename "$1")"
  printf '\n# %s\n' "$2" >>"$work/mut/$(basename "$1")"
  guard_hits "$work/mut/$(basename "$1")"
}
for case_ in "workflows/flutter-full.yaml flutter-perf-macos" "workflows/flutter-full.yaml ci_scope_fixtures" \
  "workflows/dart-full.yaml flutter-perf-linux" "workflows/macos_skip.sh perf_gate_issue_test.sh" \
  "workflows/full_legs.sh ci_scope.sh" "macos_relevance.sh workflow_permissions_test.py" "macos_relevance_legs.sh host_memory_report.sh"; do
  read -r f name <<<"$case_"
  if grep -qF "$name" <<<"$(mutate "$top/.github/$f" "$name")"; then ok; else bad "guard mutation: a reader $f naming $name is not caught"; fi
done
first_helper="$(find "$top/.github/scripts" -type f | sort | head -n 1)"
if [ -n "$first_helper" ] && grep -qF "with_resource_sampler.sh" <<<"$(mutate "$first_helper" with_resource_sampler.sh)"; then ok; else bad "guard mutation: a .github/scripts helper naming a plumbing file is not caught"; fi
action="$(find "$top/rules_flutter/.github/actions" -type f | sort | head -n 1)"
if [ -n "$action" ] && grep -qF "ci_scope.sh" <<<"$(mutate "$action" ci_scope.sh)"; then ok; else bad "guard mutation: a leg action naming a plumbing file is not caught"; fi

# --- the last 100 first-parent commits of main ---------------------------------------------------------
# <commit> <dart> <flutter>: exit codes of `macos_relevance.sh <commit>^1 <commit> --module <m>` (0 inert,
# 1 relevant), reviewed by hand when pinned. Floor commits, docs and non-core e2e commits are inert;
# anything under rules_dart/dart, rules_flutter/flutter, a core workspace or the Full workflows is relevant.
history=(
  "7be401ba 0 0"
  "775f2f88 0 1"
  "b90877eb 0 1"
  "53f72c40 1 1"
  "522811d3 0 1"
  "f71e0c00 0 1"
  "e3d31c0d 0 0"
  "c3af20dc 1 1"
  "238e4a3d 0 0"
  "ec6bcf42 0 0"
  "54e90085 1 1"
  "9330ed6e 0 0"
  "283e5ca5 1 1"
  "dc5f2892 1 1"
  "e82c860a 0 1"
  "239bebbd 0 0"
  "90119b3d 1 1"
  "66d51985 0 1"
  "d5556b14 0 0"
  "12a0411e 1 1"
  "12214049 0 0"
  "3562f23a 1 1"
  "bffc7d1b 1 1"
  "4e936c27 0 1"
  "ffdab1a6 0 1"
  "2102ca0a 1 1"
  "cf7bade3 0 1"
  "5a9a2344 0 1"
  "5ea44df6 0 1"
  "67695d26 0 1"
  "2d6692e8 0 0"
  "ddf6ca9e 0 0"
  "ac4a09b7 0 1"
  "ce26f6e3 0 1"
  "e83fd001 0 1"
  "5e859a90 0 1"
  "4f51cba2 0 0"
  "ff70f9ff 0 0"
  "5513fe63 0 0"
  "7ad80ff7 0 1"
  "fc9c9390 0 1"
  "34dc467c 0 1"
  "86849aa1 0 0"
  "9bcd0d48 0 0"
  "d23b4508 0 1"
  "9ab760c6 0 1"
  "f8d8893e 0 1"
  "01c38b13 0 1"
  "3af861b8 0 1"
  "2dcc9315 0 1"
  "9590c4e8 0 1"
  "2b5bd0ae 0 1"
  "c78532a4 0 1"
  "15e66b9d 0 1"
  "83d54ac7 0 0"
  "d7c87c9d 0 0"
  "24f1a101 0 0"
  "c51ddf09 0 0"
  "3d643c1e 1 1"
  "98fe63ee 1 1"
  "a1e2a740 1 1"
  "1e90a8e1 0 1"
  "1f6d36ad 1 1"
  "b098e503 1 1"
  "e48c2b6c 1 1"
  "16270fc5 0 1"
  "6da00832 1 1"
  "be4e99f5 1 1"
  "823d4062 1 1"
  "4ff316b4 1 1"
  "623b5387 1 1"
  "2fb6a6e8 1 1"
  "5e836143 1 1"
  "91c1229a 1 1"
  "3c137861 1 1"
  "a86f9c01 1 1"
  "50879fa4 1 1"
  "e1bcfbff 1 1"
  "5057a3f6 1 1"
  "8123ad3f 1 1"
  "6ef72e8f 1 1"
  "2f412882 1 1"
  "92f6762d 1 1"
  "e7163aab 1 1"
  "4026bf83 1 1"
  "2d10f786 1 1"
  "86bcac6f 1 1"
  "26098c9b 1 1"
  "f7ab49bd 1 1"
  "e0af7595 1 1"
  "efa6e99b 1 1"
  "91f6f453 1 1"
  "42bd1d92 1 1"
  "fb5c8924 1 1"
  "8b87d70b 1 1"
  "9b4ce0a9 1 1"
  "1abaa339 1 1"
  "a6bdb24e 1 1"
  "ddf5d5d3 1 1"
  "c31d4aec 1 1"
)
if [ "${MACOS_RELEVANCE_SKIP_HISTORY:-0}" = 1 ]; then
  echo "macos_relevance_test: history part skipped (MACOS_RELEVANCE_SKIP_HISTORY=1)"
else
  top="$(git -C "$here" rev-parse --show-toplevel)"
  for row in "${history[@]}"; do
    read -r c want_dart want_flutter <<<"$row"
    if ! git -C "$top" cat-file -e "$c^{commit}" 2>/dev/null || ! git -C "$top" rev-parse --verify -q "$c^1" >/dev/null; then
      bad "history: commit $c (or its parent) is missing: the clone is shallow; fetch full history or set MACOS_RELEVANCE_SKIP_HISTORY=1"
      continue
    fi
    for m in dart flutter; do
      rc=0
      (cd "$top" && bash "$script" "$c^1" "$c" --module "$m" >"$work/out" 2>/dev/null) || rc=$?
      want="$want_dart"
      [ "$m" = flutter ] && want="$want_flutter"
      if [ "$rc" -ne "$want" ]; then bad "history: $c $m exit $rc, pinned $want"; else ok; fi
      # Independent oracle: a change to the module's own rules or to what its legs load is never inert.
      paths="$(git -C "$top" diff --name-only --no-renames "$c^1" "$c")"
      must=0
      if [ "$m" = dart ] && grep -qE '^(rules_dart/(dart|third_party)/|\.github/workflows/dart-full\.yaml$)' <<<"$paths"; then must=1; fi
      if [ "$m" = flutter ] && grep -qE '^(rules_flutter/flutter/(private|settings)/|rules_dart/dart/|\.github/workflows/flutter-full\.yaml$)' <<<"$paths"; then must=1; fi
      if [ "$must" = 1 ] && [ "$rc" -ne 1 ]; then bad "history: $c touches a $m leg input but is $rc (not relevant)"; fi
    done
  done
fi

echo "macos_relevance_test: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
