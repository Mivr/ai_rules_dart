#!/usr/bin/env bash
# The `changes` job of dart-ci.yaml and flutter-ci.yaml, on a push to main: may this module's jobs
# be skipped because the commit is already proven?
#
# Writes to $GITHUB_OUTPUT: `skip=true|false`; `proof-of=<sha>` (rule 1) or `proof-run=<url>`
# (rule 2) when it skips; `inert-since-green=true|false` (rule 1 alone: a same-tree match proves
# nothing for a job no pull request runs, e.g. the Dart `flake-sweep`, and saves none of the disk
# caches that only main's Flutter legs write); and, with PUSH_SKIP_LINT=1,
# `lint=` and `ops=` (the other answers of dart-ci's `changes` job). Every skip writes its proof to
# $GITHUB_STEP_SUMMARY. Never exits non-zero for "run": every doubt (shallow checkout, API failure,
# classifier error, no proof within the bound) says so on stderr and answers `skip=false`.
# Only a usage error fails the step.
#
# Two proofs, either is enough; anything else runs everything:
#   1. INERT SINCE GREEN. Walk main's first-parent history (at most PUSH_SKIP_ANCESTORS, default 50)
#      from the newest ancestor S0 whose push run of this workflow passed the module's PROOF_JOB for
#      real (a run that skipped its jobs is not a proof, so a chain of skips never drifts). The WHOLE
#      diff S0..HEAD is classified by `.github/ci_scope.sh` as it is AT S0, which the pushed commits
#      cannot have edited. The walk stops at the first relevant diff.
#   2. SAME TREE AS A PASSED PULL REQUEST RUN. A successful `pull_request` run of this workflow
#      from a branch of this repository (a fork could record any tree)
#      whose PROOF_JOB passed, and whose `changes` job recorded (in the name of its `tested-tree`
#      step) the tree hash of the merge commit it checked out, equal to this commit's tree. Trees
#      only: never a branch or a commit name. Two pull requests merged in turn make a tree no run
#      tested, so it runs.
# CACHE KEYS: a diff that changes a file hashed into the module's cache keys (PUSH_SKIP_CACHE_KEYS,
# one `case` pattern per line) never skips: main alone saves those caches. Rule 2 checks the
# commit's own diff (HEAD^1..HEAD).
#
# Env: MODULE (dart|flutter), WORKFLOW (e.g. dart-ci.yaml), PROOF_JOB (name prefix of the module's
#      job whose success means it ran), EVENT, SHA, REPO, GH_TOKEN. Optional: PUSH_SKIP_CACHE_KEYS,
#      PUSH_SKIP_ANCESTORS, PUSH_SKIP_PR_RUNS (pull request runs to read, default 30),
#      PUSH_SKIP_LINT=1 with OPS_RE (the ops pattern).
set -o errexit -o nounset -o pipefail

: "${MODULE:?push_skip: MODULE is required}"
: "${WORKFLOW:?push_skip: WORKFLOW is required}"
: "${PROOF_JOB:?push_skip: PROOF_JOB is required}"
: "${EVENT:?push_skip: EVENT is required}"
: "${SHA:?push_skip: SHA is required}"
: "${REPO:?push_skip: REPO is required}"
lint_mode="${PUSH_SKIP_LINT:-}"
cache_keys="${PUSH_SKIP_CACHE_KEYS:-}"
[ -z "$lint_mode" ] || : "${OPS_RE:?push_skip: OPS_RE is required with PUSH_SKIP_LINT}"
max="${PUSH_SKIP_ANCESTORS:-50}"
pr_runs="${PUSH_SKIP_PR_RUNS:-30}"
server="${GITHUB_SERVER_URL:-https://github.com}"

emit() {
  echo "$1=$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1=$2" >>"$GITHUB_OUTPUT"; fi
}
summary() {
  echo "push_skip: $1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >>"$GITHUB_STEP_SUMMARY"; fi
}
run_all() { # run_all <why> [inert-since-green]
  summary "$MODULE jobs run: $1"
  emit skip false
  emit inert-since-green false
  if [ -n "$lint_mode" ]; then
    emit lint true
    emit ops true
  fi
  exit 0
}
doubt() { run_all "$1"; }

