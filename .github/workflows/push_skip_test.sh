#!/usr/bin/env bash
# Tests push_skip.sh (the `changes` jobs of dart-ci.yaml and flutter-ci.yaml, on a push to main)
# against a fake `gh` on PATH and a real git repository whose `.github/ci_scope.sh` is the
# repository's own classifier. Offline, seconds.
set -o errexit -o nounset -o pipefail
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/push_skip.sh"
classifier="$(cd "$here/.." && pwd)/ci_scope.sh"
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

# Fake gh. `run list --event E [--commit C]` applies the --jq filter to data/list.E[.C] (default
# []); `run view ID` prints data/jobs.ID (exit 1 when absent); data/fail makes every call fail.
cat >"$work/bin/gh" <<'FAKE'
#!/usr/bin/env bash
set -o errexit -o nounset -o pipefail
d="$FAKE_DATA"
[ ! -f "$d/fail" ] || { echo "gh: boom" >&2; exit 1; }
echo "$*" >>"$d/calls"
if [ "$1" = api ]; then cat "$d/from" 2>/dev/null || echo o/r; exit 0; fi
commit="" jq_expr="" id="" event=""
[ "$1 $2" = "run list" ] || [ "$1 $2" = "run view" ] || { echo "fake gh: $*" >&2; exit 2; }
verb="$2"
shift 2
[ "$verb" = view ] && { id="$1"; shift; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --commit) commit="$2"; shift 2 ;;
    --event) event="$2"; shift 2 ;;
    --jq) jq_expr="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [ "$verb" = view ]; then cat "$d/jobs.$id"; else
  f="$d/list.$event${commit:+.$commit}"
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
mkdir -p "$repo/.github"
cp "$classifier" "$repo/.github/ci_scope.sh"
commit_at() { # commit_at <path> <content>: prints the sha
  mkdir -p "$repo/$(dirname "$1")"
  printf '%s\n' "$2" >"$repo/$1"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "$1"
  git -C "$repo" rev-parse HEAD
}
tree_of() { git -C "$repo" rev-parse "$1^{tree}"; }
# green <sha> <run id> [job conclusion]: a push run on main of <sha> whose test job ran.
green() {
  printf '[{"databaseId": %s, "headBranch": "main", "conclusion": "success"}]\n' "$2" >"$work/data/list.push.$1"
  printf '{"jobs": [{"name": "changes", "conclusion": "success"}, {"name": "test (ubuntu-latest, shard 1)", "conclusion": "%s"}]}\n' "${3:-success}" >"$work/data/jobs.$2"
}
# green_skipped <sha> <run id>: a push run that passed with every module job skipped.
green_skipped() {
  printf '[{"databaseId": %s, "headBranch": "main", "conclusion": "success"}]\n' "$2" >"$work/data/list.push.$1"
  printf '{"jobs": [{"name": "changes", "conclusion": "success"}, {"name": "test (ubuntu-latest, shard 1)", "conclusion": "skipped"}]}\n' >"$work/data/jobs.$2"
}
# pr_run <tree> <run id> [test conclusion] [tree step conclusion]: a successful pull request run.
pr_run() {
  printf '[{"databaseId": %s, "headBranch": "claude/x", "conclusion": "success"}]\n' "$2" >"$work/data/list.pull_request"
  printf '{"jobs": [{"name": "changes (does Windows need to run?)", "conclusion": "success", "steps": [{"name": "tested-tree %s", "conclusion": "%s"}]}, {"name": "test (windows-latest, shard 1)", "conclusion": "%s"}]}\n' "$1" "${4:-success}" "${3:-success}" >"$work/data/jobs.$2"
}

c0="$(commit_at rules_dart/dart/defs.bzl a)"      # relevant
c1="$(commit_at README.md b)"                       # inert
c2="$(commit_at rules_flutter/docs/x.txt c)"        # inert for dart
c3="$(commit_at rules_dart/dart/private/x.bzl d)"   # relevant
c4="$(commit_at README.md e)"                       # inert
c5="$(commit_at LICENSE f)"                        # inert
c6="$(commit_at rules_dart/MODULE.bazel g)"         # a cache-key file

