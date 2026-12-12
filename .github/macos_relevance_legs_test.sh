#!/usr/bin/env bash
# Tests macos_relevance_legs.sh: synthetic repositories for each rule, the shipped leg file checked
# against the legs of flutter-full.yaml, then the last 100 first-parent commits of main (how many
# legs each would run, and an independent oracle for the shared-code rule). Offline, seconds.
# The history part needs a clone with that history (a shallow checkout fails it by name);
# MACOS_RELEVANCE_SKIP_HISTORY=1 leaves it out.
set -o errexit -o nounset -o pipefail
# A commit hook run from a linked worktree passes these on; with them the fixtures below would be
# written into the real repository (its config and index), not into the temporary one.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR GIT_PREFIX

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/macos_relevance_legs.sh"
workflow="$here/workflows/flutter-full.yaml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
PASS=0
FAILS=0
ok() { PASS=$((PASS + 1)); }
bad() {
  FAILS=$((FAILS + 1))
  echo "FAIL $*"
}

# The six core legs, as the workflow names them.
all5=ios_pods,hello_world,ios_path_plugin,plugin_example,toolchains

# expect <name> <want rc> <want legs, space separated> <git dir> <args...>
expect() {
  local name="$1" want="$2" legs="$3" dir="$4" rc=0 got
  shift 4
  (cd "$dir" && bash "$script" "$@" >"$work/out" 2>"$work/err") || rc=$?
  got="$(tr '\n' ' ' <"$work/out" | sed 's/ $//')"
  if [ "$rc" -ne "$want" ]; then
    bad "$name: exit $rc, want $want ($got / $(cat "$work/err"))"
  elif [ "$got" != "$legs" ]; then
    bad "$name: legs '$got', want '$legs'"
  else ok; fi
}

repo="$work/repo"
git init -q "$repo"
git -C "$repo" config user.email t@example.invalid
git -C "$repo" config user.name t
commit_files() { # commit_files <message> <path=content>...: sets $C
  local msg="$1" spec
  shift
  for spec in "$@"; do
    mkdir -p "$repo/$(dirname "${spec%%=*}")"
    printf '%s\n' "${spec#*=}" >"$repo/${spec%%=*}"
  done
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "$msg"
  C="$(git -C "$repo" rev-parse HEAD)"
}
# diff_legs <name> <want legs> <path=content>...: one commit on top of base, then the helper.
diff_legs() {
  local name="$1" want="$2" b
  shift 2
  b="$(git -C "$repo" rev-parse HEAD)"
  commit_files "$name" "$@"
  expect "$name" 0 "$want" "$repo" "$b" "$C" --legs "$all5"
}

commit_files base README.md=a
diff_legs ios_pods_own_tree "ios_pods" rules_flutter/e2e/ios_pods/BUILD.bazel=1
diff_legs hello_world_own_tree "hello_world" rules_flutter/e2e/hello_world/lib/main.dart=1
diff_legs ios_path_plugin_own_tree "ios_path_plugin" rules_flutter/e2e/ios_path_plugin/pubspec.yaml=1
diff_legs plugin_example_own_tree "plugin_example" rules_flutter/e2e/plugin_example/BUILD.bazel=1
diff_legs ios_plugin_matrix_is_plugin_example "plugin_example" rules_flutter/e2e/ios_plugin_matrix/BUILD.bazel=1
for w in smoke other_line oldest_line min_versions pub_scc apple_pin; do
  diff_legs "${w}_is_toolchains" "toolchains" "rules_flutter/e2e/$w/BUILD.bazel=1"
done
diff_legs apple_pin_tool "ios_pods ios_path_plugin toolchains" rules_flutter/tools/apple_pin/pin.rb=1
diff_legs two_workspaces "hello_world plugin_example" rules_flutter/e2e/hello_world/a=1 rules_flutter/e2e/plugin_example/a=1
# Shared code, the runner, the workflow, the root files and unknown paths run every leg.
diff_legs flutter_rules_run_all "$(tr ',' ' ' <<<"$all5")" rules_flutter/flutter/private/flutter_ios_application.bzl=1
diff_legs dart_rules_run_all "$(tr ',' ' ' <<<"$all5")" rules_dart/dart/defs.bzl=1
diff_legs android_model_runs_all "$(tr ',' ' ' <<<"$all5")" rules_flutter/flutter/private/android_model/a.bzl=1
diff_legs e2e_runner_runs_all "$(tr ',' ' ' <<<"$all5")" rules_flutter/tools/e2e_runner/x.dart=1
diff_legs shared_e2e_helper_runs_all "$(tr ',' ' ' <<<"$all5")" rules_flutter/e2e/_compare/x.dart=1
diff_legs workflow_runs_all "$(tr ',' ' ' <<<"$all5")" .github/workflows/flutter-full.yaml=1
diff_legs unknown_path_runs_all "$(tr ',' ' ' <<<"$all5")" newdir/file.txt=1
diff_legs root_module_runs_all "$(tr ',' ' ' <<<"$all5")" rules_flutter/MODULE.bazel=1
diff_legs leg_paths_file_runs_all "$(tr ',' ' ' <<<"$all5")" .github/macos_relevance_legs.txt=1
# An own path next to shared code: the shared code wins (the union).
diff_legs own_plus_shared_runs_all "$(tr ',' ' ' <<<"$all5")" rules_flutter/e2e/hello_world/a=2 rules_dart/dart/defs.bzl=2
# Inert paths never reach the legs: docs, other e2e workspaces, the other module, an empty diff.
diff_legs docs_run_none "" rules_flutter/docs/a.txt=1 README.md=b
diff_legs non_core_workspace_runs_none "" rules_flutter/e2e/ffi_example/BUILD.bazel=1
diff_legs inert_next_to_own_is_just_own "hello_world" rules_flutter/e2e/hello_world/a=3 README.md=c
expect empty_diff 0 "" "$repo" HEAD HEAD --legs "$all5"
# --legs narrows the ids judged: a path owned by a leg not asked about selects nothing.
b="$(git -C "$repo" rev-parse HEAD)"
commit_files subset rules_flutter/e2e/hello_world/a=4
expect subset_of_legs 0 "" "$repo" "$b" "$C" --legs ios_pods,ios_path_plugin --known "$all5"
expect subset_without_known_refused 2 "" "$repo" "$b" "$C" --legs ios_pods,ios_path_plugin
b2="$C"
commit_files order rules_flutter/e2e/ios_pods/a=5 rules_flutter/e2e/ios_path_plugin/a=5
expect legs_keep_order 0 "ios_path_plugin ios_pods" "$repo" "$b2" "$C" --legs ios_path_plugin,ios_pods --known "$all5"
# Errors are named, never a silent answer.
expect no_legs_flag 2 "" "$repo" "$b" "$C"
expect unknown_option 2 "" "$repo" "$b" "$C" --nope
expect one_commit 2 "" "$repo" "$b" --legs "$all5"
expect bad_commit 2 "" "$repo" nope "$C" --legs "$all5"