case "$EVENT" in
  push) ;;
  *) run_all "a $EVENT run always runs everything" ;;
esac
git rev-parse --git-dir >/dev/null 2>&1 || run_all "no git checkout (the changes job needs fetch-depth: 0)"
[ "$(git rev-parse --is-shallow-repository)" = false ] || run_all "the checkout is shallow (the changes job needs fetch-depth: 0)"

# proof_job_passed <run id>: the run's PROOF_JOB jobs exist and all succeeded (rc 2: API failure).
proof_job_passed() {
  local jobs
  jobs="$(gh run view "$1" --repo "$REPO" --json jobs)" || return 2
  jq -e --arg p "$PROOF_JOB" '[.jobs[] | select(.name | startswith($p))] | length > 0 and all(.conclusion == "success")' <<<"$jobs" >/dev/null
}

# runs_of <event> <extra gh args...>: ids of successful runs of the workflow, newest first.
# Push runs must be on main; a partial dispatch never reaches here (the events differ).
list_runs() {
  local event="$1"
  shift
  gh run list --repo "$REPO" --workflow "$WORKFLOW" --event "$event" --status success "$@" \
    --json databaseId,headBranch,conclusion \
    --jq '.[] | select(.conclusion == "success" and (if "'"$event"'" == "push" then .headBranch == "main" else true end)) | .databaseId'
}

# passing_push_run <commit>: id of a push run on main at <commit> whose PROOF_JOB passed.
passing_push_run() {
  local ids id rc
  ids="$(list_runs push --commit "$1" --limit 20)" || return 2
  for id in $ids; do
    rc=0
    proof_job_passed "$id" || rc=$?
    if [ "$rc" -eq 0 ]; then echo "$id"; return 0; fi
    if [ "$rc" -eq 2 ]; then return 2; fi
  done
}

# touches_cache_key <paths>: first path matching a PUSH_SKIP_CACHE_KEYS pattern.
touches_cache_key() {
  local p pat
  [ -n "$cache_keys" ] || return 1
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    while IFS= read -r pat; do
      [ -n "$pat" ] || continue
      # shellcheck disable=SC2254
      case "$p" in $pat) echo "$p"; return 0 ;; esac
    done <<<"$cache_keys"
  done <<<"$1"
  return 1
}

# classify <scope script> <module> <paths>: the verdict on stdout, the exit code of ci_scope.sh.
classify() {
  printf '%s\n' "$3" | bash "$1" "$2"
}

# finish_skip <how> <proof text> <paths for lint/ops, or "" for none>
finish_skip() {
  # `skip=true` is written last: a doubt below must leave `skip=false` as the only answer.
  local lint=false ops=false
  if [ -n "$lint_mode" ]; then
    if [ "$1" = inert ]; then
      local rc=0
      classify "$scope" lint "$files" >/dev/null || rc=$?
      case "$rc" in 0) ;; 1) lint=true ;; *) doubt "ci_scope.sh lint failed (exit $rc)" ;; esac
      if printf '%s\n' "$files" | grep -Eq "$OPS_RE"; then ops=true; fi
    fi
    emit lint "$lint"
    emit ops "$ops"
  fi
  emit inert-since-green "$([ "$1" = inert ] && echo true || echo false)"
  emit skip true
  exit 0
}

head_tree="$(git rev-parse "$SHA^{tree}")" || doubt "cannot read the tree of $SHA"
scope="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/push_skip_ci_scope.$$.sh"
trap 'rm -f "$scope"' EXIT
files=""

