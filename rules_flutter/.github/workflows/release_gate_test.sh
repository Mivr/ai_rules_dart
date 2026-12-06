#!/usr/bin/env bash
# Tests release_gate.sh against a fake gh on PATH. Needs no network and runs in
# seconds: the poll interval and the waits are shortened through RELEASE_GATE_*.
set -o errexit -o nounset -o pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
gate="$here/release_gate.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

tag="v1.2.3"
sha="1111111111111111111111111111111111111111"
other="2222222222222222222222222222222222222222"

# The fake gh serves `gh run list --workflow X` from $FAKE_GH_DIR/X.json, or
# from X.atN.json on the Nth list call for X, and records `gh workflow run`
# calls in $FAKE_GH_DIR/dispatches. A dispatch makes X.dispatched.json (when it
# exists) the X.json that later list calls serve.
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'FAKE'
#!/usr/bin/env bash
set -o errexit -o nounset -o pipefail
dir="$FAKE_GH_DIR"
case "$1 $2" in
  "run list")
    wf=""
    commit=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = --workflow ]; then wf="$arg"; fi
      if [ "$prev" = --commit ]; then commit="$arg"; fi
      prev="$arg"
    done
    calls=$(( $(cat "$dir/$wf.calls" 2>/dev/null || echo 0) + 1 ))
    echo "$calls" >"$dir/$wf.calls"
    if [ -f "$dir/$wf.at$calls.json" ]; then
      cat "$dir/$wf.at$calls.json"
    elif [ -f "$dir/$wf.$commit.json" ]; then
      cat "$dir/$wf.$commit.json"
    else
      cat "$dir/$wf.json"
    fi
    ;;
  "run view")
    if [ -f "$dir/jobs.json" ]; then cat "$dir/jobs.json"; else echo '{"jobs":[]}'; fi
    ;;
  "api repos/"*)
    # gh api repos/<repo>/check-runs/<job id>/annotations: recorded annotations of that job
    jobid="$(basename "$(dirname "$2")")"
    if [ -f "$dir/annotations.$jobid.json" ]; then cat "$dir/annotations.$jobid.json"; else echo '[]'; fi
    ;;
  "run rerun")
    echo "$*" >>"$dir/reruns"
    # a rerun makes every X.afterrerun.json the X.json that later list calls serve
    for f in "$dir"/*.afterrerun.json; do
      if [ -f "$f" ]; then cp "$f" "${f%.afterrerun.json}.json"; fi
    done
    ;;
  "workflow run")
    echo "$*" >>"$dir/dispatches"
    if [ -f "$dir/$3.dispatched.json" ]; then
      cp "$dir/$3.dispatched.json" "$dir/$3.json"
    fi
    ;;
  *)
    echo "fake gh: unexpected call: $*" >&2
    exit 2
    ;;
esac
FAKE
chmod +x "$work/bin/gh"

# mkrun <id> <event> <headBranch> <headSha> <status> <conclusion or "">
mkrun() {
  local created
  created="$(printf '2026-11-04T00:%02d:00Z' "$1")"
  jq -nc --argjson id "$1" --arg event "$2" --arg branch "$3" --arg sha "$4" \
    --arg status "$5" --arg conclusion "$6" --arg created "$created" --arg title "${7:-}" '{
      databaseId: $id, createdAt: $created, status: $status,
      conclusion: (if $conclusion == "" then null else $conclusion end),
      event: $event, headBranch: $branch, headSha: $sha,
      displayTitle: (if $title == "" then "Flutter Full" else $title end),
      url: ("https://github.com/example/repo/actions/runs/" + ($id | tostring))}'
}

# fixture <file> [run JSON...]: writes a JSON array holding the given runs.
fixture() {
  local file="$1"
  shift
  if [ "$#" -eq 0 ]; then
    echo '[]' >"$file"
    return
  fi
  printf '%s\n' "$@" | jq -s . >"$file"
}

# start_case <name>: a fresh fixture directory with no runs for either workflow.
start_case() {
  CASE="$1"
  D="$work/$1"
  failed=0
  mkdir -p "$D"
  fixture "$D/ci.yaml.json"
  fixture "$D/full.yaml.json"
}

fail() {
  echo "FAIL $CASE: $1"
  sed 's/^/    | /' "$D/out"
  failed=1
}

# run_gate [VAR=value ...]: runs the gate on the fixtures; sets RC.
run_gate() {
  RC=0
  cd "${GATE_CWD:-$PWD}"
  env PATH="$work/bin:$PATH" FAKE_GH_DIR="$D" GH_TOKEN=test REPO=example/repo \
    RELEASE_GATE_POLL_SECONDS=0 RELEASE_GATE_WORKFLOWS="ci.yaml full.yaml" "$@" bash "$gate" "$tag" "$sha" >"$D/out" 2>&1 || RC=$?
  cd "$here"
}

dispatch_count() {
  if [ -f "$D/dispatches" ]; then wc -l <"$D/dispatches" | tr -d ' '; else echo 0; fi
}

want_exit() {
  [ "$RC" -eq "$1" ] || fail "exit $RC, want $1"
}

want_dispatches() {
  local n
  n="$(dispatch_count)"
  [ "$n" -eq "$1" ] || fail "$n dispatches, want $1"
}

want_dispatch() {
  grep -qF -- "$1" "$D/dispatches" 2>/dev/null || fail "no dispatch matching: $1"
}

want_no_dispatch_for() {
  if grep -qF -- "run $1 " "$D/dispatches" 2>/dev/null; then fail "unexpected dispatch of $1"; fi
}

want_output() {
  grep -qF -- "$1" "$D/out" || fail "output lacks: $1"
}

finish_case() {
  if [ "$failed" = 0 ]; then
    echo "ok   $CASE"
    PASS=$((PASS + 1))
  else
    FAILS=$((FAILS + 1))
  fi
}

PASS=0
FAILS=0
dispatch_pass="$(mkrun 21 workflow_dispatch "$tag" "$sha" completed success)"
dispatch_fail="$(mkrun 22 workflow_dispatch "$tag" "$sha" completed failure)"
dispatch_busy="$(mkrun 23 workflow_dispatch "$tag" "$sha" in_progress "")"

start_case nightly_both_reused
fixture "$D/ci.yaml.json" "$(mkrun 11 schedule main "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
run_gate
want_exit 0
want_dispatches 0
want_output "release_gate: ci.yaml: reusing nightly run https://github.com/example/repo/actions/runs/11"
want_output "release_gate: full.yaml: reusing nightly run https://github.com/example/repo/actions/runs/12"
finish_case

start_case no_runs_dispatched_and_pass
fixture "$D/ci.yaml.dispatched.json" "$dispatch_pass"
fixture "$D/full.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 2
want_dispatch "run ci.yaml --repo example/repo --ref $tag"
want_dispatch "run full.yaml --repo example/repo --ref $tag"
finish_case

# A PARTIAL RUN IS NEVER A PROOF: a Full dispatch that named `legs` is titled "... (partial: <legs>)".
# Its green run, on the tag or listed as a nightly or main push, is not reused: the gate dispatches its own.
start_case partial_tag_dispatch_is_no_proof
fixture "$D/ci.yaml.json" "$(mkrun 11 schedule main "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 31 workflow_dispatch "$tag" "$sha" completed success "Flutter Full (partial: toolchains)")"
fixture "$D/full.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 1
want_dispatch "run full.yaml --repo example/repo --ref $tag"
finish_case

start_case partial_run_listed_as_nightly_or_push_is_no_proof
fixture "$D/ci.yaml.json" "$(mkrun 11 schedule main "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 32 schedule main "$sha" completed success "Flutter Full (partial: macos)")" "$(mkrun 33 push main "$sha" completed success "Flutter Full (partial: toolchains,hello_world)")"
fixture "$D/full.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 1
finish_case

start_case partial_beside_real_nightly_reuses_the_real_one
fixture "$D/ci.yaml.json" "$(mkrun 11 schedule main "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 34 workflow_dispatch "$tag" "$sha" completed failure "Flutter Full (partial: toolchains)")" "$(mkrun 12 schedule main "$sha" completed success)"
run_gate
want_exit 0
want_dispatches 0
want_output "release_gate: full.yaml: reusing nightly run https://github.com/example/repo/actions/runs/12"
finish_case

start_case dispatch_fails
fixture "$D/ci.yaml.dispatched.json" "$dispatch_pass"
fixture "$D/full.yaml.dispatched.json" "$dispatch_fail"
run_gate
want_exit 1
want_dispatches 2
want_output "refusing to release $tag"
finish_case

start_case existing_dispatch_reused_when_done
fixture "$D/ci.yaml.json" "$dispatch_pass"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
run_gate
want_exit 0
want_dispatches 0
finish_case

start_case existing_dispatch_reused_while_running
fixture "$D/ci.yaml.json" "$dispatch_busy"
fixture "$D/ci.yaml.at2.json" "$dispatch_pass"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
run_gate
want_exit 0
want_dispatches 0
finish_case

start_case rerun_of_failed_jobs_passes_on_release_rerun
fixture "$D/ci.yaml.json" "$dispatch_fail"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
run_gate
want_exit 1
# The run's jobs are rerun in place; re-running Release then judges the new status.
fixture "$D/ci.yaml.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 0
finish_case

start_case schedule_on_other_sha_does_not_count
fixture "$D/ci.yaml.json" "$(mkrun 11 schedule main "$other" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$other" completed success)"
fixture "$D/ci.yaml.dispatched.json" "$dispatch_pass"
fixture "$D/full.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 2
finish_case

start_case failed_schedule_does_not_count
fixture "$D/ci.yaml.json" "$(mkrun 11 schedule main "$sha" completed failure)"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
fixture "$D/ci.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 1
want_dispatch "run ci.yaml --repo example/repo --ref $tag"
want_no_dispatch_for full.yaml
finish_case

start_case mixed_only_full_dispatched
fixture "$D/ci.yaml.json" "$(mkrun 11 schedule main "$sha" completed success)"
fixture "$D/full.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 1
want_dispatch "run full.yaml --repo example/repo --ref $tag"
want_no_dispatch_for ci.yaml
want_output "release_gate: ci.yaml: reusing nightly run"
finish_case

start_case dispatched_run_never_completes_times_out
fixture "$D/ci.yaml.dispatched.json" "$dispatch_busy"
fixture "$D/full.yaml.dispatched.json" "$dispatch_busy"
run_gate RELEASE_GATE_DEADLINE_MINUTES=0
want_exit 1
want_output "timed out waiting for"
finish_case

start_case existing_dispatch_reported_as_a_full_tag_ref
fixture "$D/ci.yaml.json" "$(mkrun 21 workflow_dispatch "refs/tags/$tag" "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
run_gate
want_exit 0
want_dispatches 0
finish_case

start_case dispatched_run_never_appears
run_gate RELEASE_GATE_APPEAR_SECONDS=0
want_exit 1
want_output "did not appear"
finish_case

start_case main_push_runs_reused
fixture "$D/ci.yaml.json" "$(mkrun 31 push main "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 32 push main "$sha" completed success)"
run_gate
want_exit 0
want_dispatches 0
want_output "release_gate: ci.yaml: reusing main push run https://github.com/example/repo/actions/runs/31"
want_output "release_gate: full.yaml: reusing main push run https://github.com/example/repo/actions/runs/32"
finish_case

start_case main_push_in_progress_is_waited_for
fixture "$D/ci.yaml.json" "$(mkrun 31 push main "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 32 push main "$sha" in_progress "")"
fixture "$D/full.yaml.at2.json" "$(mkrun 32 push main "$sha" completed success)"
run_gate
want_exit 0
want_dispatches 0
want_output "release_gate: full.yaml: waiting for run https://github.com/example/repo/actions/runs/32 on this commit"
finish_case

start_case push_on_another_branch_does_not_count
fixture "$D/ci.yaml.json" "$(mkrun 31 push ci/candidate "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 32 push main "$sha" completed success)"
fixture "$D/ci.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 1
want_dispatch "run ci.yaml --repo example/repo --ref $tag"
want_no_dispatch_for full.yaml
finish_case

start_case failed_main_push_falls_back_to_a_dispatch
fixture "$D/ci.yaml.json" "$(mkrun 31 push main "$sha" completed failure)"
fixture "$D/full.yaml.json" "$(mkrun 32 push main "$sha" completed success)"
fixture "$D/ci.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 1
want_dispatch "run ci.yaml --repo example/repo --ref $tag"
finish_case

start_case main_push_on_other_sha_does_not_count
fixture "$D/ci.yaml.json" "$(mkrun 31 push main "$other" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 32 push main "$other" in_progress "")"
fixture "$D/ci.yaml.dispatched.json" "$dispatch_pass"
fixture "$D/full.yaml.dispatched.json" "$dispatch_pass"
run_gate
want_exit 0
want_dispatches 2
finish_case

# The module's own workflow files are the default: this repository's runs are
# listed under `flutter-ci.yaml` and `flutter-full.yaml`, not `ci.yaml` and `full.yaml`.
start_case default_names_are_the_modules
fixture "$D/flutter-ci.yaml.json" "$(mkrun 11 schedule main "$sha" completed success)"
fixture "$D/flutter-full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
run_gate RELEASE_GATE_WORKFLOWS=
want_exit 0
want_dispatches 0
want_output "release_gate: flutter-ci.yaml: reusing nightly run"
want_output "release_gate: flutter-full.yaml: reusing nightly run"
finish_case

start_case default_names_dispatch_the_modules
fixture "$D/flutter-ci.yaml.dispatched.json" "$dispatch_pass"
fixture "$D/flutter-full.yaml.dispatched.json" "$dispatch_pass"
fixture "$D/flutter-ci.yaml.json"
fixture "$D/flutter-full.yaml.json"
run_gate RELEASE_GATE_WORKFLOWS=
want_exit 0
want_dispatches 2
want_dispatch "run flutter-ci.yaml --repo example/repo --ref $tag"
want_dispatch "run flutter-full.yaml --repo example/repo --ref $tag"
finish_case

# --- proof on an ancestor with a macOS-inert diff (Full only) -----------------------------------------
# A real repository: c0 <- c1 <- c2. The gate runs in it with the repository's classifier.
relevance="$(cd "$here/../../../.github" && pwd)/macos_relevance.sh"
repo="$work/repo"
git init -q "$repo"
git -C "$repo" config user.email t@example.invalid
git -C "$repo" config user.name t
commit_at() { # commit_at <path> <content>: commits the file; prints the sha
  mkdir -p "$repo/$(dirname "$1")"
  printf '%s\n' "$2" >"$repo/$1"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "$1"
  git -C "$repo" rev-parse HEAD
}
c0="$(commit_at rules_dart/dart/defs.bzl a)"
c1="$(commit_at README.md b)"
c2="$(commit_at rules_flutter/docs/x.txt c)"
commit_at rules_dart/dart/defs.bzl d >/dev/null
c4="$(commit_at README.md e)"
saved_sha="$sha"
dp() { mkrun 21 workflow_dispatch "$tag" "$1" completed success; }
ancestor_ci() { fixture "$D/ci.yaml.json" "$(mkrun 41 push main "$1" completed success)"; }
ancestor_gate() { # ancestor_gate <sha> [VAR=value...]: gate on a commit of the fixture repository
  sha="$1"
  shift
  GATE_CWD="$repo" run_gate RELEASE_GATE_RELEVANCE="$relevance" RELEASE_GATE_MODULE=flutter "$@"
}

start_case ancestor_inert_diff_is_accepted
fixture "$D/full.yaml.json" "$(mkrun 42 push main "$c2" completed cancelled)"
fixture "$D/full.yaml.$c0.json" "$(mkrun 43 push main "$c0" completed success)"
ancestor_ci "$c2"
ancestor_gate "$c2"
want_exit 0
want_dispatches 0
want_output "macOS proof from ancestor $c0 (https://github.com/example/repo/actions/runs/43)"
finish_case

start_case ancestor_summary_is_written
fixture "$D/full.yaml.json"
fixture "$D/full.yaml.$c0.json" "$(mkrun 43 push main "$c0" completed success)"
ancestor_ci "$c2"
ancestor_gate "$c2" GITHUB_STEP_SUMMARY="$D/summary" GITHUB_OUTPUT="$D/output"
want_exit 0
grep -qF "macOS proof: $c0" "$D/summary" || fail "summary lacks the macOS proof line"
grep -qxF "macos-proof=$c0 https://github.com/example/repo/actions/runs/43" "$D/output" || fail "the step output lacks macos-proof"
finish_case

start_case ancestor_after_a_relevant_diff_is_refused
fixture "$D/full.yaml.json"
fixture "$D/full.yaml.$c2.json" "$(mkrun 44 push main "$c2" completed success)"
fixture "$D/full.yaml.dispatched.json" "$(dp "$c4")"
ancestor_ci "$c4"
ancestor_gate "$c4"
want_exit 0
want_dispatches 1
want_dispatch "run full.yaml --repo example/repo --ref $tag"
want_output "is relevant to the macOS legs (1 paths, first: rules_dart/dart/defs.bzl)"
finish_case

start_case ancestor_run_failed_is_refused
fixture "$D/full.yaml.json"
fixture "$D/full.yaml.$c0.json"
fixture "$D/full.yaml.$c1.json" "$(mkrun 45 push main "$c1" completed failure)"
fixture "$D/full.yaml.dispatched.json" "$(dp "$c2")"
ancestor_ci "$c2"
ancestor_gate "$c2"
want_exit 0
want_dispatches 1
want_output "no ancestor proof"
finish_case

start_case failed_run_on_the_sha_blocks_the_ancestor_proof
fixture "$D/full.yaml.json" "$(mkrun 46 push main "$c2" completed failure)"
fixture "$D/full.yaml.$c0.json" "$(mkrun 43 push main "$c0" completed success)"
fixture "$D/full.yaml.dispatched.json" "$(dp "$c2")"
ancestor_ci "$c2"
ancestor_gate "$c2"
want_exit 0
want_dispatches 1
want_output "no ancestor proof: a run on this commit failed"
finish_case

start_case ancestor_proof_is_not_used_for_ci
fixture "$D/ci.yaml.json"
fixture "$D/ci.yaml.$c0.json" "$(mkrun 47 push main "$c0" completed success)"
fixture "$D/ci.yaml.dispatched.json" "$(dp "$c2")"
fixture "$D/full.yaml.json" "$(mkrun 48 push main "$c2" completed success)"
ancestor_gate "$c2"
want_exit 0
want_dispatches 1
want_dispatch "run ci.yaml --repo example/repo --ref $tag"
finish_case

start_case ancestor_walk_is_bounded
fixture "$D/full.yaml.json"
fixture "$D/full.yaml.$c0.json" "$(mkrun 43 push main "$c0" completed success)"
fixture "$D/full.yaml.dispatched.json" "$(dp "$c2")"
ancestor_ci "$c2"
ancestor_gate "$c2" RELEASE_GATE_ANCESTORS=1
want_exit 0
want_dispatches 1
want_output "no ancestor proof within 1 commits"
finish_case

start_case missing_classifier_is_said
fixture "$D/full.yaml.json"
fixture "$D/full.yaml.dispatched.json" "$(dp "$c2")"
ancestor_ci "$c2"
ancestor_gate "$c2" RELEASE_GATE_RELEVANCE="$work/none.sh"
want_exit 0
want_dispatches 1
want_output "none.sh does not exist"
finish_case

sha="$saved_sha"
start_case waiting_shows_the_runs_job_states
fixture "$D/ci.yaml.json" "$(mkrun 31 push main "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 32 push main "$sha" in_progress "")"
fixture "$D/full.yaml.at2.json" "$(mkrun 32 push main "$sha" completed success)"
echo '{"jobs":[{"name":"test-macos (shard 1)","status":"queued"},{"name":"coverage","status":"in_progress"},{"name":"lint","status":"completed"}]}' >"$D/jobs.json"
run_gate
want_exit 0
want_output "run 32: 1 jobs done, 1 running, 1 queued (queued: test-macos (shard 1))"
finish_case
sha="$saved_sha"

# --- Infrastructure failures (REL-01) -------------------------------------------------------------------------
# Annotations recorded from the real runs of 2026-12-06 (API JSON of check-runs/<job id>/annotations):
#   run 47601709901 (Flutter CI, push on the rules_flutter 0.47.0 sha): job 145939393894 `E2E Linux Android (gradle
#   models 1)` lost its runner and the fan-in job 145954733909 `Conclusion` failed with exit code 1;
#   run 47609282223 attempt 1: 145956697725 `E2E Linux Android (integration_android)` lost its runner, 145973609281 is
#   `Conclusion`; run 47615158522: 145973820868 / 145990413657, the same pair.
real_lost='[{"path":".github","start_line":1,"end_line":1,"annotation_level":"failure","title":"","message":"The hosted runner lost communication with the server. Anything in your workflow that terminates the runner process, starves it for CPU/Memory, or blocks its network access can cause this error.","raw_details":"","blob_href":"https://github.com/Mivr/ai_rules_dart/blob/x/.github"}]'
real_exit1='[{"path":".github","start_line":3,"end_line":3,"annotation_level":"failure","title":"","message":"Process completed with exit code 1.","raw_details":"","blob_href":"https://github.com/Mivr/ai_rules_dart/blob/x/.github"}]'
shutdown='[{"path":".github","start_line":1,"end_line":1,"annotation_level":"failure","title":"","message":"The runner has received a shutdown signal. This can happen when the runner service is stopped, or a manually started runner is canceled.","raw_details":""}]'
time_limit='[{"path":".github","blob_href":"https://github.com/Mivr/ai_rules_dart/blob/e8a20ad6634b363e8c3c5c08d6e7604d97158e18/.github","start_line":1,"start_column":null,"end_line":1,"end_column":null,"annotation_level":"failure","title":"","message":"The job has exceeded the maximum execution time of 30m0s","raw_details":""}]'  # job 145973582602 of run 47615025930, recorded
step_canceled='[{"path":".github","start_line":3,"end_line":3,"annotation_level":"failure","title":"","message":"The operation was canceled.","raw_details":""}]'
wfdir="$work/workflows"
mkdir -p "$wfdir"
printf 'jobs:\n  e2e:\n    name: E2E\n  full:\n    name: full\n    uses: ./.github/workflows/callee.yaml\n  conclusion:\n    name: Conclusion\n    needs: [e2e]\n  tail:\n    name: Tail\n' >"$wfdir/ci.yaml"
printf 'jobs:\n  conclusion:\n    name: Conclusion\n' >"$wfdir/callee.yaml"
printf 'jobs:\n  conclusion:\n    needs: [e2e]\n' >"$wfdir/full.yaml"
export RELEASE_GATE_WORKFLOW_DIR="$wfdir"

jobs_json() { # jobs_json <name:id:conclusion>...  (names without a colon)
  local out="" j n i c
  for j in "$@"; do
    IFS=: read -r n i c <<<"$j"
    out="$out{\"databaseId\":$i,\"name\":\"$n\",\"status\":\"completed\",\"conclusion\":\"$c\"},"
  done
  echo "{\"jobs\":[$out{\"databaseId\":1,\"name\":\"lint\",\"status\":\"completed\",\"conclusion\":\"success\"}]}"
}
want_reruns() {
  local n=0
  if [ -f "$D/reruns" ]; then n="$(wc -l <"$D/reruns" | tr -d ' ')"; fi
  [ "$n" -eq "$1" ] || fail "$n reruns, want $1"
}
# infra_case <name> <annotations of job 5001>: a dispatched ci run failed on job 5001 and its Conclusion (5099); the
# rerun passes.
infra_case() {
  start_case "$1"
  fixture "$D/ci.yaml.json" "$dispatch_fail"
  fixture "$D/ci.yaml.afterrerun.json" "$dispatch_pass"
  fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
  jobs_json "gradle models 1:5001:failure" "Conclusion:5099:failure" >"$D/jobs.json"
  echo "$2" >"$D/annotations.5001.json"
  echo "$real_exit1" >"$D/annotations.5099.json"
}

# The real pair of run 47601709901: the lost-runner leg plus the failed fan-in job.
start_case real_incident_pair_is_rerun
fixture "$D/ci.yaml.json" "$(mkrun 13 push main "$sha" completed failure)"
fixture "$D/ci.yaml.afterrerun.json" "$(mkrun 13 push main "$sha" completed success)"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
jobs_json "E2E Linux Android (gradle models 1):145939393894:failure" "Conclusion:145954733909:failure" >"$D/jobs.json"
echo "$real_lost" >"$D/annotations.145939393894.json"
echo "$real_exit1" >"$D/annotations.145954733909.json"
run_gate
want_exit 0
want_reruns 1
want_dispatches 0
want_output "job 'Conclusion' (145954733909): the fan-in job; set aside"
want_output "job 'E2E Linux Android (gradle models 1)' (145939393894): runner lost ('The hosted runner lost communication with the server"
want_output "reran the failed jobs of https://github.com/example/repo/actions/runs/13 (retry 1 of 2"
finish_case

infra_case lost_runner_is_rerun_and_the_gate_passes "$real_lost"
run_gate
want_exit 0
want_reruns 1
want_dispatches 0
finish_case

infra_case shutdown_signal_is_rerun "$shutdown"
run_gate
want_exit 0
want_reruns 1
finish_case

infra_case step_level_operation_canceled_is_a_real_failure "$step_canceled"
run_gate
want_exit 1
want_reruns 0
want_output "no runner-loss or time-limit annotation: a real failure"
want_output "refusing to release $tag"
finish_case

infra_case a_failing_test_fails_at_once "$real_exit1"
run_gate
want_exit 1
want_reruns 0
finish_case

infra_case only_the_fan_in_failed_is_real "$real_exit1"
jobs_json "Conclusion:5099:failure" >"$D/jobs.json"
run_gate
want_exit 1
want_reruns 0
finish_case

infra_case one_real_failure_among_lost_runners_fails "$real_lost"
jobs_json "gradle models 1:5001:failure" "unit tests:5002:failure" "Conclusion:5099:failure" >"$D/jobs.json"
echo "$real_exit1" >"$D/annotations.5002.json"
run_gate
want_exit 1
want_reruns 0
finish_case

infra_case a_job_time_limit_is_retried_once "$time_limit"
run_gate
want_exit 0
want_reruns 1
want_output "exceeded its time limit: timeout, retrying once"
finish_case

infra_case a_second_time_limit_is_real "$time_limit"
rm "$D/ci.yaml.afterrerun.json"
run_gate RELEASE_GATE_APPEAR_SECONDS=1
want_exit 1
want_reruns 1
want_output "hit its time limit again after a rerun: a real failure"
finish_case

infra_case a_cancelled_job_in_a_failed_run_is_rerun "[]"
jobs_json "integration_android:5003:cancelled" "Conclusion:5099:failure" >"$D/jobs.json"
echo "[]" >"$D/annotations.5003.json"
run_gate
want_exit 0
want_reruns 1
want_output "cancelled while the run was not: infrastructure"
finish_case

start_case a_cancelled_run_is_a_person_and_is_not_rerun
fixture "$D/ci.yaml.json" "$(mkrun 24 workflow_dispatch "$tag" "$sha" completed cancelled)"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
jobs_json "integration_android:5003:cancelled" >"$D/jobs.json"
run_gate
want_exit 1
want_reruns 0
want_output "the run is cancelled and the job shows no runner loss or time limit: a cancel by a person"
finish_case

# Run 47615025930: the run concluded `cancelled` because job 145973582602 hit its 30 minute limit (annotation recorded),
# and its Conclusion job (145982597734) failed. The guard against turning job-limit hangs into "a person cancelled".
start_case recorded_time_limit_in_a_cancelled_run_is_retried_once
fixture "$D/ci.yaml.json" "$(mkrun 25 workflow_dispatch "$tag" "$sha" completed cancelled)"
fixture "$D/ci.yaml.afterrerun.json" "$dispatch_pass"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
jobs_json "E2E Linux Android (integration_android):145973582602:cancelled" "Conclusion:145982597734:failure" >"$D/jobs.json"
echo "$time_limit" >"$D/annotations.145973582602.json"
echo "$real_exit1" >"$D/annotations.145982597734.json"
run_gate
want_exit 0
want_reruns 1
want_output "job 'E2E Linux Android (integration_android)' (145973582602): exceeded its time limit: timeout, retrying once"
finish_case

start_case shutdown_signal_in_a_run_a_person_cancelled_is_not_rerun
fixture "$D/ci.yaml.json" "$(mkrun 26 workflow_dispatch "$tag" "$sha" completed cancelled)"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
jobs_json "build:5004:cancelled" >"$D/jobs.json"
echo "$shutdown" >"$D/annotations.5004.json"
run_gate
want_exit 1
want_reruns 0
want_output "a cancel by a person, not infrastructure"
finish_case

start_case the_fan_in_of_a_called_workflow_is_set_aside
fixture "$D/ci.yaml.json" "$dispatch_fail"
fixture "$D/ci.yaml.afterrerun.json" "$dispatch_pass"
fixture "$D/full.yaml.json" "$(mkrun 12 schedule main "$sha" completed success)"
jobs_json "gradle models 1:5001:failure" "full / Conclusion:5098:failure" "Conclusion:5099:failure" >"$D/jobs.json"
echo "$real_lost" >"$D/annotations.5001.json"
echo "$real_exit1" >"$D/annotations.5098.json"
echo "$real_exit1" >"$D/annotations.5099.json"
run_gate
want_exit 0
want_reruns 1
want_output "job 'full / Conclusion' (5098): the fan-in job; set aside"
want_output "job 'Conclusion' (5099): the fan-in job; set aside"
finish_case

infra_case lost_runner_retries_are_capped_at_two "$real_lost"
rm "$D/ci.yaml.afterrerun.json"
run_gate RELEASE_GATE_APPEAR_SECONDS=1
want_exit 1
want_reruns 2
want_output "already rerun 2 times"
finish_case

infra_case no_rerun_when_the_deadline_is_too_close "$real_lost"
run_gate RELEASE_GATE_RETRY_MIN_MINUTES=100000
want_exit 1
want_reruns 0
want_output "minutes left before the deadline"
finish_case

infra_case dry_run_says_the_decision_and_reruns_nothing "$real_lost"
RC=0
cd "$PWD"
env PATH="$work/bin:$PATH" FAKE_GH_DIR="$D" GH_TOKEN=test REPO=example/repo RELEASE_GATE_POLL_SECONDS=0 \
  RELEASE_GATE_WORKFLOWS="ci.yaml full.yaml" bash "$gate" --dry-run "$tag" "$sha" >"$D/out" 2>&1 || RC=$?
want_exit 0
want_reruns 0
want_dispatches 0
want_output "dry-run: ci.yaml: would run 'gh run rerun 22 --failed' (failed job ids to rerun: 5001;"
finish_case

echo "release_gate_test: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
