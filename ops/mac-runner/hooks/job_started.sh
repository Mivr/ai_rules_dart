#!/bin/bash
# Only trusted code runs here: main's copy of a workflow (main takes only reviewed, green
# pull requests). Not a tag's: the repository has no tag ruleset, so any token that can
# push could tag unreviewed code (release-gate runs on tags stay on hosted macOS). Every
# same-repository branch, an agent's included, runs its own copy of each workflow at
# `pull_request` time, before any review, and could name this runner's labels; a dispatch
# on a branch runs that branch's copy too. GITHUB_WORKFLOW_REF names the workflow file
# and the ref it was read from (the caller's, for a reusable workflow), split at its FIRST `@`:
# a workflow file path holds no `@`, a branch name may (`x@refs/heads/main`), so the ref must
# equal refs/heads/main as a whole, never match a pattern. To try a branch here, put its exact
# ref in allow-refs beside this hook (one per line, `#` comments, e.g. `refs/heads/ci/my-branch`),
# and take it out after.
wf="${GITHUB_WORKFLOW_REF:-}"
file="${wf%%@*}"
ref="${wf#*@}"
trusted=false
if [ -n "$wf" ] && [ "$file" != "$wf" ]; then
  case "$file" in
    "$GITHUB_REPOSITORY"/.github/workflows/*) [ "$ref" = refs/heads/main ] && trusted=true ;;
  esac
  allow="$(dirname "$0")/allow-refs"
  if [ "$trusted" = false ] && [ -f "$allow" ]; then
    case "$file" in
      "$GITHUB_REPOSITORY"/.github/workflows/*)
        grep -qxF -- "$ref" <(grep -v '^#' "$allow") && { trusted=true; echo "job_started: $wf allowed by allow-refs"; } ;;
    esac
  fi
fi
[ "$trusted" = true ] || { echo "job_started: refusing ${wf:-a job with no GITHUB_WORKFLOW_REF} (event ${GITHUB_EVENT_NAME:-?}): only main's workflows run on this runner"; exit 1; }
# Everything a job writes lives on the SSD; without it mounted, run no job.
[ -d "$HOME" ] || { echo "job_started: $HOME is missing (is the SSD mounted?)"; exit 1; }
# setup-bazel rewrites ~/.bazelrc; start every job from an empty one anyway.
: > "$HOME/.bazelrc"
mkdir -p "$TMPDIR"
# Xcode keeps DerivedData where the account's Xcode settings say (the SSD), not
# under $HOME, and a job's stock `flutter build ios` (project "Runner") leaves
# Clang modules keyed by paths the next job reuses with other files. So an Xcode
# job starts without them. But every runner instance (and the person at the Mac)
# shares that one folder: deleted while another instance builds, it fails that
# build (#226: a dispatcher sweep on the second instance, every 2 minutes). Only
# the instance that takes Xcode jobs (label ai-rules-mac; install.sh writes
# owns-xcode beside this hook) cleans it, and never for a sweep, which runs no Xcode.
[ -f "$(dirname "$0")/owns-xcode" ] || exit 0
case "$file" in */agent-dispatch.yaml) exit 0 ;; esac
dd="$(defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation 2>/dev/null)"
[ -n "$dd" ] || dd="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory | awk '{print $2}')/Library/Developer/Xcode/DerivedData"
rm -rf "$dd/ModuleCache.noindex" "$dd"/Runner-* 2>/dev/null
exit 0