# ---- Rule 1: inert since green ----
proof1=""
why1=""
n=0
while read -r s; do
  [ "$s" = "$SHA" ] && continue
  n=$((n + 1))
  # The classifier of the ancestor under test, never this push's own copy.
  git show "$s:.github/ci_scope.sh" >"$scope" 2>/dev/null || { echo "push_skip: ${s:0:12} has no .github/ci_scope.sh"; break; }
  paths="$(git diff --no-renames --name-only "$s" "$SHA")" || doubt "git diff ${s:0:12} $SHA failed"
  if [ -n "$paths" ]; then
    rc=0
    classify "$scope" "$MODULE" "$paths" >/dev/null || rc=$?
    case "$rc" in
      0) ;;
      1) why1="the diff from ${s:0:12} to ${SHA:0:12} is relevant"; echo "push_skip: $why1"; break ;;
      *) doubt "ci_scope.sh failed (exit $rc) at ${s:0:12}" ;;
    esac
  fi
  rc=0
  id="$(passing_push_run "$s")" || rc=$?
  [ "$rc" -eq 0 ] || doubt "listing the runs of ancestor ${s:0:12} failed"
  if [ -n "$id" ]; then
    proof1="$s $id"
    files="$paths"
    break
  fi
done < <(git rev-list --first-parent --max-count="$((max + 1))" "$SHA")

if [ -n "$proof1" ]; then
  read -r s id <<<"$proof1"
  if [ -n "$files" ] && key="$(touches_cache_key "$files")"; then
    # The cache keys changed: main's run must run and save the new caches.
    summary "$MODULE jobs run: $key changed since ${s:0:12} and is hashed into a cache key (only main saves it)"
    emit skip false
    emit inert-since-green false
    if [ -n "$lint_mode" ]; then emit lint true; emit ops true; fi
    exit 0
  fi
  summary "$MODULE jobs skipped, proof-of: $s ($server/$REPO/actions/runs/$id passed $PROOF_JOB there; the diff to $SHA is inert, $n commits back; the nightly still runs everything)"
  emit proof-of "$s"
  # An empty diff is the same tree: nothing is relevant to lint or ops.
  if [ -z "$files" ]; then
    emit inert-since-green true
    emit skip true
    if [ -n "$lint_mode" ]; then emit lint false; emit ops false; fi
    exit 0
  fi
  finish_skip inert
fi

# ---- Rule 2: the same tree as a passed pull request run ----
parent="$(git rev-parse -q --verify "$SHA^1" 2>/dev/null)" || run_all "no first parent and no proof within $n commits"
own="$(git diff --no-renames --name-only "$parent" "$SHA")" || doubt "git diff of $SHA failed"
if key="$(touches_cache_key "$own")"; then
  run_all "$key changed in this commit and is hashed into a cache key (only main saves it)"
fi
ids="$(list_runs pull_request --limit "$pr_runs")" || doubt "listing the pull request runs failed"
for id in $ids; do
  jobs="$(gh run view "$id" --repo "$REPO" --json jobs)" || doubt "reading pull request run $id failed"
  # Any job: only a `changes` job has the step, and the two workflows name that job differently.
  tree="$(jq -r '[.jobs[] | .steps[]? | select((.name | startswith("tested-tree ")) and .conclusion == "success") | .name | ltrimstr("tested-tree ")] | first // empty' <<<"$jobs")"
  [ -n "$tree" ] && [ "$tree" = "$head_tree" ] || continue
  rc=0
  proof_job_passed "$id" || rc=$?
  [ "$rc" -ne 2 ] || doubt "reading pull request run $id failed"
  [ "$rc" -eq 0 ] || continue
  # A fork edits the workflow its own run uses, so it can record any tree: only this repository's
  # branches are a proof.
  from="$(gh api "repos/$REPO/actions/runs/$id" --jq '.head_repository.full_name')" || doubt "reading pull request run $id failed"
  [ "$from" = "$REPO" ] || { echo "push_skip: run $id is from ${from:-an unknown repository}, not a proof"; continue; }
  summary "$MODULE jobs skipped, proof-of tree $head_tree: pull request run $server/$REPO/actions/runs/$id tested this exact tree and passed $PROOF_JOB (the nightly still runs everything)"
  emit proof-run "$server/$REPO/actions/runs/$id"
  finish_skip tree
done
run_all "${why1:-no ancestor within $n commits is green and inert}, and no pull request run tested tree $head_tree"
