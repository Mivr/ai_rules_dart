#!/usr/bin/env bash
# Tests of scripts/ci_retry_on_fetch_failure.sh and scripts/ci_fetch_resilience.sh. Offline: the "bazel" is a function.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/ci_retry_on_fetch_failure.sh
source "$here/scripts/ci_retry_on_fetch_failure.sh"
export RETRY_FETCH_SLEEP=0
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fail=1; fi
}
calls=0
flaky() { calls=$((calls + 1)); if [ "$calls" -lt "$1" ]; then echo "$2"; return 1; fi; echo "built"; return 0; }

: >"$tmp/a.log"; calls=0
retry_on_fetch_failure "$tmp/a.log" flaky 1 "x"; check "success first time: status" 0 $?; check "success first time: calls" 1 "$calls"

: >"$tmp/b.log"; calls=0
retry_on_fetch_failure "$tmp/b.log" flaky 2 'fetch_repo: golang.org/x/tools@v0.48.0: Get "https://proxy.golang.org/x": net/http: TLS handshake timeout'; check "tls timeout then success: status" 0 $?
check "tls timeout then success: calls" 2 "$calls"
check "tls timeout then success: warning in the log" 1 "$(grep -c "running again, attempt 2 of 2" "$tmp/b.log")"
check "tls timeout then success: both attempts' output kept" 1 "$(grep -c '^built$' "$tmp/b.log")"

: >"$tmp/c.log"; calls=0
retry_on_fetch_failure "$tmp/c.log" flaky 9 'ERROR: build failed: //x:test FAILED'; check "real failure: status" 1 $?; check "real failure: not run twice" 1 "$calls"

: >"$tmp/d.log"; calls=0
retry_on_fetch_failure "$tmp/d.log" flaky 9 'Error downloading [https://x]: GET returned 404 Not Found'; check "404 is not a blip: status" 1 $?; check "404: calls" 1 "$calls"

: >"$tmp/e.log"; calls=0
retry_on_fetch_failure "$tmp/e.log" flaky 9 'dial tcp 1.2.3.4:443: i/o timeout'; check "persistent blip: status" 1 $?; check "persistent blip: stops at the limit" 2 "$calls"

: >"$tmp/f.log"; calls=0
RETRY_FETCH_ATTEMPTS=3 retry_on_fetch_failure "$tmp/f.log" flaky 3 'GET returned 503 Service Unavailable'; check "three attempts allowed: status" 0 $?; check "three attempts allowed: calls" 3 "$calls"

# An old blip in the log must not trigger a retry of a later real failure.
printf 'earlier run: connection reset by peer\n' >"$tmp/g.log"; calls=0
retry_on_fetch_failure "$tmp/g.log" flaky 9 'test FAILED'; check "old blip in the log: status" 1 $?; check "old blip in the log: calls" 1 "$calls"

# ci_fetch_resilience.sh: writes the block, replaces it, keeps the rest of the file.
rc="$tmp/home/.bazelrc"; mkdir -p "$tmp/home"; printf 'build --disk_cache=/x\n' >"$rc"
"$here/scripts/ci_fetch_resilience.sh" "$rc" >/dev/null; "$here/scripts/ci_fetch_resilience.sh" "$rc" >/dev/null
check "resilience: one block after two runs" 1 "$(grep -c '^# >>> fetch resilience' "$rc")"
check "resilience: GOPROXY falls back" 1 "$(grep -c '^common --repo_env=GOPROXY=https://proxy.golang.org|direct$' "$rc")"
check "resilience: downloader retries" 1 "$(grep -c '^common --experimental_repository_downloader_retries=5$' "$rc")"
check "resilience: the rest of the file is kept" 1 "$(grep -c '^build --disk_cache=/x$' "$rc")"

[ "$fail" -eq 0 ] && echo "RETRY TESTS OK"
exit "$fail"
