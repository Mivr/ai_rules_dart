#!/usr/bin/env bash
# Tests macos_skip.sh (the `dedupe` job of the Full workflows) against a fake `gh` on PATH and a
# real git repository, with the repository's own classifier. Offline, seconds.
set -o errexit -o nounset -o pipefail
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/macos_skip.sh"
relevance="$(cd "$here/.." && pwd)/macos_relevance.sh"
work="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$work"' EXIT
PASS=0
FAILS=0
ok() { PASS=$((PASS + 1)); }
bad() {
  FAILS=$((FAILS + 1))
  echo "FAIL $*"
}

export HOME="$work/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$work/gitconfig"
mkdir -p "$HOME" "$work/bin" "$work/data"
: >"$GIT_CONFIG_GLOBAL"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

# Fake gh. `run list --commit X` applies the --jq filter to data/runs.X (default []); `run view
# ID` prints data/jobs.ID (exit 1 when absent); data/fail makes every call fail.
cat >"$work/bin/gh" <<'FAKE'
#!/usr/bin/env bash
set -o errexit -o nounset -o pipefail
d="$FAKE_DATA"
[ ! -f "$d/fail" ] || { echo "gh: boom" >&2; exit 1; }
echo "$*" >>"$d/calls"
commit="" jq_expr="" id=""
[ "$1 $2" = "run list" ] || [ "$1 $2" = "run view" ] || { echo "fake gh: $*" >&2; exit 2; }
verb="$2"
shift 2
[ "$verb" = view ] && { id="$1"; shift; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --commit) commit="$2"; shift 2 ;;
    --jq) jq_expr="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [ "$verb" = view ]; then cat "$d/jobs.$id"; else
  f="$d/runs.$commit"
  [ -f "$f" ] || f="$d/empty"
  jq -r "$jq_expr" "$f"
fi
FAKE
chmod +x "$work/bin/gh"
echo '[]' >"$work/data/empty"
export PATH="$work/bin:$PATH" FAKE_DATA="$work/data"

repo="$work/repo"
git init -q "$repo"
git -C "$repo" config user.email t@example.invalid
git -C "$repo" config user.name t
commit_at() { # commit_at <path> <content>: prints the sha
  mkdir -p "$repo/$(dirname "$1")"
  printf '%s\n' "$2" >"$repo/$1"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "$1"
  git -C "$repo" rev-parse HEAD
}
# passing <sha> <run id> [macOS conclusion]: a push run on main of <sha> with a test-macos job.
passing() {
  printf '[{"databaseId": %s, "headBranch": "main"}]\n' "$2" >"$work/data/runs.$1"
  printf '{"jobs": [{"name": "dedupe", "conclusion": "success"}, {"name": "test-macos (shard 1)", "conclusion": "%s"}]}\n' "${3:-success}" >"$work/data/jobs.$2"
}

c0="$(commit_at rules_dart/dart/defs.bzl a)"      # relevant
c1="$(commit_at README.md b)"                       # inert
c2="$(commit_at rules_flutter/docs/x.txt c)"        # inert for dart
c3="$(commit_at rules_dart/dart/private/x.bzl d)"   # relevant
c4="$(commit_at README.md e)"                       # inert
c5="$(commit_at docs/readme.md f)"                  # inert
c6="$(commit_at some/unknown/path.txt g)"           # unknown: relevant (default deny)