# case_ <name> <want skip> <want text in summary> <sha> <event> [VAR=value...]; sets $out, $sum.
out="$work/out" sum="$work/sum"
case_() {
  local name="$1" skip="$2" text="$3" sha="$4" event="$5" rc=0
  shift 5
  : >"$out"
  : >"$sum"
  (cd "$repo" && env MODULE=dart WORKFLOW=dart-ci.yaml PROOF_JOB='test (' EVENT="$event" SHA="$sha" REPO=o/r \
    GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$sum" "$@" bash "$script" >"$work/log" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    bad "$name: exit $rc: $(cat "$work/log")"
  elif ! grep -qx "skip=$skip" "$out"; then
    bad "$name: want skip=$skip, got $(tr '\n' ' ' <"$out") / $(cat "$sum")"
  elif ! grep -qF -- "$text" "$sum"; then
    bad "$name: summary lacks '$text': $(cat "$sum")"
  else ok; fi
}
want_out() { # want_out <name> <line>
  if grep -qx -- "$2" "$out"; then ok; else bad "$1: output lacks '$2': $(tr '\n' ' ' <"$out")"; fi
}
reset() { rm -f "$work"/data/list.* "$work"/data/jobs.* "$work/data/fail" "$work/data/from"; }

# 1. Inert since green: skip, the proof commit in the summary and the output.
reset
green "$c1" 11
case_ inert_since_green true "proof-of: $c1" "$c2" push
want_out inert_since_green_output "proof-of=$c1"
want_out inert_since_green_sweep "inert-since-green=true"
# The summary links the run.
grep -qF "o/r/actions/runs/11" "$sum" && ok || bad "summary lacks the run link"
# 2. Relevant since green: run. 3. Green three pushes back with a relevant change (c3) in the middle:
# the whole diff is classified, not the last commit.
reset
green "$c2" 12
case_ relevant_since_green false "the diff from" "$c4" push
reset
green "$c2" 14
case_ relevant_in_the_middle_runs false "the diff from" "$c5" push
# 4. Same tree as a passed pull request run: skip, with the run's link.
reset
pr_run "$(tree_of "$c5")" 21
case_ same_tree_as_pr_run true "actions/runs/21" "$c5" push
want_out same_tree_output "proof-run=https://github.com/o/r/actions/runs/21"
want_out same_tree_no_sweep_proof "inert-since-green=false"
# 5. Same tree but the PR run's test job failed, was skipped, or the tree step failed: run.
reset
pr_run "$(tree_of "$c5")" 22 failure
case_ same_tree_failed_job false "no pull request run tested tree" "$c5" push
reset
pr_run "$(tree_of "$c5")" 23 skipped
case_ same_tree_skipped_job false "no pull request run tested tree" "$c5" push
reset
pr_run "$(tree_of "$c5")" 24 success failure
case_ same_tree_unrecorded false "no pull request run tested tree" "$c5" push
# The same tree from a fork's run (its workflow is the fork's own): no proof.
reset
pr_run "$(tree_of "$c5")" 25
echo fork/r >"$work/data/from"
case_ same_tree_from_a_fork false "no pull request run tested tree" "$c5" push
# The same proof with the job names each workflow really has: its `changes` job, and the first job its
# PROOF_JOB names (`name:` up to the first expression, which is what a run shows before the matrix values).
job_name() { # job_name <workflow> <job id>
  awk -v j="  $2:" '$0 == j { on = 1; next } /^  [A-Za-z0-9_-]+:$/ { on = 0 } on && /^    name: / { sub(/^    name: /, ""); print; exit }' "$here/$1"
}
for spec in dart:dart-ci.yaml flutter:flutter-ci.yaml; do
  mod="${spec%%:*}" wf="${spec#*:}"
  changes="$(job_name "$wf" changes)"
  proof="$(sed -n "s/.*PROOF_JOB='\([^']*\)'.*/\1/p" "$here/$wf" | head -n 1)"
  real="$(grep -E '^    name: ' "$here/$wf" | sed 's/^    name: //' | grep -F -m1 -- "$proof" || true)"
  case "$real" in "$proof"*) ok ;; *) bad "$wf: no job is named '$proof...' (PROOF_JOB)" ;; esac
  [ -n "$changes" ] || bad "$wf: the changes job has no name"
  reset
  printf '[{"databaseId": 40, "headBranch": "claude/x", "conclusion": "success"}]\n' >"$work/data/list.pull_request"
  jq -n --arg c "$changes" --arg t "tested-tree $(tree_of "$c3")" --arg p "${real%%\$*}" \
    '{jobs: [{name: $c, conclusion: "success", steps: [{name: $t, conclusion: "success"}]}, {name: $p, conclusion: "success"}]}' >"$work/data/jobs.40"
  case_ "same_tree_real_names_$mod" true "actions/runs/40" "$c3" push MODULE="$mod" WORKFLOW="$wf" PROOF_JOB="$proof"
