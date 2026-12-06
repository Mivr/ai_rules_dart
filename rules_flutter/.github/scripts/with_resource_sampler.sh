#!/usr/bin/env bash
# Runs a command and, while it runs, prints one line every SAMPLE_SECONDS
# (default 15) with the host's memory, swap, load and three largest processes.
#
# For the Android emulator jobs: a runner lost to "received a shutdown signal"
# or "lost communication with the server" leaves the step's log up to its last
# flushed line and nothing else (job 145652990275 hung 51 min, 145720792555 53
# min, with no log), so the lines before the loss are the only record of what
# the host was doing. The command's exit status is the script's.
#
# Guards, so that a starved host fails fast with a diagnostic instead of
# freezing the runner until GitHub gives up on it after ~50 min:
#   GUARD_MIN_AVAIL_MB  (default 0 = off) when available memory stays below
#                       this for GUARD_SAMPLES consecutive checks (default 3,
#                       one check every GUARD_SECONDS = 5 s), dump diagnostics
#                       and kill the emulator (qemu) so the test fails and
#                       the runner agent keeps its share. Logged.
#   WITH_TIMEOUT        (default 0 = off) seconds the command may run; on expiry
#                       dump diagnostics and exit 124.
# Runner.Listener/Runner.Worker are exempted from the OOM killer, when sudo
# allows, so memory pressure takes the emulator and not the agent.
set -o nounset
cmd_label="${1:-}"
stats_file="$(mktemp)"

interval="${SAMPLE_SECONDS:-15}"
guard_secs="${GUARD_SECONDS:-5}"
guard_min="${GUARD_MIN_AVAIL_MB:-0}"
guard_n="${GUARD_SAMPLES:-3}"
limit="${WITH_TIMEOUT:-0}"
adb_bin="${ADB:-$(command -v adb 2>/dev/null || true)}"
if [[ -z "$adb_bin" && -x "${ANDROID_HOME:-}/platform-tools/adb" ]]; then
  adb_bin="$ANDROID_HOME/platform-tools/adb"
fi

diagnostics() {
  echo "::group::diagnostics ($1) at $(date -u +%T)"
  free -m
  cat /proc/pressure/memory 2>/dev/null || true
  uptime
  ps -eo pid,etimes,stat,rss,comm --sort=-rss | head -n 12
  echo "emulator/qemu/adb processes:"
  ps -eo pid,etimes,stat,rss,args | grep -E 'qemu-system|emulator|adb' | grep -v grep | cut -c1-200 || true
  if [[ -n "$adb_bin" ]]; then
    timeout 10 "$adb_bin" devices -l 2>&1 || echo "adb devices failed or timed out"
    for serial in $(timeout 10 "$adb_bin" devices 2>/dev/null | awk '/^emulator-/ { print $1 }'); do
      echo "logcat tail of $serial:"
      timeout 15 "$adb_bin" -s "$serial" logcat -d -t 80 2>&1 || echo "logcat failed or timed out"
    done
  fi
  sudo -n dmesg 2>/dev/null | tail -n 15 || true
  echo "::endgroup::"
}

sample() {
  local tick=0 low=0 avail used peak_used=0 min_avail=999999 swap_peak=0 sw ticks_per_line=$(( interval / guard_secs ))
  (( ticks_per_line < 1 )) && ticks_per_line=1
  while sleep "$guard_secs"; do
    tick=$(( tick + 1 ))
    avail="$(free -m | awk 'NR==2 { print $7 }')"
    used="$(free -m | awk 'NR==2 { print $3 }')"
    sw="$(free -m | awk 'NR==3 { print $3 }')"
    (( used > peak_used )) && peak_used=$used
    (( sw > swap_peak )) && swap_peak=$sw
    (( avail < min_avail )) && min_avail=$avail
    echo "peak used ${peak_used}M, peak swap ${swap_peak}M, min available ${min_avail}M" > "$stats_file"
    if (( tick % ticks_per_line == 0 )); then
      mem="$(free -m | awk 'NR==2 { printf "used=%sM avail=%sM", $3, $7 }')"
      swap="$(free -m | awk 'NR==3 { printf "%sM", $3 }')"
      load="$(cut -d' ' -f1-3 /proc/loadavg)"
      top="$(ps -eo comm=,rss= --sort=-rss | head -n 3 | awk '{ printf "%s:%dM ", $1, $2 / 1024 }')"
      echo "sample $(date -u +%T): mem $mem swap $swap load $load top $top"
    fi
    if (( guard_min > 0 )); then
      if (( avail < guard_min )); then low=$(( low + 1 )); else low=0; fi
      if (( low >= guard_n )); then
        echo "::error::guard: available memory ${avail}M < ${guard_min}M for ${low} checks; killing the emulator"
        diagnostics "memory guard"
        pkill -KILL -f 'qemu-system-x86_64' 2>/dev/null || true
        low=0
      fi
    fi
  done
}

# Keep the runner agent out of the OOM killer's reach (needs passwordless sudo).
for pid in $(pgrep -f 'Runner\.(Listener|Worker)' 2>/dev/null || true); do
  echo -1000 | sudo -n tee "/proc/$pid/oom_score_adj" > /dev/null 2>&1 || true
done

sample &
sampler=$!
cmd_pid=""
cleanup() {
  kill "$sampler" 2>/dev/null || true
  [[ -s "$stats_file" ]] && echo "with_resource_sampler: $(cat "$stats_file") (${cmd_label##*/})"
  # One row of the job's step summary, when the caller names the row: a summary written by a
  # step is kept even when a later step fails or the leg is cancelled.
  if [[ -s "$stats_file" && -n "${SUMMARY_LABEL:-}" && -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    sed -E "s/^peak used ([0-9]+)M, peak swap ([0-9]+)M, min available ([0-9]+)M$/| ${SUMMARY_LABEL} | \\1 | \\2 | \\3 |/" "$stats_file" >> "$GITHUB_STEP_SUMMARY" || true
  fi
  rm -f "$stats_file"
}
trap cleanup EXIT

if (( limit > 0 )); then
  expired="$(mktemp)"
  rm -f "$expired"
  "$@" &
  cmd_pid=$!
  ( sleep "$limit"
    : > "$expired"
    echo "::error::timeout: '$1' still running after ${limit}s; stopping it"
    diagnostics "timeout after ${limit}s"
    kill -TERM "$cmd_pid" 2>/dev/null
    sleep 20
    kill -KILL "$cmd_pid" 2>/dev/null ) &
  watchdog=$!
  wait "$cmd_pid"
  rc=$?
  kill "$watchdog" 2>/dev/null || true
  if [[ -e "$expired" ]]; then
    rm -f "$expired"
    echo "::error::timeout: command ended after the ${limit}s limit (rc $rc)"
    exit 124
  fi
  exit "$rc"
fi
"$@"
