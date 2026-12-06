#!/usr/bin/env bash
# Runs a command again when it failed on a network blip while Bazel fetched a repository (CI-WIN1).
#
# Source this file, then:  retry_on_fetch_failure <log> <command> [args...]
#
# The command's output is appended to <log>. When it fails and the output of that attempt holds a network error of
# the kind a fetch from BCR, GitHub, GCS or the Go proxy ends with (a TLS or read timeout, a reset or refused
# connection, a name that does not resolve, an HTTP 5xx), the command runs once more, up to RETRY_FETCH_ATTEMPTS
# attempts in all (default 2), after RETRY_FETCH_SLEEP seconds (default 20). Bazel keeps every repository it fetched, so
# the next attempt fetches only what is missing. A failure without such an error (a test, an analysis error, an
# HTTP 404) is returned at once: a real failure is never run twice. The status is the last attempt's.
RETRY_FETCH_PATTERN='TLS handshake timeout|[Cc]onnection reset|[Cc]onnection refused|i/o timeout|[Rr]ead timed out|[Cc]onnect timed out|timed out after|unexpected EOF|Could not resolve host|no such host|dial tcp|GET returned 5[0-9][0-9]|HTTP/[0-9.]+ 5[0-9][0-9]|Bad Gateway|Service Unavailable|Gateway Time-?out'

retry_on_fetch_failure() {
    local log="$1" attempts="${RETRY_FETCH_ATTEMPTS:-2}" n=1 rc start hit
    shift
    while :; do
        start="$(wc -c <"$log" 2>/dev/null || echo 0)"
        start="${start//[[:space:]]/}"
        rc=0
        "$@" >>"$log" 2>&1 || rc=$?
        [ "$rc" -eq 0 ] && return 0
        [ "$n" -ge "$attempts" ] && return "$rc"
        hit="$(tail -c +"$((start + 1))" "$log" | grep -aEo "$RETRY_FETCH_PATTERN" | head -1 || true)"
        [ -n "$hit" ] || return "$rc"
        n=$((n + 1))
        echo "::warning::fetch failed on a network error ('$hit'): running again, attempt $n of $attempts" | tee -a "$log"
        sleep "${RETRY_FETCH_SLEEP:-20}"
    done
}