done
# A run of another workflow is not listed by `--workflow`, so no data: run.
reset
case_ same_tree_other_workflow false "no pull request run tested tree" "$c5" push
# 6. Two PRs merged one after the other: the tree is one neither tested.
reset
pr_run "$(tree_of "$c4")" 25
case_ merged_in_turn_untested_tree false "no pull request run tested tree" "$c5" push
# 7. No green commit within the bound.
reset
green "$c1" 26
case_ no_green_within_bound false "no ancestor within 1 commits" "$c5" push PUSH_SKIP_ANCESTORS=1
# 8. gh failure, shallow checkout, non-push events.
reset
green "$c1" 27
touch "$work/data/fail"
case_ gh_failure false "failed" "$c2" push
reset
green "$c1" 28
for ev in workflow_dispatch schedule pull_request; do
  case_ "event_$ev" false "a $ev run always runs everything" "$c2" "$ev"
done
shallow="$work/shallow"
git clone -q --depth 1 "file://$repo" "$shallow"
: >"$out"
: >"$sum"
(cd "$shallow" && env MODULE=dart WORKFLOW=dart-ci.yaml PROOF_JOB='test (' EVENT=push SHA="$c5" REPO=o/r \
  GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$sum" bash "$script" >"$work/log" 2>&1)
if grep -qx skip=false "$out" && grep -q shallow "$sum"; then ok; else bad "shallow checkout: $(cat "$sum")"; fi
# 9. A changed cache-key file runs the module, by either proof.
reset
green "$c5" 29
CK='rules_dart/MODULE.bazel
rules_dart/MODULE.bazel.lock'
case_ cache_key_changed_since_green false "hashed into a cache key" "$c6" push PUSH_SKIP_CACHE_KEYS="$CK"
reset
pr_run "$(tree_of "$c6")" 30
case_ cache_key_changed_same_tree false "hashed into a cache key" "$c6" push PUSH_SKIP_CACHE_KEYS="$CK"
# 10. The classifier is the proof commit's, never the pushed commits' own copy.
reset
cp "$repo/.github/ci_scope.sh" "$work/ci_scope.orig"
green "$c6" 31
printf '#!/usr/bin/env bash\necho inert\nexit 0\n' >"$repo/.github/ci_scope.sh"
git -C "$repo" add -A
git -C "$repo" commit -q -m "classifier calls everything inert"
cx="$(git -C "$repo" rev-parse HEAD)"
case_ edited_classifier_still_runs false "the diff from" "$cx" push
# 11. A green run that itself skipped its jobs is no proof (the walk goes past it).
reset
green_skipped "$c4" 32
case_ skipped_run_is_no_proof false "no ancestor" "$c5" push PUSH_SKIP_ANCESTORS=2
# The chain: the skipped run is passed over, an older real run proves an inert diff.
cp "$work/ci_scope.orig" "$repo/.github/ci_scope.sh"
c7="$(commit_at README.md h)"
reset
green "$c7" 34
c8="$(commit_at README.md i)"
green_skipped "$c8" 35
c9="$(commit_at README.md j)"
case_ chain_past_skipped_run true "proof-of: $c7" "$c9" push
# Lint and ops answers with PUSH_SKIP_LINT: an inert diff for dart that the lint reads.
c10="$(commit_at rules_flutter/flutter/x.bzl k)"   # inert for dart, relevant for lint
reset
green "$c9" 36
case_ lint_relevant_since_green true "proof-of: $c9" "$c10" push PUSH_SKIP_LINT=1 OPS_RE='^ops/ci-runner/'
want_out lint_output "lint=true"
want_out ops_output "ops=false"
c11="$(commit_at README.md l)"
reset
green "$c10" 37
case_ lint_inert true "proof-of: $c10" "$c11" push PUSH_SKIP_LINT=1 OPS_RE='^ops/ci-runner/'
want_out lint_inert_output "lint=false"
# A push needs the whole history. In an expression 0 is false, so `x && 0 || 2` is always 2.
for wf in dart-ci.yaml flutter-ci.yaml; do
  depth="$(awk '$0 == "  changes:" { on = 1; next } /^  [A-Za-z0-9_-]+:$/ { on = 0 } on && /fetch-depth:/ { print; exit }' "$here/$wf")"
  case "$depth" in
    *"github.event_name == 'pull_request' && 2 || 0 }}"*) ok ;;
    *) bad "$wf: the changes job must check out a push in full, got: $depth" ;;
  esac