# case_ <name> <want skip> <want proof-of or ""> <want summary text> <sha> <event> [VAR=value...]
case_() {
  local name="$1" skip="$2" proof="$3" text="$4" sha="$5" event="$6" out="$work/out" sum="$work/sum" rc=0
  shift 6
  : >"$out"
  : >"$sum"
  (cd "${CASE_DIR:-$repo}" && env MODULE=dart WORKFLOW=dart-full.yaml MACOS_JOBS=test-macos EVENT="$event" SHA="$sha" REPO=o/r \
    MACOS_SKIP_RELEVANCE="$relevance" GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$sum" "$@" bash "$script" >"$work/log" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    bad "$name: exit $rc: $(cat "$work/log")"
  elif ! grep -qx "skip=$skip" "$out"; then
    bad "$name: want skip=$skip, got $(tr '\n' ' ' <"$out") / $(cat "$sum")"
  elif [ -n "$proof" ] && ! grep -qx "proof-of=$proof" "$out"; then
    bad "$name: no proof-of=$proof in output"
  elif [ -n "$proof" ] && ! grep -qF "proof-of: $proof" "$sum"; then
    bad "$name: summary lacks 'proof-of: $proof': $(cat "$sum")"
  elif [ -z "$proof" ] && grep -q '^proof-of=' "$out"; then
    bad "$name: unexpected proof-of in output"
  elif ! grep -qF -- "$text" "$sum"; then
    bad "$name: summary lacks '$text': $(cat "$sum")"
  else ok; fi
}
reset() { rm -f "$work"/data/runs.* "$work"/data/jobs.* "$work/data/fail"; }

# A push on a commit whose only change since the proven one is inert: macOS skipped, S0 named.
reset
passing "$c1" 11
case_ inert_push_skips_macos true "$c1" "macOS skipped" "$c2" push
# Several inert commits back (the walk passes ancestors with no run).
reset
passing "$c3" 12
case_ proof_two_commits_back true "$c3" "macOS skipped" "$c5" push
# A relevant commit (rules_dart/dart/private) between the proof and the head: macOS runs.
reset
passing "$c2" 13
case_ relevant_diff_runs_macos false "" "macOS runs: the diff from" "$c4" push
# An unknown path is relevant (default deny).
reset
passing "$c5" 14
case_ unknown_path_runs_macos false "" "is relevant" "$c6" push
# A proof run whose macOS job was skipped or failed is no proof of macOS.
reset
passing "$c4" 15 skipped
case_ skipped_macos_run_is_no_proof false "" "macOS runs" "$c5" push
reset
passing "$c4" 16 failure
case_ failed_macos_run_is_no_proof false "" "macOS runs" "$c5" push
# The walk is bounded.
reset
passing "$c0" 17
case_ walk_limit_runs_macos false "" "no ancestor within 1 commits" "$c4" push MACOS_SKIP_ANCESTORS=1
# No proof within a short walk.
reset
case_ no_proof_runs_macos false "" "no ancestor within 1 commits" "$c2" push MACOS_SKIP_ANCESTORS=1

# Nightly, dispatch and workflow_call: dispatches never skip; the nightly skips only behind a push
# run whose macOS job passed.
reset
passing "$c5" 18
case_ dispatch_never_skips false "" "a workflow_dispatch run always runs it" "$c5" workflow_dispatch
case_ nightly_after_real_push_pass_skips true "" "push run 18 on" "$c5" schedule
reset
passing "$c5" 19 skipped
case_ nightly_after_skipped_push_runs_macos false "" "no push run on" "$c5" schedule
reset
case_ nightly_without_push_run_runs_macos false "" "no push run on" "$c5" schedule

# Flutter Full: the same script with --module flutter and the matrix legs named `macOS core (...)`.
# A run whose matrix was empty (an inert push) has only the plan job and is no proof.
flutter() { # flutter <case_ args...>: run one case as the flutter workflow
  case_ "$@" MODULE=flutter WORKFLOW=flutter-full.yaml MACOS_JOBS="macOS core ("
}
passing_flutter() { # passing_flutter <sha> <run id> <jobs json array>
  printf '[{"databaseId": %s, "headBranch": "main"}]\n' "$2" >"$work/data/runs.$1"
  printf '{"jobs": %s}\n' "$3" >"$work/data/jobs.$2"
}
legs_ok='[{"name": "macOS plan (legs)", "conclusion": "success"}, {"name": "macOS core (hello_world)", "conclusion": "success"}, {"name": "macOS core (toolchains)", "conclusion": "success"}]'
legs_bad='[{"name": "macOS plan (legs)", "conclusion": "success"}, {"name": "macOS core (hello_world)", "conclusion": "success"}, {"name": "macOS core (toolchains)", "conclusion": "failure"}]'
legs_none='[{"name": "macOS plan (legs)", "conclusion": "success"}, {"name": "Conclusion", "conclusion": "success"}]'
reset
passing_flutter "$c1" 21 "$legs_ok"
flutter inert_push_skips_flutter_legs true "$c1" "proof-of: $c1" "$c2" push
reset
passing_flutter "$c1" 22 "$legs_bad"
flutter flutter_leg_failed_is_no_proof false "" "macOS runs" "$c2" push
reset
passing_flutter "$c1" 23 "$legs_none"
flutter empty_matrix_run_is_no_proof false "" "macOS runs" "$c2" push
# The nightly never rests on a push run that skipped its legs, and runs them behind none.
flutter flutter_nightly_after_empty_matrix_runs_legs false "" "no push run on" "$c1" schedule
reset
passing_flutter "$c5" 24 "$legs_ok"
flutter flutter_nightly_after_real_push_skips true "" "push run 24 on" "$c5" schedule
# A relevant Flutter path between proof and head runs the legs.
reset
passing_flutter "$c5" 25 "$legs_ok"
c7="$(commit_at rules_flutter/flutter/defs.bzl h)"
flutter flutter_relevant_path_runs_legs false "" "is relevant" "$c7" push

# Errors never skip: a failing API, a missing classifier, a shallow checkout.
reset
passing "$c1" 20
: >"$work/data/fail"
case_ api_failure_runs_macos false "" "failed" "$c2" push
rm -f "$work/data/fail"
case_ missing_classifier_runs_macos false "" "does not exist" "$c2" push MACOS_SKIP_RELEVANCE="$work/nope.sh"
git clone -q --depth 1 "file://$repo" "$work/shallow"
CASE_DIR="$work/shallow" case_ shallow_checkout_runs_macos false "" "checkout is shallow" "$c6" push

echo "macos_skip_test: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
