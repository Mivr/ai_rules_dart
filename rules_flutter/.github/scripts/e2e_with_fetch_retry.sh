#!/usr/bin/env bash
# Runs an e2e command (`bazel run //tools/e2e_runner -- ...`) and, when it failed on a network blip while Bazel fetched
# a repository, once more: the signature-scoped retry of .github/scripts/ci_retry_on_fetch_failure.sh (see there for
# the exact rules; a command whose output has test results, or any other failure, is never run again).
#
#   e2e_with_fetch_retry.sh <command> [args...]
#
# The output is shown as it is printed. The status is the last attempt's. FETCH_RETRY_HELPER is for tests.
set -o nounset
[ "$#" -ge 1 ] || { echo "e2e_with_fetch_retry.sh: usage: e2e_with_fetch_retry.sh <command> [args...]" >&2; exit 2; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
helper="${FETCH_RETRY_HELPER:-$here/../../../.github/scripts/ci_retry_on_fetch_failure.sh}"
[ -f "$helper" ] || { echo "e2e_with_fetch_retry.sh: the retry helper is missing: $helper" >&2; exit 2; }
# shellcheck source=/dev/null
source "$helper"
log="$(mktemp)"
trap 'rm -f "$log"' EXIT
tail -n +1 -f "$log" &
tailer=$!
rc=0
retry_on_fetch_failure "$log" "$@" || rc=$?
sleep 1
kill "$tailer" 2>/dev/null || true
exit "$rc"
