#!/usr/bin/env bash
# Guards where the Dart flake sweep runs: not on pull requests, on pushes to main and on demand, with the
# nightly and tag 10x sweep of dart-full.yaml (the one the release gate reads) untouched, and `conclusion`
# tolerant of the job being skipped. Reads the workflow text; offline, seconds.
set -o errexit -o nounset -o pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ci="$here/dart-ci.yaml"
full="$here/dart-full.yaml"
fails=0
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
job() { # file, job name -> the job's block
  awk -v n="  $2:" '$0 == n {f=1; print; next} f && /^  [A-Za-z0-9_-]+:$/ {exit} f {print}' "$1"
}
sweep="$(job "$ci" flake-sweep)"
[ -n "$sweep" ] || bad "no flake-sweep job in dart-ci.yaml"
cond="$(grep -m1 '^    if:' <<<"$sweep" || true)"
grep -q "event_name == 'pull_request'" <<<"$cond" && bad "flake-sweep still runs on pull requests: $cond"
grep -q "event_name == 'push'" <<<"$cond" || bad "flake-sweep does not run on pushes to main: $cond"
grep -q "inputs.flake_sweep" <<<"$cond" || bad "flake-sweep has no on-demand input: $cond"
grep -q "needs.changes.outputs.sweep == 'true'" <<<"$cond" || bad "flake-sweep ignores the changes job: $cond"
grep -q '^      flake_sweep:$' "$ci" || bad "dart-ci.yaml has no flake_sweep dispatch input"
# `push` is limited to main, so the sweep runs there and nowhere else.
sed -n '/^  push:$/,/^  pull_request:$/p' "$ci" | grep -q 'branches: \[main\]' || bad "dart-ci.yaml push trigger is not limited to main"
# conclusion: needs the job, and fails only on failure or cancelled (a skipped sweep is not a failure).
concl="$(job "$ci" conclusion)"
grep -q '^      - flake-sweep$' <<<"$concl" || bad "conclusion does not need flake-sweep"
grep -q "contains(needs.\*.result, 'failure') || contains(needs.\*.result, 'cancelled')" <<<"$concl" || bad "conclusion no longer fails on failure/cancelled only"
grep -q "skipped" <<<"$concl" && bad "conclusion mentions skipped: a skipped sweep must pass it by not failing"
# The nightly and tag sweep of the Full workflow, which the release gate requires, is unchanged.
nightly="$(job "$full" flake-sweep-nightly)"
[ -n "$nightly" ] || bad "no flake-sweep-nightly job in dart-full.yaml"
grep -m1 '^    if:' <<<"$nightly" | grep -q "github.event_name == 'schedule'" || bad "flake-sweep-nightly lost its schedule trigger"
grep -m1 '^    if:' <<<"$nightly" | grep -q "github.ref_type == 'tag'" || bad "flake-sweep-nightly lost its tag trigger"
grep -q 'dart-ci.yaml dart-full.yaml' "$here/../../rules_dart/.github/workflows/release_gate.sh" || bad "release gate no longer judges the Dart CI and Full workflows"
# RELEASING.md says where the sweep runs and how to run it on a pull request.
grep -q 'flake_sweep' "$here/../../RELEASING.md" || bad "RELEASING.md does not describe the on-demand sweep"
if [ "$fails" -eq 0 ]; then echo "flake_sweep_scope_test: ok"; else echo "flake_sweep_scope_test: $fails failed"; exit 1; fi