# A leg file that names a leg the caller does not judge is refused.
printf 'own rules_flutter/e2e/hello_world/* ghost_leg\n' >"$work/ghost.txt"
got="$(cd "$repo" && MACOS_LEG_PATHS_FILE="$work/ghost.txt" bash "$script" "$b" "$C" --legs "$all5" 2>&1)" && bad "ghost leg accepted" || { grep -q "ghost_leg" <<<"$got" && ok || bad "ghost leg: $got"; }
printf 'own onlypattern\n' >"$work/short.txt"
got="$(cd "$repo" && MACOS_LEG_PATHS_FILE="$work/short.txt" bash "$script" "$b" "$C" --legs "$all5" 2>&1)" && bad "short line accepted" || { grep -q "bad own line" <<<"$got" && ok || bad "short line: $got"; }

# The shipped file: every leg of the workflow's core tier is a known id, each id is unique, and every
# owner in macos_relevance_legs.txt is one of them.
ids="$(grep -o '"tier":"core","id":"[a-z_]*"' "$workflow" | sed 's/.*"id":"//; s/"//' | tr '\n' ',' | sed 's/,$//')"
if [ "$ids" != "$all5" ]; then
  bad "the core legs of $workflow are '$ids', the test expects '$all5'"
else ok; fi
if [ "$(tr ',' '\n' <<<"$ids" | sort | uniq -d | wc -l)" -ne 0 ]; then bad "duplicate leg id in $workflow"; else ok; fi
expect shipped_file_loads 0 "" "$repo" HEAD HEAD --legs "$ids"

# History: the last 100 first-parent commits of main.
if [ "${MACOS_RELEVANCE_SKIP_HISTORY:-0}" = 1 ]; then
  echo "macos_relevance_legs_test: history part skipped (MACOS_RELEVANCE_SKIP_HISTORY=1)"
else
  top="$(cd "$here" && git rev-parse --show-toplevel)"
  if [ "$(git -C "$top" rev-parse --is-shallow-repository)" = true ]; then
    bad "history: the clone is shallow; fetch full history or set MACOS_RELEVANCE_SKIP_HISTORY=1"
  else
    declare -A hist=()
    total=0
    while read -r c; do
      p="$(git -C "$top" rev-parse --verify --quiet "$c^" || true)"
      [ -n "$p" ] || continue
      got="$(cd "$top" && bash "$script" "$p" "$c" --legs "$all5")" || { bad "history: $c: helper failed"; continue; }
      n="$(grep -c . <<<"$got" || true)"
      hist[$n]=$(( ${hist[$n]:-0} + 1 ))
      total=$((total + 1))
      # Oracle: a commit that changes shared code (not Markdown, not the floor table) runs all five.
      shared="$(git -C "$top" diff --name-only --no-renames "$p" "$c" | grep -E '^(rules_flutter/flutter/|rules_dart/dart/)' | grep -vE '\.md$|dependency_floors\.json$' || true)"
      if [ -n "$shared" ] && [ "$n" -ne 5 ]; then
        bad "history: $c changes shared code ($(head -n 1 <<<"$shared")) but selects $n legs"
      else ok; fi
      # A commit that touches no path under rules_flutter or rules_dart/dart cannot select a leg
      # except through the workflow, the scripts or an unknown path; the classifier gates that.
    done < <(git -C "$top" rev-list --first-parent --max-count=100 HEAD)
    printf 'macos_relevance_legs_test: legs run per commit over the last %s first-parent commits:' "$total"
    for n in 0 1 2 3 4 5 6; do printf ' %s:%s' "$n" "${hist[$n]:-0}"; done
    echo
  fi
fi

echo "macos_relevance_legs_test: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
