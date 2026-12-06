#!/usr/bin/env bash
# Runs a command (one Android e2e workspace) and ends it early when it STALLS, then runs it ONCE more in the same job.
#
#   android_stall_watchdog.sh <command> [args...]
#
# A stall is: the command printed nothing for STALL_SILENCE_SECONDS (default 420).
# There is no boot rule: the launcher runs the emulator on its own adb server (an ephemeral ANDROID_ADB_SERVER_PORT only
# its children know), so nothing outside it can read `sys.boot_completed`; the launcher fails a slow boot itself at 300 s
# (`defaultAndroidBootTimeout`), and that failure is output, not silence.
# Why 420 s (7 min): in the step logs of 15 healthy Android legs of 2026-12-06 (job ids in the PR that added this) the
# longest silence of any healthy command was 84 s (aar_host, `verify_aar_host_test`, with the emulator), every other
# leg stayed under 35 s. 420 s is five times the longest. The survey's timeouts sat in the step for the whole 30 min,
# so a stall costs 7 min instead of 30. Only CI runs it: it kills processes by pattern (of this user).
#
# On a stall: a diagnostics group (ps, the Gradle daemons, the last output; `adb` best effort), the command's process
# group is killed, then the emulator and the Gradle daemons. A TERM or INT to this script (the sampler's timeout) kills
# the same, so nothing is orphaned. Then:
#   - if the command had already printed test results, the stall fails the step (status 75): a run that has begun to
#     report is never repeated;
#   - else, the first stall of the job (STALL_RETRY_STATE, a file shared by the workspaces of one job) prints a
#     `::warning::` and runs the command again; a second stall fails the step with status 75 and the diagnostics of
#     both attempts in the log.
# A command that exits on its own, with any status, is not a stall: its status is the script's.
#
# For tests: ADB, STALL_EMULATOR_PATTERN (default `qemu-system`), STALL_GRADLE_PATTERN (default `GradleDaemon`),
# STALL_POLL_SECONDS (default 5), STALL_RESULT_PATTERN.
set -o nounset
[ -n "${GITHUB_ACTIONS:-}" ] || { echo "android_stall_watchdog.sh: refusing to run outside GitHub Actions (GITHUB_ACTIONS is not set): it kills the emulator and Gradle daemons of this user" >&2; exit 2; }
[ "$#" -ge 1 ] || { echo "android_stall_watchdog.sh: usage: android_stall_watchdog.sh <command> [args...]" >&2; exit 2; }

num() { # name value
    [[ "$2" =~ ^[1-9][0-9]*$ ]] || { echo "android_stall_watchdog.sh: $1 must be a positive integer, got '$2'" >&2; exit 2; }
}
silence_limit="${STALL_SILENCE_SECONDS:-420}"; num STALL_SILENCE_SECONDS "$silence_limit"
poll="${STALL_POLL_SECONDS:-5}"; num STALL_POLL_SECONDS "$poll"
emulator_pattern="${STALL_EMULATOR_PATTERN:-qemu-system}"
gradle_pattern="${STALL_GRADLE_PATTERN:-GradleDaemon}"
# Test results the command prints: Bazel's `//x:y ... PASSED`, its `Executed N out of M tests`, and the flutter test
# reporter's `00:12 +3: name`.
result_pattern="${STALL_RESULT_PATTERN:-^//[^ ]+ .*(PASSED|FAILED|TIMEOUT|FLAKY)|^Executed [0-9]+ out of [0-9]+ tests?|^[0-9]{2}:[0-9]{2} \+[0-9]+}"
retry_state="${STALL_RETRY_STATE:-}"
adb_bin="${ADB:-$(command -v adb 2>/dev/null || true)}"
if [[ -z "$adb_bin" && -x "${ANDROID_HOME:-}/platform-tools/adb" ]]; then adb_bin="$ANDROID_HOME/platform-tools/adb"; fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

