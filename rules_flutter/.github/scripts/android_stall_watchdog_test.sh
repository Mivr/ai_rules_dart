#!/usr/bin/env bash
# Tests of android_stall_watchdog.sh. Offline: the step is a fake script, `adb` is a fake, and the "emulator" is a
# sleep whose argv[0] is a name unique to this run (STALL_EMULATOR_PATTERN), so nothing real is ever killed.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
wd="$here/android_stall_watchdog.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fail=1; fi
}

export STALL_EMULATOR_PATTERN="fake-emulator-$$-$RANDOM"
export STALL_GRADLE_PATTERN="fake-gradle-$$-$RANDOM"
export STALL_POLL_SECONDS=1
export CNT="$tmp/count" BOOTED="$tmp/booted"

cat >"$tmp/adb" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  devices) echo "List of devices attached"; echo "emulator-5554	device" ;;
  shell) [ -e "$BOOTED" ] && echo 1 ;;
  -s) echo "logcat line" ;;
esac
EOF
chmod +x "$tmp/adb"
export ADB="$tmp/adb"

# The fake step. Attempt N runs mode $MODE_N: what it does is below. It counts its own calls in $CNT.
cat >"$tmp/step.sh" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$CNT" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$CNT"
mode_var="MODE_$n"; mode="${!mode_var:-ok}"
rm -f "$BOOTED"
emu() { ( exec -a "$STALL_EMULATOR_PATTERN" sleep 600 ) & emu_pid=$!; }
case "$mode" in
  ok) echo "step ok" ;;
  exit7) echo "step failing on its own"; exit 7 ;;
  hang) echo "step started"; sleep 600 ;;
  boot_stall) emu; for _ in $(seq 1 60); do echo "waiting for the emulator"; sleep 1; done ;;
  silent_after_boot) emu; sleep 1; : >"$BOOTED"; echo "booted"; sleep 600 ;;
  results_hang) echo "//apps:a_test                                  PASSED in 1.2s"; sleep 600 ;;
  slow_ok) emu; sleep 1; : >"$BOOTED"
           # About 12 s in all, past both limits, but never quiet for 3 s: a healthy, slow step.
           for i in $(seq 1 6); do echo "progress $i"; sleep 2; done; kill "$emu_pid" 2>/dev/null; echo "step done" ;;
esac
EOF
chmod +x "$tmp/step.sh"

run() { # name expected-status expected-calls modes... (env: MODE_1.. STALL_*)
    local name="$1" want_rc="$2" want_calls="$3"
    rm -f "$CNT" "$BOOTED"
    timeout 120 "$wd" "$tmp/step.sh" >"$tmp/out" 2>&1; rc=$?
    check "$name: status" "$want_rc" "$rc"
    check "$name: step runs" "$want_calls" "$(cat "$CNT" 2>/dev/null || echo 0)"
}
count() { grep -c -- "$1" "$tmp/out" || true; }
leftover() { pgrep -f "$STALL_EMULATOR_PATTERN" >/dev/null 2>&1 && echo yes || echo no; }

export STALL_SILENCE_SECONDS=4 STALL_BOOT_SECONDS=4
unset MODE_1 MODE_2 STALL_RETRY_STATE

# A step that hangs without output: stopped, run again once, stopped again, failed with the diagnostics.
MODE_1=hang MODE_2=hang run "hang twice" 75 2
check "hang twice: one warning" 1 "$(count '::warning::Android stall')"
check "hang twice: diagnostics of both attempts" 2 "$(count '::group::stall diagnostics')"
check "hang twice: names the silence" 2 "$(count '::error::stall: no output for')"
check "hang twice: ends in an error" 1 "$(count '::error::stall again')"

# A hang, then a healthy run: the job passes and says it ran the step again.
MODE_1=hang MODE_2=ok run "hang then ok" 0 2
check "hang then ok: warning" 1 "$(count '::warning::Android stall')"
check "hang then ok: second attempt output shown" 1 "$(count 'step ok')"

# An emulator that never reports sys.boot_completed while the step keeps printing.
MODE_1=boot_stall MODE_2=ok run "boot stall then ok" 0 2
check "boot stall: named" 1 "$(count '::error::stall: emulator up')"
check "boot stall: emulator killed" no "$(leftover)"

# A step that stalls after the boot: silent, emulator up and booted.
MODE_1=silent_after_boot MODE_2=ok run "stall after boot then ok" 0 2
check "stall after boot: named" 1 "$(count '::error::stall: no output for')"
check "stall after boot: not a boot stall" 0 "$(count '::error::stall: emulator up')"
check "stall after boot: emulator killed" no "$(leftover)"

# A healthy, slow step that prints: not killed, run once, no warning.
MODE_1=slow_ok run "healthy slow" 0 1
check "healthy slow: no warning" 0 "$(count '::warning::')"
check "healthy slow: no error" 0 "$(count '::error::')"
check "healthy slow: finished" 1 "$(count 'step done')"

# A step that fails by itself is not a stall.
MODE_1=exit7 run "own failure" 7 1

# Never again once the tests have reported results.
MODE_1=results_hang MODE_2=ok run "results then stall" 75 1
check "results then stall: says why" 1 "$(count 'not run again')"

# One repeat per job: with the state file already there, a stall fails at once.
touch "$tmp/state"
STALL_RETRY_STATE="$tmp/state" MODE_1=hang MODE_2=ok run "second stall of the job" 75 1
rm -f "$tmp/state"
# The first stall of a job writes the state file; the next workspace's stall does not run again.
STALL_RETRY_STATE="$tmp/state" MODE_1=hang MODE_2=ok run "first stall of the job" 0 2
check "first stall: state written" yes "$([ -e "$tmp/state" ] && echo yes || echo no)"
STALL_RETRY_STATE="$tmp/state" MODE_1=hang MODE_2=ok run "next workspace stalls" 75 1

# Bad settings end at once, naming the variable.
msg="$(STALL_SILENCE_SECONDS=abc "$wd" "$tmp/step.sh" 2>&1)"; rc=$?
check "bad STALL_SILENCE_SECONDS: status" 2 "$rc"
check "bad STALL_SILENCE_SECONDS: names it" 1 "$(grep -c 'STALL_SILENCE_SECONDS must be a positive integer' <<<"$msg")"
"$wd" >/dev/null 2>&1; check "no command: status" 2 "$?"

[ "$fail" -eq 0 ] && echo "STALL WATCHDOG TESTS OK"
exit "$fail"
