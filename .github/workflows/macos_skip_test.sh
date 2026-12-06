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

# Flutter Full, per leg (MACOS_LEGS_JSON): each core leg is judged on its own, by the repository's
# own macos_relevance_legs.sh and macos_relevance_legs.txt (which workspace feeds which leg).
legs_json='[{"id":"ios_pods","job":"macOS core (ios pods)"},{"id":"hello_world","job":"macOS core (hello world)"},{"id":"ios_path_plugin","job":"macOS core (ios path plugin)"},{"id":"plugin_example","job":"macOS core (plugin example)"},{"id":"toolchains","job":"macOS core (toolchains)"}]'
all_legs="ios_pods hello_world ios_path_plugin plugin_example toolchains"
legs_helper="$(cd "$here/.." && pwd)/macos_relevance_legs.sh"
jobs_of() { # jobs_of <conclusion> <leg job label>...: the jobs array of a run (plus the plan job)
  local c="$1" j out='{"name": "macOS plan (legs)", "conclusion": "success"}'
  shift
  for j in "$@"; do out="$out, {\"name\": \"macOS core ($j)\", \"conclusion\": \"$c\"}"; done
  echo "[$out]"
}
every_job="$(jobs_of success 'ios pods' 'hello world' 'ios path plugin' 'plugin example' toolchains)"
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
perleg leg_only_touched_leg_runs false "hello_world" "$p0" "macOS leg ios_pods skipped, proof-of: $p0" "$p1" push
# Two workspaces since the proof: p1 (hello_world) and p3 (ios_pods) run two legs.
reset
passing_flutter "$p0" 31 "$every_job"
perleg leg_two_legs_run false "ios_pods hello_world" "$p0" "macOS runs: ios_pods hello_world" "$p3" push MACOS_SKIP_ANCESTORS=10
# The hello_world edit at p1 is behind p2's head too: hello_world runs, the rest rest on p0.
reset
passing_flutter "$p0" 31 "$every_job"
perleg leg_walk_continues_past_inert_commit false "hello_world" "$p0" "macOS leg toolchains skipped" "$p2" push
# A partial run at p1 (only hello_world ran) proves hello_world there and nothing else: the other
# legs' proof stays p0, so the skipped legs are not read from a run that never ran them.
reset
passing_flutter "$p0" 31 "$every_job"
passing_flutter "$p1" 32 "$(jobs_of success 'hello world')"
perleg leg_partial_run_proves_only_its_legs true "" "$p0 $p1" "macOS skipped: every leg rests on a proof" "$p2" push
# A leg whose job failed at the only proof runs, with nothing older to rest on.
reset
passing_flutter "$p0" 31 "$(jobs_of success 'ios pods' 'hello world' 'ios path plugin' toolchains)"
perleg leg_missing_job_is_no_proof false "hello_world plugin_example" "$p0" "macOS runs: hello_world plugin_example" "$p1" push
reset
passing_flutter "$p0" 31 "$(jobs_of failure 'ios pods' 'hello world' 'ios path plugin' 'plugin example' toolchains)"
perleg leg_failed_jobs_are_no_proof false "$all_legs" "" "macOS runs: " "$p2" push
# A skipped job is no proof either.
reset
passing_flutter "$p0" 31 "$(jobs_of skipped 'ios pods' 'hello world' 'ios path plugin' 'plugin example' toolchains)"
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
passing_flutter "$p1" 36 "$(jobs_of success 'hello world' 'ios pods')"
perleg leg_nightly_runs_the_legs_no_push_passed false "ios_path_plugin plugin_example toolchains" "" "macOS leg hello_world skipped: a push run on $p1" "$p1" schedule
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