diagnostics() { # reason
    echo "::group::stall diagnostics ($1) at $(date -u +%T)"
    ps -eo pid,etimes,stat,rss,comm --sort=-rss | head -n 12
    echo "emulator, adb and Gradle processes:"
    ps -eo pid,etimes,stat,rss,args | grep -E "$emulator_pattern|adb|$gradle_pattern" | grep -v grep | cut -c1-200 || true
    if [[ -n "$adb_bin" ]]; then
        echo "adb (best effort: the launcher's adb server is private to it, so this may list nothing):"
        timeout 10 "$adb_bin" devices -l 2>&1 || echo "adb devices failed or timed out"
        for serial in $(timeout 10 "$adb_bin" devices 2>/dev/null | awk '/^emulator-/ { print $1 }'); do
            echo "logcat tail of $serial:"
            timeout 15 "$adb_bin" -s "$serial" logcat -d -t 80 2>&1 || echo "logcat failed or timed out"
        done
    fi
    echo "the last 20 lines the command printed:"
    tail -n 20 "$out" 2>/dev/null || true
    echo "::endgroup::"
}

# Watches pid $1 until it ends or stalls (a silent output file); sets $reason to the stall, or leaves it empty. Not run
# in a command substitution, and the poll is a `wait`, so a TERM reaches the trap at once.
watch_command() {
    local now last
    reason=""
    while kill -0 "$1" 2>/dev/null; do
        now="$(date +%s)"
        last="$(stat -c %Y "$out" 2>/dev/null || echo "$now")"
        if (( now - last >= silence_limit )); then
            reason="no output for $(( now - last )) s (limit ${silence_limit} s)"
            return 0
        fi
        sleep "$poll" &
        wait $! 2>/dev/null || true
    done
}

kill_all() { # pid
    kill -TERM -- "-$1" 2>/dev/null || kill -TERM "$1" 2>/dev/null || true
    sleep 3
    kill -KILL -- "-$1" 2>/dev/null || kill -KILL "$1" 2>/dev/null || true
    pkill -KILL -u "$(id -u)" -f "$emulator_pattern" 2>/dev/null || true
    pkill -KILL -u "$(id -u)" -f "$gradle_pattern" 2>/dev/null || true
}

pid="" tailer=""
on_signal() { # the sampler's timeout, or a cancelled job: leave nothing behind
    echo "::error::stall watchdog: stopped by a signal, killing the step, the emulator and Gradle"
    [[ -n "$tailer" ]] && kill "$tailer" 2>/dev/null
    [[ -n "$pid" ]] && kill_all "$pid"
    exit 143
}
trap on_signal TERM INT

attempt=1
while :; do
    out="$tmp/out.$attempt"
    : >"$out"
    setsid "$@" >"$out" 2>&1 &
    pid=$!
    tail -n +1 -f "$out" &
    tailer=$!
    watch_command "$pid"
    if [[ -z "$reason" ]]; then
        rc=0
        wait "$pid" || rc=$?
        sleep 1
        kill "$tailer" 2>/dev/null || true
        exit "$rc"
    fi
    sleep 1
    kill "$tailer" 2>/dev/null || true
    echo "::error::stall: $reason (attempt $attempt)"
    diagnostics "$reason"
    kill_all "$pid"
    wait "$pid" 2>/dev/null || true
    # The ANSI colours stripped first, as ci_retry_on_fetch_failure.sh does.
    if sed 's/\x1b\[[0-9;]*m//g' "$out" | grep -aEq "$result_pattern"; then
        echo "::error::stall after the tests began to report results: not run again"
        exit 75
    fi
    if [[ -n "$retry_state" && -e "$retry_state" ]] || (( attempt >= 2 )); then
        echo "::error::stall again: the job already ran this step again once; failing with the diagnostics above"
        exit 75
    fi
    if [[ -n "$retry_state" ]]; then : >"$retry_state"; fi
    echo "::warning::Android stall ($reason): emulator and Gradle killed, running the step again once"
    attempt=$(( attempt + 1 ))
done
