#!/usr/bin/env bash
# Runs a command (one Android e2e workspace) and ends it early when it STALLS, then runs it ONCE more in the same job.
#
#   android_stall_watchdog.sh <command> [args...]
#
# A stall is either of
#   - the emulator process exists but `sys.boot_completed` is not 1 after STALL_BOOT_SECONDS (default 420), or
#   - the command printed nothing for STALL_SILENCE_SECONDS (default 420).
# Why 420 s (7 min), from the 15 healthy Android legs of 2026-12-06 (docs/ci-flakes.md): the longest silence of any
# healthy command was 84 s (aar_host, `verify_aar_host_test`, with the emulator), every other leg stayed under 35 s;
# and the launcher bounds an emulator boot at 300 s (`defaultAndroidBootTimeout`), so a boot that is merely slow is
# failed by the launcher before this limit. 420 s is five times the longest healthy silence. The survey's timeouts sat
# in the step for the whole 30 min, so a stall costs 7 min instead of 30.
#
# On a stall: a diagnostics group (ps, `adb devices`, a logcat tail, the Gradle daemons), the command's process group
# is killed, then the emulator and the Gradle daemons. Then:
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
[ "$#" -ge 1 ] || { echo "android_stall_watchdog.sh: usage: android_stall_watchdog.sh <command> [args...]" >&2; exit 2; }

num() { # name value
    [[ "$2" =~ ^[1-9][0-9]*$ ]] || { echo "android_stall_watchdog.sh: $1 must be a positive integer, got '$2'" >&2; exit 2; }
}
boot_limit="${STALL_BOOT_SECONDS:-420}"; num STALL_BOOT_SECONDS "$boot_limit"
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

boot_state() { # prints 1 when the emulator reports sys.boot_completed=1
    [[ -n "$adb_bin" ]] || return 0
    timeout 10 "$adb_bin" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true
}

# Watches pid $1 until it ends or stalls. Prints the stall reason, or nothing when the command ended.
watch_command() {
    local pid="$1" now last seen_pid="" seen_at=0 booted=0 emu
    while kill -0 "$pid" 2>/dev/null; do
        now="$(date +%s)"
        last="$(stat -c %Y "$out" 2>/dev/null || echo "$now")"
        if (( now - last >= silence_limit )); then
            echo "no output for $(( now - last )) s (limit ${silence_limit} s)"
            return 0
        fi
        emu="$(pgrep -f "$emulator_pattern" 2>/dev/null | head -n 1 || true)"
        if [[ -z "$emu" ]]; then
            seen_pid=""
        else
            if [[ "$emu" != "$seen_pid" ]]; then seen_pid="$emu"; seen_at="$now"; booted=0; fi
            if (( booted == 0 )); then
                if [[ "$(boot_state)" == "1" ]]; then
                    booted=1
                elif (( now - seen_at >= boot_limit )); then
                    echo "emulator up for $(( now - seen_at )) s without sys.boot_completed (limit ${boot_limit} s)"
                    return 0
                fi
            fi
        fi
        sleep "$poll"
    done
}

kill_all() { # pid
    kill -TERM -- "-$1" 2>/dev/null || kill -TERM "$1" 2>/dev/null || true
    sleep 3
    kill -KILL -- "-$1" 2>/dev/null || kill -KILL "$1" 2>/dev/null || true
    pkill -KILL -f "$emulator_pattern" 2>/dev/null || true
    pkill -KILL -f "$gradle_pattern" 2>/dev/null || true
}

attempt=1
while :; do
    out="$tmp/out.$attempt"
    : >"$out"
    setsid "$@" >"$out" 2>&1 &
    pid=$!
    tail -n +1 -f "$out" &
    tailer=$!
    reason="$(watch_command "$pid")"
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
    if grep -aEq "$result_pattern" "$out"; then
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
