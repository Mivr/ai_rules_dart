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
# PER-LEG MODE (Flutter Full): with MACOS_LEGS_JSON set the same rules apply to each leg on its own.
#   MACOS_LEGS_JSON  JSON array of {"id": <leg id>, "job": <exact job name of the leg>}
#   MACOS_LEG_PATHS  the per-leg classifier (default: macos_relevance_legs.sh next to the
#                    classifier)
#   schedule  a leg is skipped when a push run of this workflow on the same main commit passed
#             THAT leg's job for real.
#   push      walking the ancestors, a leg is skipped when the nearest ancestor whose push run
#             passed that leg's job differs from this commit only by paths the per-leg classifier
#             calls inert for it; a leg whose diff is relevant, or that finds no such ancestor,
#             runs. A proof is always a job that really ran and passed: a leg an ancestor
#             skipped is not passed there, so the walk goes on past it.
#   Outputs: `skip=true` only when every leg is skipped; `run-legs=<ids>` (space separated; always
#   set in this mode: every doubt lists all legs); `proof-of=<shas>` (the distinct ancestors the
#   skipped legs rest on, when any leg is skipped); a job summary line per skipped leg.
# WAITING FOR AN IN-FLIGHT ANCESTOR (push, both modes): every push to main has its own Full run
#   (the workflows' concurrency group is per sha), so the nearest ancestor's push run may still be
#   running when this one judges it. Where the diff to that ancestor is inert and the run is not yet
#   a proof, the script waits for it to finish (it polls `gh run list`, MACOS_SKIP_POLL_SECONDS,
#   default 60; at most MACOS_SKIP_WAIT_MINUTES, default 120), then judges it as usual. It does
#   not wait for a run whose macOS job(s) are already skipped, failed or cancelled (no proof can
#   come from it). A wait that times out or an API failure runs macOS. This keeps a burst of pushes
#   from each taking a macOS slot for a proof its predecessor is about to provide.
# Env: MODULE (dart|flutter), WORKFLOW (e.g. dart-full.yaml), MACOS_JOBS (job name prefix, e.g.
#      test-macos), EVENT, SHA, REPO, GH_TOKEN. Optional: MACOS_SKIP_RELEVANCE (classifier path,
#      default <repository>/.github/macos_relevance.sh), MACOS_SKIP_ANCESTORS, and the per-leg
#      mode's MACOS_LEGS_JSON and MACOS_LEG_PATHS.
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
run_macos() { # run_macos <why>: macOS runs (every leg, in per-leg mode)
  summary "macOS runs: $1"
  emit skip false
  if [ -n "$leg_ids" ]; then emit run-legs "$leg_ids"; fi
  exit 0
}

# Per-leg mode: the ids of every leg, space separated ("" in the whole-job mode).
leg_ids=""
if [ -n "${MACOS_LEGS_JSON:-}" ]; then
  leg_ids="$(jq -r '[.[].id] | join(" ")' <<<"$MACOS_LEGS_JSON")" || { echo "macos_skip: MACOS_LEGS_JSON is not a JSON array of {id, job}" >&2; exit 2; }
  [ -n "$leg_ids" ] || { echo "macos_skip: MACOS_LEGS_JSON lists no legs" >&2; exit 2; }
fi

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

# passed_legs <commit>: the ids of the legs whose job succeeded in a push run on main at <commit>
# (a leg in no run, or in a failed run, is not listed). Returns 2 when the API fails.
passed_legs() {
  local runs id jobs
  runs="$(gh run list --repo "$REPO" --workflow "$WORKFLOW" --commit "$1" --event push --status success --limit 20 \
    --json databaseId,headBranch --jq '[.[] | select(.headBranch == "main")] | .[].databaseId')" || return 2
  for id in $runs; do
    jobs="$(gh run view "$id" --repo "$REPO" --json jobs)" || return 2
    jq -r --argjson legs "$MACOS_LEGS_JSON" '.jobs as $j | $legs[] | select(.job as $n | any($j[]; .name == $n and .conclusion == "success")) | "\(.id)"' <<<"$jobs"
  done | sort -u
}

# await_ancestor <commit>: wait for the in-flight push runs of <commit> that may still become a proof.
# Returns 0 when none is left, 2 when the API fails, 3 when MACOS_SKIP_WAIT_MINUTES ran out.
await_ancestor() {
  local limit=$(( $(date +%s) + ${MACOS_SKIP_WAIT_MINUTES:-120} * 60 )) runs id jobs waiting said=""
  while true; do
    runs="$(gh run list --repo "$REPO" --workflow "$WORKFLOW" --commit "$1" --event push --limit 20 \
      --json databaseId,headBranch,status \
      --jq '[.[] | select(.headBranch == "main" and ((.status // "completed") != "completed"))] | .[].databaseId')" || return 2
    waiting=""
    for id in $runs; do
      jobs="$(gh run view "$id" --repo "$REPO" --json jobs)" || return 2
      # A run whose macOS job(s) all skipped, or one failed or cancelled, never becomes a proof.
      if jq -e --arg p "$MACOS_JOBS" '[.jobs[] | select(.name | startswith($p))] as $m
          | ($m | length) > 0 and (any($m[]; .conclusion == "failure" or .conclusion == "cancelled") or all($m[]; .conclusion == "skipped"))' <<<"$jobs" >/dev/null; then
        continue
      fi
      waiting="$waiting $id"
    done
    [ -n "$waiting" ] || return 0
    if [ -z "$said" ]; then
      summary "waiting for the in-flight push run(s)$waiting on ${1:0:12}: its macOS result decides whether this run needs macOS"
      said=1
    fi
    [ "$(date +%s)" -lt "$limit" ] || return 3
    sleep "${MACOS_SKIP_POLL_SECONDS:-60}"
  done
}