done
# The two legs that save main's disk caches run on the `caches` output, and only an inert diff stops them.
flutter_ci="$here/flutter-ci.yaml"
for leg in $(awk '/^  [a-z0-9-]+:$/ { job = $1; sub(":", "", job) } /actions\/disk-cache-save$/ { print job }' "$flutter_ci"); do
  if awk -v j="  $leg:" '$0 == j { on = 1; next } /^  [a-z0-9-]+:$/ { on = 0 } on && /^    if:/' "$flutter_ci" | grep -qF "needs.changes.outputs.caches == 'true'"; then ok; else bad "caches: $leg saves a disk cache but does not run on the caches output"; fi
done
# Run answers lint and ops true.
reset
case_ run_all_lint false "no ancestor" "$c11" push PUSH_SKIP_LINT=1 OPS_RE='^x' PUSH_SKIP_ANCESTORS=1
want_out run_all_lint_out "lint=true"
want_out run_all_ops_out "ops=true"

# The cache-key lists in the workflows are exactly the files their `hashFiles` calls name.
repo_root="$(cd "$here/../.." && pwd)"
for wf in dart-ci flutter-ci; do
  f="$here/$wf.yaml"
  hashed="$(grep -o "hashFiles([^)]*)" "$f" | grep -o "'[^']*'" | tr -d "'" | sort -u)"
  listed="$(awk '/PUSH_SKIP_CACHE_KEYS: \|/ {on=1; next} on && /^ *[A-Za-z_]+:/ {on=0} on {gsub(/^ +/, ""); if (NF) print}' "$f" | sort -u)"
  if [ -n "$hashed" ] && [ "$hashed" = "$listed" ]; then ok; else
    bad "$wf.yaml: PUSH_SKIP_CACHE_KEYS differs from the hashFiles arguments. hashFiles: $(echo "$hashed" | wc -l) files, listed: $(echo "$listed" | wc -l)"
  fi
done
: "$repo_root"

# A doubt after the module's own verdict leaves skip=false as the only answer: the classifier calls the
# diff inert for dart and fails for lint.
d0="$(commit_at .github/ci_scope.sh 'cat >/dev/null; [ "$1" != lint ] || exit 2; echo inert')"
green "$d0" 900
d1="$(commit_at README.md late)"
case_ late_doubt false "ci_scope.sh lint failed" "$d1" push PUSH_SKIP_LINT=1 OPS_RE='^x'
if grep -qx 'skip=true' "$out"; then bad "late_doubt: skip=true left behind"; else ok; fi
echo "push_skip_test: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
