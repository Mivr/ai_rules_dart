#!/usr/bin/env bash
# Runs INSIDE the runner image (started by warm_cache.sh): checks out main and runs the workloads whose results the
# CI jobs reuse, with remote upload on (AIRD_CACHE_MODE=warm). CI-16.
#
# The workload lists are read from the workflows, so they follow the jobs: the folders of the `test (ubuntu,
# shard 1)` matrix leg of dart-ci.yaml, and the `--workspace=e2e/<name>` steps of the `e2e-linux-small` job of
# flutter-ci.yaml. One workspace that fails is reported and the others still run; the exit code is 1 then.
# Usage: warm_in_container.sh <checkout dir> <report dir>
set -uo pipefail
dir="${1:?usage: warm_in_container.sh <checkout dir> <report dir>}"
report="${2:?usage: warm_in_container.sh <checkout dir> <report dir>}"
mkdir -p "$report"
fail=0

folders="$(yq -r '.jobs.test.strategy.matrix.include[] | select(.os == "ubuntu-latest" and .shard == 1) | .folders' "$dir/.github/workflows/dart-ci.yaml")" \
    || { echo "warm: cannot read the shard 1 folders from dart-ci.yaml" >&2; exit 1; }
[ -n "$folders" ] || { echo "warm: dart-ci.yaml has no ubuntu shard 1 folder list" >&2; exit 1; }
workspaces="$(yq -r '.jobs.e2e-linux-small.steps[].run // ""' "$dir/.github/workflows/flutter-ci.yaml" | grep -o -- '--workspace=e2e/[A-Za-z0-9_]*' | sed 's/--workspace=//' | awk '!seen[$0]++')" \
    || { echo "warm: cannot read the e2e-linux-small workspaces from flutter-ci.yaml" >&2; exit 1; }

# --- rules_dart ---
AIRD_CACHE_MODE=warm "$dir/.github/scripts/ci_remote_cache.sh" rules_dart || exit 1
ws="$dir/rules_dart"
runner_base="$HOME/.aird-warm/_e2e_runner"
( cd "$ws/tools" && bazel --output_base="$runner_base" build //e2e_runner:e2e_runner ) > "$report/dart_e2e_runner.log" 2>&1 \
    || { echo "warm: building the e2e runner failed; see $report/dart_e2e_runner.log" >&2; exit 1; }
while IFS= read -r folder; do
    [ -n "$folder" ] || continue
    slug="$(printf '%s' "$folder" | tr '/.' '_')"
    echo "9.3.0" > "$ws/$folder/.bazelversion"
    if [ -f "$ws/$folder/e2e.yaml" ]; then
        ( cd "$ws/tools" && bazel --output_base="$runner_base" run //e2e_runner:e2e_runner -- --workspace="../$folder" --bazel=bazel )
    else
        ( cd "$ws/$folder" && bazel --output_base="$HOME/.aird-warm/$slug" test --test_output=errors //... )
    fi > "$report/dart_${slug}.log" 2>&1 || { echo "warm: rules_dart $folder FAILED (see $report/dart_${slug}.log)" >&2; fail=1; }
done <<< "$folders"
( cd "$ws/tools" && bazel --output_base="$runner_base" shutdown ) > /dev/null 2>&1 || echo "warm: bazel shutdown failed for the e2e runner server" >&2

# --- rules_flutter ---
AIRD_CACHE_MODE=warm "$dir/.github/scripts/ci_remote_cache.sh" rules_flutter || exit 1
ws="$dir/rules_flutter"
while IFS= read -r w; do
    [ -n "$w" ] || continue
    slug="$(printf '%s' "$w" | tr '/' '_')"
    ( cd "$ws" && bazel run //tools/e2e_runner -- --workspace="$w" --bazel=bazel ) > "$report/flutter_${slug}.log" 2>&1 \
        || { echo "warm: rules_flutter $w FAILED (see $report/flutter_${slug}.log)" >&2; fail=1; }
done <<< "$workspaces"
( cd "$ws" && bazel shutdown ) > /dev/null 2>&1 || echo "warm: bazel shutdown failed in rules_flutter" >&2

# --- rules_flutter Android legs (CI-AND3b): only what the jobs download and unpack ---
# `--nobuild` loads and analyses every target, which fetches and unpacks all the repositories of the workspace into the
# seed and builds nothing: the Android legs of a routed job start with these in the overlay of the seed, not cold.
android="$(yq -r '.jobs.e2e-linux-android.strategy.matrix.include[].workspaces' "$dir/.github/workflows/flutter-ci.yaml" | tr ' ' '\n' | awk 'NF && !seen[$0]++')" \
    || { echo "warm: cannot read the e2e-linux-android workspaces from flutter-ci.yaml" >&2; exit 1; }
[ -n "$android" ] || { echo "warm: flutter-ci.yaml has no e2e-linux-android workspaces" >&2; exit 1; }
while IFS= read -r w; do
    [ -n "$w" ] || continue
    # android_model_red has targets that fail in analysis on purpose (its e2e.yaml expects it). For it, --keep_going loads
    # and fetches what the other targets need, and rc 1 counts as a failure only when the log shows a fetch error.
    keep=(); [ "$w" = android_model_red ] && keep=(--keep_going)
    wlog="$report/flutter_android_${w}.log"
    if ! ( cd "$ws/e2e/$w" && bazel build --nobuild "${keep[@]}" //... ) > "$wlog" 2>&1; then
        if [ "$w" = android_model_red ] && ! grep -qE 'Error downloading|Checksum|error fetching|repository rule .* failed|no such package .@' "$wlog"; then
            echo "warm: e2e/$w is red by design (rc 1 and no fetch error in $wlog); its repositories are fetched" >&2
        else
            echo "warm: rules_flutter android fetch of e2e/$w FAILED (see $wlog)" >&2; fail=1
        fi
    fi
    ( cd "$ws/e2e/$w" && bazel shutdown ) > /dev/null 2>&1 || echo "warm: bazel shutdown failed in e2e/$w" >&2
done <<< "$android"

"$dir/.github/scripts/ci_cache_report.sh" "warm-up $(date -u +%F)" "$report" || fail=1
exit "$fail"
