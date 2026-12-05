#!/usr/bin/env bash
# The `dedupe` job of a Full workflow: does this run need its macOS job(s)?
#
# Writes `skip=true|false` to $GITHUB_OUTPUT (and `proof-of=<S0>` when the skip rests on an
# ancestor), plus a line to $GITHUB_STEP_SUMMARY. Never exits non-zero for "run macOS": every
# doubt (shallow checkout, classifier error, failed API call) says so on stderr and answers
# `skip=false`, so macOS runs. Only a usage error fails the step.
#
#   schedule  skip when a push run of this workflow on the same main commit passed its macOS
#             job(s) for real (a push run that itself skipped them does not count: the nightly
#             is the coverage that never skips).
#   push      skip when the nearest first-parent ancestor S0 on main (at most
#             MACOS_SKIP_ANCESTORS, default 50) whose push run passed its macOS job(s) differs
#             from this commit only by paths `.github/macos_relevance.sh S0 HEAD --module
#             $MODULE` calls inert. The walk stops at the first relevant diff.
#   other     (workflow_dispatch, workflow_call, tags) never skips.
#
# Env: MODULE (dart|flutter), WORKFLOW (e.g. dart-full.yaml), MACOS_JOBS (job name prefix, e.g.
#      test-macos), EVENT, SHA, REPO, GH_TOKEN. Optional: MACOS_SKIP_RELEVANCE (classifier path,
#      default <repository>/.github/macos_relevance.sh), MACOS_SKIP_ANCESTORS.
set -o errexit -o nounset -o pipefail

: "${MODULE:?macos_skip: MODULE is required}"
: "${WORKFLOW:?macos_skip: WORKFLOW is required}"
: "${MACOS_JOBS:?macos_skip: MACOS_JOBS is required}"
: "${EVENT:?macos_skip: EVENT is required}"
: "${SHA:?macos_skip: SHA is required}"
: "${REPO:?macos_skip: REPO is required}"

emit() { # emit <key> <value>
  echo "$1=$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1=$2" >>"$GITHUB_OUTPUT"; fi
}
summary() {
  echo "macos_skip: $1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >>"$GITHUB_STEP_SUMMARY"; fi
}
run_macos() { # run_macos <why>: macOS runs
  summary "macOS runs: $1"
  emit skip false
  exit 0
}

# macos_passed <run id>: true when the run's macOS job(s) exist and all succeeded.
macos_passed() {
  local jobs
  jobs="$(gh run view "$1" --repo "$REPO" --json jobs)" || return 2
  jq -e --arg p "$MACOS_JOBS" '[.jobs[] | select(.name | startswith($p))] | length > 0 and all(.conclusion == "success")' <<<"$jobs" >/dev/null
}

# passing_push_run <commit>: id of a push run on main at <commit> whose macOS job(s) passed.
passing_push_run() {
  local runs id rc
  runs="$(gh run list --repo "$REPO" --workflow "$WORKFLOW" --commit "$1" --event push --status success --limit 20 \
    --json databaseId,headBranch --jq '[.[] | select(.headBranch == "main")] | .[].databaseId')" || return 2
  for id in $runs; do
    rc=0
    macos_passed "$id" || rc=$?
    if [ "$rc" -eq 0 ]; then echo "$id"; return 0; fi
    if [ "$rc" -eq 2 ]; then return 2; fi
  done
}

case "$EVENT" in
  schedule)
    rc=0
    id="$(passing_push_run "$SHA")" || rc=$?
    [ "$rc" -eq 0 ] || run_macos "listing the push runs of $SHA failed"
    if [ -n "$id" ]; then
      summary "macOS skipped: push run $id on $SHA already passed it"
      emit skip true
    else
      run_macos "no push run on $SHA passed it"
    fi
    exit 0
    ;;
  push) ;;
  *) run_macos "a $EVENT run always runs it" ;;
esac

git rev-parse --git-dir >/dev/null 2>&1 || run_macos "no git checkout (the dedupe job needs fetch-depth: 0)"
[ "$(git rev-parse --is-shallow-repository)" = false ] || run_macos "the checkout is shallow (the dedupe job needs fetch-depth: 0)"
relevance="${MACOS_SKIP_RELEVANCE:-$(git rev-parse --show-toplevel)/.github/macos_relevance.sh}"
[ -f "$relevance" ] || run_macos "$relevance does not exist at this commit"

max="${MACOS_SKIP_ANCESTORS:-50}"
n=0
while read -r s; do
  [ "$s" = "$SHA" ] && continue
  n=$((n + 1))
  rc=0
  out="$(bash "$relevance" "$s" "$SHA" --module "$MODULE" 2>&1)" || rc=$?
  case "$rc" in
    0) ;;
    1) run_macos "the diff from ${s:0:12} to ${SHA:0:12} is relevant ($(grep -c . <<<"$out") paths, first: $(head -n 1 <<<"$out"))" ;;
    *) run_macos "macos_relevance.sh failed (exit $rc): $out" ;;
  esac
  rc=0
  id="$(passing_push_run "$s")" || rc=$?
  [ "$rc" -eq 0 ] || run_macos "listing the runs of ancestor ${s:0:12} failed"
  if [ -n "$id" ]; then
    summary "macOS skipped, proof-of: $s (run $id passed it; the diff to $SHA is macOS-inert, $n commits back; nightly still runs it)"
    emit skip true
    emit proof-of "$s"
    exit 0
  fi
done < <(git rev-list --first-parent --max-count="$((max + 1))" "$SHA")
run_macos "no ancestor within $n commits passed it"
