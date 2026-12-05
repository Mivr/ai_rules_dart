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
  # data/runs.X.next replaces runs.X after one listing: a run list that changes between polls.
  if [ -f "$f.next" ]; then mv "$f.next" "$f"; fi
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
c7="$(commit_at README.md h)"                       # inert
c8="$(commit_at README.md i)"                       # inert
c9="$(commit_at README.md j)"                       # inert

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
# in_flight <sha> <run id> <macOS conclusion or null>: a push run on main of <sha> that has not completed.
in_flight() {
  printf '[{"databaseId": %s, "headBranch": "main", "status": "in_progress"}]\n' "$2" >"$work/data/runs.$1"
  printf '{"jobs": [{"name": "dedupe", "conclusion": "success"}, {"name": "test-macos (shard 1)", "conclusion": %s}]}\n' "$3" >"$work/data/jobs.$2"
}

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

# Every push has its own Full run, so the nearest ancestor's run may still be running: the push
# waits for it (per-sha concurrency groups, no cancellation) and then judges it as usual.
reset
in_flight "$c8" 61 '"success"'
printf '[{"databaseId": 61, "headBranch": "main", "status": "completed"}]\n' >"$work/data/runs.$c8.next"
case_ inflight_ancestor_is_awaited_then_proves true "$c8" "waiting for the in-flight push run" "$c9" push MACOS_SKIP_POLL_SECONDS=0
# The wait is bounded: a run that never finishes runs macOS.
reset
in_flight "$c8" 62 null
case_ inflight_ancestor_timeout_runs_macos false "" "did not finish within 0 minutes" "$c9" push MACOS_SKIP_POLL_SECONDS=0 MACOS_SKIP_WAIT_MINUTES=0
# An in-flight run whose macOS job is already skipped can never be a proof: no wait, the walk goes on.
reset
passing "$c7" 63
in_flight "$c8" 64 '"skipped"'
case_ inflight_skipped_ancestor_is_not_awaited true "$c7" "proof-of: $c7" "$c9" push MACOS_SKIP_WAIT_MINUTES=0
# A relevant diff never waits (the walk stops at the first relevant diff before it looks at runs).
reset
in_flight "$c5" 65 null
case_ relevant_diff_does_not_wait false "" "is relevant" "$c6" push MACOS_SKIP_WAIT_MINUTES=0
# A failing run listing while awaiting runs macOS.
reset
in_flight "$c8" 66 null
: >"$work/data/fail"
case_ inflight_listing_failure_runs_macos false "" "failed" "$c9" push
rm -f "$work/data/fail"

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

