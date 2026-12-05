#!/usr/bin/env bash
# Opens the floor pull request after a rules_dart release (RELEASING.md step 7): sets the
# rules_flutter floor on ai_rules_dart to the released version with `floor set`, commits it
# on a branch, refuses unless `floor verify` says the commit is exactly that change, pushes
# the branch, opens the pull request and dispatches Flutter CI on the branch. It never merges.
#
#   floor_pr.sh [--dry-run] <version|tag>      e.g. 0.41.0, v0.41.0 or rules_dart-v0.41.0
#
# Idempotent: it does nothing, and says so, when main already has that floor (or a newer
# one), when a pull request from the branch is open, and it reuses an existing branch.
# --dry-run does everything up to the push, leaves nothing on the remote, and prints what
# it would do.
#
# Why Flutter CI is dispatched: a pull request opened with GITHUB_TOKEN starts no
# `pull_request` workflow (GitHub's rule against recursive runs), and neither does the push
# of its branch. A `workflow_dispatch` is allowed, and a run on the branch's head sha is
# shown on the pull request. Flutter Full is not dispatched: the merge commit's push to main
# runs it, and a floor commit is macOS-inert (macos_relevance.sh).
#
# Env: REPO (owner/name), GH_TOKEN. Optional: FLOOR_TOOL (the release tool's command, default
#      `bazel run //release:release --`, run in rules_dart/tools), FLOOR_BASE (default main),
#      GITHUB_STEP_SUMMARY.
set -o errexit -o nounset -o pipefail
export LC_ALL=C

die() {
  echo "floor_pr: $*" >&2
  exit 1
}
note() {
  echo "floor_pr: $*"
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "- $*" >>"$GITHUB_STEP_SUMMARY"
}

dry=false
version=""
for a in "$@"; do
  case "$a" in
    --dry-run) dry=true ;;
    -*) die "unknown option $a (usage: floor_pr.sh [--dry-run] <version>)" ;;
    *) [ -z "$version" ] || die "one version only"; version="$a" ;;
  esac
done
version="${version#rules_dart-}"
version="${version#v}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "the version must look like 1.2.3, got '$version'"
: "${REPO:?floor_pr: REPO is required}"

repo="$(git rev-parse --show-toplevel)" || die "not inside a git checkout"
branch="release/floor-$version"
baseref="${FLOOR_BASE:-main}"
read -r -a tool <<<"${FLOOR_TOOL:-bazel run --ui_event_filters=-info --noshow_progress --show_result=0 //release:release --}"
floor_tool() { (cd "$repo/rules_dart/tools" && "${tool[@]}" "$@"); }

[ -z "$(git -C "$repo" status --porcelain)" ] || die "the checkout has uncommitted changes"
git -C "$repo" fetch -q origin "$baseref" || die "git fetch origin $baseref failed"
base="$(git -C "$repo" rev-parse "origin/$baseref")"
git -C "$repo" checkout -q --detach "$base"

# The release must exist and be published: flutter-tag.yaml refuses a floor without one.
state="$(gh release view "rules_dart-v$version" --repo "$REPO" --json isDraft --jq '.isDraft')" ||
  die "no release rules_dart-v$version in $REPO (gh release view failed)"
[ "$state" = false ] || die "release rules_dart-v$version is a draft"

current="$(floor_tool floor check --root="$repo")" ||
  die "floor check fails on $baseref ($base): the floor is inconsistent there, fix it first"
if [ "$current" = "$version" ]; then
  note "main already requires ai_rules_dart $version: nothing to do"
  exit 0
fi
if [ "$(printf '%s\n%s\n' "$current" "$version" | sort -V | tail -n 1)" = "$current" ]; then
  note "main requires ai_rules_dart $current, newer than $version: nothing to do"
  exit 0
fi
open_pr="$(gh pr list --repo "$REPO" --head "$branch" --state open --json url --jq '.[0].url // empty')" ||
  die "gh pr list failed"
if [ -n "$open_pr" ]; then
  note "the floor pull request for $version is already open ($open_pr): nothing to do"
  exit 0
fi

reused=false
if git -C "$repo" ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
  git -C "$repo" fetch -q origin "$branch" || die "git fetch origin $branch failed"
  head="$(git -C "$repo" rev-parse FETCH_HEAD)"
  reused=true
  note "branch $branch exists without a pull request: checking it ($head)"
else
  git -C "$repo" checkout -q -b "$branch"
  floor_tool floor set "$version" --root="$repo" || die "floor set $version failed"
  git -C "$repo" add -A rules_flutter
  git -C "$repo" -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit -q -F - <<MSG
chore(flutter): require ai_rules_dart $version

rules_flutter takes the floor of its ai_rules_dart dependency to the release
rules_dart-v$version. Written by \`floor set $version\`, as RELEASING.md step 7
prescribes, by the floor pull request automation.

Changelog: Requires \`ai_rules_dart\` $version or newer
MSG
  head="$(git -C "$repo" rev-parse HEAD)"
fi

verdict="$(floor_tool floor verify --base="$base" --head="$head" "$version" --root="$repo")" ||
  die "refusing: $head is not exactly the floor change (floor verify failed; nothing was pushed)"
files="$(git -C "$repo" diff --name-only "$base" "$head" | wc -l | tr -d ' ')"
note "verdict: $verdict ($files files, $base..$head)"

if [ "$dry" = true ]; then
  note "dry run: would push $branch, open the pull request and dispatch flutter-ci.yaml on it"
  exit 0
fi

if [ "$reused" = false ]; then
  git -C "$repo" push -q origin "$head:refs/heads/$branch" || die "git push of $branch failed"
fi
body="$(mktemp)"
trap 'rm -f "$body"' EXIT
cat >"$body" <<MSG
Moves the \`ai_rules_dart\` floor of rules_flutter to $version, the release \`rules_dart-v$version\`.
Opened by the release workflow; nothing merges it but a person.

Verdict of \`floor verify\`: this diff is exactly what \`floor set $version\` writes on \`$baseref\` ($files files, same bytes), nothing else.

Flutter CI is dispatched on this branch by the workflow (a pull request opened with the workflow token starts no CI of its own). Merge when it is green; \`rules_flutter\` is then cut from the merge commit (RELEASING.md, "Release \`rules_flutter\`").
MSG
rc=0
if url="$(gh pr create --repo "$REPO" --base "$baseref" --head "$branch" \
  --title "chore(flutter): require ai_rules_dart $version" --body-file "$body")"; then
  note "opened $url"
else
  echo "floor_pr: gh pr create failed. If the message says Actions may not create pull requests, turn on" \
    "Settings > Actions > General > 'Allow GitHub Actions to create and approve pull requests'," \
    "or open it by hand: https://github.com/$REPO/compare/$baseref...$branch?expand=1" >&2
  note "the branch $branch is pushed but no pull request was opened (see the log)"
  rc=1
fi
if gh workflow run flutter-ci.yaml --repo "$REPO" --ref "$branch"; then
  note "dispatched flutter-ci.yaml on $branch"
else
  echo "floor_pr: dispatching flutter-ci.yaml on $branch failed" >&2
  rc=1
fi
exit "$rc"