# wait_or_run <commit>: await_ancestor, with macOS running on any doubt.
wait_or_run() {
  local rc=0
  await_ancestor "$1" || rc=$?
  case "$rc" in
    0) ;;
    3) run_macos "the in-flight run on ${1:0:12} did not finish within ${MACOS_SKIP_WAIT_MINUTES:-120} minutes" ;;
    *) run_macos "listing the in-flight runs of ancestor ${1:0:12} failed" ;;
  esac
}

# in_list <word> <words...>: is the word one of the rest?
in_list() {
  local w="$1" x
  shift
  for x in "$@"; do [ "$x" = "$w" ] && return 0; done
  return 1
}

# finish_legs <run ids> <proofs>: the per-leg outcome. <proofs> lines are "<id> <sha>".
finish_legs() {
  local run="$1" proofs="$2" id sha shas
  while read -r id sha; do
    [ -n "$id" ] || continue
    summary "macOS leg $id skipped, proof-of: $sha (the leg's job passed in a push run there; the diff to $SHA is inert for it; nightly still runs it)"
  done <<<"$proofs"
  shas="$(awk 'NF {print $2}' <<<"$proofs" | sort -u | tr '\n' ' ' | sed 's/ $//')"
  [ -z "$shas" ] || emit proof-of "$shas"
  emit run-legs "$run"
  if [ -z "$run" ]; then
    summary "macOS skipped: every leg rests on a proof above"
    emit skip true
  else
    summary "macOS runs: $run"
    emit skip false
  fi
  exit 0
}

# schedule_legs: the nightly runs the legs no push run on this commit passed.
schedule_legs() {
  local passed rc=0 run="" id
  passed="$(passed_legs "$SHA")" || rc=$?
  [ "$rc" -eq 0 ] || run_macos "listing the push runs of $SHA failed"
  for id in $leg_ids; do
    if grep -qx "$id" <<<"$passed"; then
      summary "macOS leg $id skipped: a push run on $SHA already passed it"
    else
      run="${run:+$run }$id"
    fi
  done
  [ -z "$run" ] || summary "macOS legs without a push pass on $SHA: $run"
  if [ -n "$run" ]; then
    emit run-legs "$run"
    emit skip false
  else
    emit run-legs ""
    emit skip true
  fi
  exit 0
}

# push_legs <classifier> <legs helper>: walk the ancestors judging every leg on its own.
push_legs() {
  local relevance="$1" helper="$2" pending=($leg_ids) run="" proofs="" n=0 s rc out sel cand passed id
  while read -r s; do
    [ "$s" = "$SHA" ] && continue
    n=$((n + 1))
    rc=0
    out="$(bash "$helper" "$s" "$SHA" --legs "$(IFS=,; echo "${pending[*]}")" --known "${leg_ids// /,}" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
      run_macos "macos_relevance_legs.sh failed (exit $rc): $out"
    fi
    sel=($out)
    cand=()
    local next=()
    for id in "${pending[@]}"; do
      if in_list "$id" ${sel[@]+"${sel[@]}"}; then run="${run:+$run }$id"; else cand+=("$id"); fi
    done
    if [ "${#cand[@]}" -gt 0 ]; then
      wait_or_run "$s"
      rc=0
      passed="$(passed_legs "$s")" || rc=$?
      [ "$rc" -eq 0 ] || run_macos "listing the runs of ancestor ${s:0:12} failed"
      for id in "${cand[@]}"; do
        if grep -qx "$id" <<<"$passed"; then proofs="${proofs}${id} ${s}"$'\n'; else next+=("$id"); fi
      done
    fi
    pending=(${next[@]+"${next[@]}"})
    [ "${#pending[@]}" -gt 0 ] || break
  done < <(git rev-list --first-parent --max-count="$((max + 1))" "$SHA")
  if [ "${#pending[@]}" -gt 0 ]; then
    summary "macOS legs ${pending[*]}: no ancestor within $n commits passed them"
    run="${run:+$run }${pending[*]}"
  fi
  finish_legs "$run" "$proofs"
}

case "$EVENT" in
  schedule)
    if [ -n "$leg_ids" ]; then schedule_legs; fi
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
if [ -n "$leg_ids" ]; then
  helper="${MACOS_LEG_PATHS:-$(dirname "$relevance")/macos_relevance_legs.sh}"
  [ -f "$helper" ] || run_macos "$helper does not exist at this commit"
  push_legs "$relevance" "$helper"
fi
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
  wait_or_run "$s"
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