# CI plumbing (CI-MAC cut 2): files no leg reads are inert, so a push whose only diff since the proof is
# plumbing skips every leg, ios_pods' included, and names the proof. The decision is the repository's own
# classifier on real history; the three controls below show it still runs the legs when it must.
q0="$(commit_at .github/ci_scope.sh plumbing1)"
q1="$(commit_at .github/perf_gate_issue_test.sh plumbing2)"
q2="$(commit_at rules_flutter/.github/scripts/with_resource_sampler.sh plumbing3)"
reset
passing_flutter "$p5" 51 "$every_job"
perleg leg_plumbing_head_skips_every_leg true "" "$p5" "macOS skipped: every leg rests on a proof" "$q2" push
# 1. A leg's own workflow file beside the plumbing runs every leg (ios_pods among them).
q3="$(commit_at .github/workflows/flutter-full.yaml changed)"
perleg leg_plumbing_then_full_workflow_runs_all false "$all_legs" "" "macOS runs: $all_legs" "$q3" push
# 2. The nightly runs the legs no push run on its commit passed, and a dispatch (a tag's release run) runs all.
reset
passing_flutter "$q1" 52 "$legs_none"
perleg leg_plumbing_nightly_runs_all false "$all_legs" "" "macOS legs without a push pass" "$q1" schedule
perleg leg_plumbing_dispatch_runs_all false "$all_legs" "" "a workflow_dispatch run always runs it" "$q2" workflow_dispatch
# 3. No classifier at that commit (a base without it): every leg runs.
reset
passing_flutter "$p5" 53 "$every_job"
perleg leg_plumbing_missing_classifier_runs_all false "$all_legs" "" "does not exist" "$q2" push MACOS_SKIP_RELEVANCE="$work/nope.sh"

# A PARTIAL RUN IS NEVER A PROOF. Recorded shape of `gh run list --json databaseId,headBranch,displayTitle`: a
# run titled "Flutter Full (partial: toolchains)" (a dispatch with `legs`) whose jobs all passed. Even listed as a
# main run on the commit, it must not let a later push skip a leg, in either mode.
reset
printf '[{"databaseId": 61, "headBranch": "main", "displayTitle": "Flutter Full (partial: toolchains)"}]\n' >"$work/data/runs.$p1"
printf '{"jobs": %s}\n' "$every_job" >"$work/data/jobs.61"
perleg partial_run_is_no_leg_proof false "$all_legs" "" "macOS runs" "$p2" push
# The same run under the plain title is a proof (control: the fixture itself is sound).
printf '[{"databaseId": 61, "headBranch": "main", "displayTitle": "Flutter Full"}]\n' >"$work/data/runs.$p1"
perleg plain_title_control_skips true "" "$p1" "macOS skipped" "$p2" push
# A partial run beside a real one: only the real one counts, and it is named.
printf '[{"databaseId": 61, "headBranch": "main", "displayTitle": "Flutter Full (partial: toolchains)"}, {"databaseId": 62, "headBranch": "main", "displayTitle": "Flutter Full"}]\n' >"$work/data/runs.$p1"
printf '{"jobs": %s}\n' "$every_job" >"$work/data/jobs.62"
perleg partial_beside_real_run_uses_the_real_one true "" "$p1" "macOS skipped" "$p2" push
# The nightly does not count a partial run's passed legs either.
printf '[{"databaseId": 61, "headBranch": "main", "displayTitle": "Flutter Full (partial: toolchains)"}]\n' >"$work/data/runs.$p2"
printf '{"jobs": %s}\n' "$every_job" >"$work/data/jobs.61"
perleg partial_run_is_no_nightly_proof false "$all_legs" "" "macOS legs without a push pass" "$p2" schedule
# Whole-job mode (Dart Full): the same rule.
reset
printf '[{"databaseId": 63, "headBranch": "main", "displayTitle": "Dart Full matrix"}]\n' >"$work/data/runs.$c1"
printf '{"jobs": [{"name": "test-macos (shard 1)", "conclusion": "success"}]}\n' >"$work/data/jobs.63"
case_ dart_run_is_a_proof_whatever_its_title_says true "$c1" "macOS skipped" "$c2" push
# Only the real Flutter Full run-name marks a partial run: a commit subject (the title of a push run) that says
# "partial:" is an ordinary run.
printf '[{"databaseId": 63, "headBranch": "main", "displayTitle": "fix: partial: legs in Full"}]\n' >"$work/data/runs.$c1"
case_ commit_subject_with_partial_is_no_partial_run true "$c1" "macOS skipped" "$c2" push
printf '[{"databaseId": 63, "headBranch": "main", "displayTitle": "Dart Full matrix"}]\n' >"$work/data/runs.$c1"
case_ dart_plain_title_control_skips true "$c1" "macOS skipped" "$c2" push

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