# Flutter Full, per leg (MACOS_LEGS_JSON): each core leg is judged on its own, by the repository's
# own macos_relevance_legs.sh and macos_relevance_legs.txt (which workspace feeds which leg).
legs_json='[{"id":"ios_pods_signed","job":"macOS core (ios pods signed)"},{"id":"ios_pods_static","job":"macOS core (ios pods static)"},{"id":"hello_world","job":"macOS core (hello world)"},{"id":"ios_path_plugin","job":"macOS core (ios path plugin)"},{"id":"plugin_example","job":"macOS core (plugin example)"},{"id":"toolchains","job":"macOS core (toolchains)"}]'
all_legs="ios_pods_signed ios_pods_static hello_world ios_path_plugin plugin_example toolchains"
legs_helper="$(cd "$here/.." && pwd)/macos_relevance_legs.sh"
jobs_of() { # jobs_of <conclusion> <leg job label>...: the jobs array of a run (plus the plan job)
  local c="$1" j out='{"name": "macOS plan (legs)", "conclusion": "success"}'
  shift
  for j in "$@"; do out="$out, {\"name\": \"macOS core ($j)\", \"conclusion\": \"$c\"}"; done
  echo "[$out]"
}
every_job="$(jobs_of success 'ios pods signed' 'ios pods static' 'hello world' 'ios path plugin' 'plugin example' toolchains)"
sorted() { tr ' ' '\n' <<<"$1" | sort | tr '\n' ' ' | sed 's/ $//'; }
# perleg <name> <want skip> <want run-legs> <want proof-of shas, space separated or ""> <want summary text> <sha> <event> [VAR=value...]
perleg() {
  local name="$1" want_skip="$2" want_run="$3" want_proofs="$4" text="$5" sha="$6" event="$7" out="$work/out" sum="$work/sum" rc=0 got
  shift 7
  : >"$out"
  : >"$sum"
  (cd "${CASE_DIR:-$repo}" && env MODULE=flutter WORKFLOW=flutter-full.yaml MACOS_JOBS="macOS core (" EVENT="$event" SHA="$sha" REPO=o/r \
    MACOS_SKIP_RELEVANCE="$relevance" MACOS_LEGS_JSON="$legs_json" MACOS_LEG_PATHS="$legs_helper" \
    GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$sum" "$@" bash "$script" >"$work/log" 2>&1) || rc=$?
  got="$({ grep '^proof-of=' "$out" || true; } | sed 's/^proof-of=//' | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//')"
  want_proofs="$(tr ' ' '\n' <<<"$want_proofs" | sort | tr '\n' ' ' | sed 's/ $//')"
  if [ "$rc" -ne 0 ]; then bad "$name: exit $rc: $(cat "$work/log")"
  elif ! grep -qx "skip=$want_skip" "$out"; then bad "$name: want skip=$want_skip, got $(tr '\n' ' ' <"$out") / $(cat "$sum")"
  elif [ "$(sorted "$(grep '^run-legs=' "$out" | sed 's/^run-legs=//')")" != "$(sorted "$want_run")" ]; then bad "$name: want run-legs='$want_run', got $(tr '\n' ' ' <"$out") / $(cat "$sum")"
  elif [ "$got" != "$want_proofs" ]; then bad "$name: want proof-of '$want_proofs', got '$got'"
  elif ! grep -qF -- "$text" "$sum"; then bad "$name: summary lacks '$text': $(cat "$sum")"
  else ok; fi
}
# A history of its own: p0 shared code, p1 hello_world's workspace, p2 inert, p3 ios_pods' workspace,
# p4 shared code again, p5 inert.
p0="$(commit_at rules_flutter/flutter/defs2.bzl 1)"
p1="$(commit_at rules_flutter/e2e/hello_world/a.txt 2)"
p2="$(commit_at README.md p2)"
p3="$(commit_at rules_flutter/e2e/ios_pods/a.txt 4)"
p4="$(commit_at rules_dart/dart/defs3.bzl 5)"
p5="$(commit_at README.md p5)"
# Only the touched leg runs; the other five rest on p0, where they really passed.
reset
passing_flutter "$p0" 31 "$every_job"
perleg leg_only_touched_leg_runs false "hello_world" "$p0" "macOS leg ios_pods_signed skipped, proof-of: $p0" "$p1" push
# Two workspaces since the proof: p1 (hello_world) and p3 (ios_pods, both its legs) run three legs.
reset
passing_flutter "$p0" 31 "$every_job"
perleg leg_three_legs_run false "ios_pods_signed ios_pods_static hello_world" "$p0" "macOS runs: ios_pods_signed ios_pods_static hello_world" "$p3" push MACOS_SKIP_ANCESTORS=10
# The hello_world edit at p1 is behind p2's head too: hello_world runs, the rest rest on p0.
reset
passing_flutter "$p0" 31 "$every_job"
perleg leg_walk_continues_past_inert_commit false "hello_world" "$p0" "macOS leg toolchains skipped" "$p2" push
# Per-leg mode waits for an in-flight ancestor run too: p0's run is still running at the first look.
reset
printf '[{"databaseId": 31, "headBranch": "main", "status": "in_progress"}]\n' >"$work/data/runs.$p0"
printf '[{"databaseId": 31, "headBranch": "main", "status": "completed"}]\n' >"$work/data/runs.$p0.next"
printf '{"jobs": %s}\n' "$every_job" >"$work/data/jobs.31"
perleg leg_inflight_ancestor_is_awaited false "hello_world" "$p0" "waiting for the in-flight push run" "$p2" push MACOS_SKIP_POLL_SECONDS=0
# A partial run at p1 (only hello_world ran) proves hello_world there and nothing else: the other
# legs' proof stays p0, so the skipped legs are not read from a run that never ran them.
reset
passing_flutter "$p0" 31 "$every_job"
passing_flutter "$p1" 32 "$(jobs_of success 'hello world')"
perleg leg_partial_run_proves_only_its_legs true "" "$p0 $p1" "macOS skipped: every leg rests on a proof" "$p2" push
# A leg whose job failed at the only proof runs, with nothing older to rest on.
reset
passing_flutter "$p0" 31 "$(jobs_of success 'ios pods signed' 'ios pods static' 'hello world' 'ios path plugin' toolchains)"
perleg leg_missing_job_is_no_proof false "hello_world plugin_example" "$p0" "macOS runs: hello_world plugin_example" "$p1" push
reset
passing_flutter "$p0" 31 "$(jobs_of failure 'ios pods signed' 'ios pods static' 'hello world' 'ios path plugin' 'plugin example' toolchains)"
perleg leg_failed_jobs_are_no_proof false "$all_legs" "" "macOS runs: " "$p2" push
# A skipped job is no proof either.
reset
passing_flutter "$p0" 31 "$(jobs_of skipped 'ios pods signed' 'ios pods static' 'hello world' 'ios path plugin' 'plugin example' toolchains)"
perleg leg_skipped_jobs_are_no_proof false "$all_legs" "" "macOS runs: " "$p1" push
# Shared code in the diff runs every leg and names no proof.
reset
passing_flutter "$p3" 33 "$every_job"
perleg leg_shared_code_runs_all false "$all_legs" "" "macOS runs: $all_legs" "$p4" push
# An inert head after a proof: every leg skips (the old whole-matrix result).
reset
passing_flutter "$p4" 34 "$every_job"
perleg leg_inert_head_skips_all true "" "$p4" "macOS skipped: every leg rests on a proof" "$p5" push
# The walk is bounded.
reset
passing_flutter "$p0" 35 "$every_job"
perleg leg_walk_limit false "$all_legs" "" "no ancestor within 1 commits" "$p5" push MACOS_SKIP_ANCESTORS=1
# The nightly: a leg is skipped only behind a push run on the same commit that passed that leg.
reset
passing_flutter "$p1" 36 "$(jobs_of success 'hello world' 'ios pods signed')"
perleg leg_nightly_runs_the_legs_no_push_passed false "ios_pods_static ios_path_plugin plugin_example toolchains" "" "macOS leg hello_world skipped: a push run on $p1" "$p1" schedule
reset
passing_flutter "$p1" 37 "$every_job"
perleg leg_nightly_skips_when_all_passed true "" "" "macOS leg toolchains skipped: a push run" "$p1" schedule
reset
passing_flutter "$p1" 38 "$legs_none"
perleg leg_nightly_after_empty_matrix_runs_all false "$all_legs" "" "macOS legs without a push pass" "$p1" schedule
# Dispatches run every leg.
perleg leg_dispatch_runs_all false "$all_legs" "" "a workflow_dispatch run always runs it" "$p1" workflow_dispatch
# Doubt runs every leg: a failing API, a missing classifier, a missing per-leg classifier, a shallow checkout.
reset
passing_flutter "$p0" 31 "$every_job"
: >"$work/data/fail"
perleg leg_api_failure_runs_all false "$all_legs" "" "failed" "$p2" push
rm -f "$work/data/fail"
perleg leg_missing_leg_classifier_runs_all false "$all_legs" "" "does not exist" "$p2" push MACOS_LEG_PATHS="$work/nope.sh"
perleg leg_missing_classifier_runs_all false "$all_legs" "" "does not exist" "$p2" push MACOS_SKIP_RELEVANCE="$work/nope.sh"
printf '#!/usr/bin/env bash\necho boom >&2\nexit 2\n' >"$work/broken_legs.sh"
perleg leg_classifier_error_runs_all false "$all_legs" "" "failed (exit 2): boom" "$p2" push MACOS_LEG_PATHS="$work/broken_legs.sh"
git clone -q --depth 1 "file://$repo" "$work/shallow_legs"
CASE_DIR="$work/shallow_legs" perleg leg_shallow_checkout_runs_all false "$all_legs" "" "checkout is shallow" "$p5" push
# The leg list is checked: not JSON, or empty.
for bad_json in 'nope' '[]'; do
  rc=0
  (cd "$repo" && env MODULE=flutter WORKFLOW=flutter-full.yaml MACOS_JOBS=x EVENT=push SHA="$p5" REPO=o/r MACOS_LEGS_JSON="$bad_json" \
    bash "$script" >"$work/log" 2>&1) || rc=$?
  if [ "$rc" -eq 2 ] && grep -q "MACOS_LEGS_JSON" "$work/log"; then ok; else bad "bad MACOS_LEGS_JSON '$bad_json': exit $rc: $(cat "$work/log")"; fi
done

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
