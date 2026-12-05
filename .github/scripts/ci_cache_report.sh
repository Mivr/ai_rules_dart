#!/usr/bin/env bash
# Prints how many Bazel actions came from the disk cache, the remote cache or were executed (CI-16's counter).
#
# Usage: ci_cache_report.sh <label> <log-file-or-dir>...
#
# Reads the "INFO: N processes: X disk cache hit, Y remote cache hit, Z internal, ..." line every Bazel build,
# test and run prints. Directories are searched for *.log. Sums all lines of all inputs, writes a markdown table
# to $GITHUB_STEP_SUMMARY when it is set, and always prints the same numbers to stdout. Fails, naming the inputs,
# when none of them has such a line (a log without one is a report that cannot be trusted, not a zero).
#   executed = processes - internal - disk hits - remote hits
#   hit ratio = hits / (hits + executed)
set -euo pipefail

label="${1:?usage: ci_cache_report.sh <label> <log-file-or-dir>...}"
shift
[ "$#" -gt 0 ] || { echo "ci_cache_report.sh (${label}): no log files given" >&2; exit 2; }

files=()
for p in "$@"; do
    if [ -d "$p" ]; then
        while IFS= read -r f; do files+=("$f"); done < <(find "$p" -type f -name '*.log' | sort)
    elif [ -f "$p" ]; then
        files+=("$p")
    else
        echo "ci_cache_report.sh (${label}): $p is not a file or directory" >&2
        exit 2
    fi
done
[ "${#files[@]}" -gt 0 ] || { echo "ci_cache_report.sh (${label}): no *.log files under: $*" >&2; exit 1; }

read -r lines total disk remote internal < <(
    # CI's bazelrc asks for colour, so a log saved through `tee` has the INFO prefix wrapped in escape codes.
    sed -E $'s/\x1b\\[[0-9;]*[A-Za-z]//g' "${files[@]}" | grep -E 'INFO: [0-9]+ process(es)?:' | awk '
        function num(re,   m) { return match($0, re) ? substr($0, RSTART, RLENGTH) + 0 : 0 }
        { n++
          t += num("[0-9]+ process(es)?:")
          d += num("[0-9]+ disk cache hits?")
          r += num("[0-9]+ remote cache hits?")
          i += num("[0-9]+ internal") }
        END { print n + 0, t + 0, d + 0, r + 0, i + 0 }'
)
if [ "$lines" -eq 0 ]; then
    echo "ci_cache_report.sh (${label}): no 'INFO: N processes:' line in ${#files[@]} file(s): $*" >&2
    exit 1
fi
executed=$((total - internal - disk - remote))
[ "$executed" -ge 0 ] || executed=0
hits=$((disk + remote))
ratio="n/a"
[ $((hits + executed)) -gt 0 ] && ratio="$(awk -v h="$hits" -v e="$executed" 'BEGIN { printf "%.1f%%", 100 * h / (h + e) }')"

report="### Bazel cache: ${label}
| invocations | processes | disk hits | remote hits | executed | hit ratio |
|---|---|---|---|---|---|
| ${lines} | ${total} | ${disk} | ${remote} | ${executed} | ${ratio} |"
printf '%s\n' "$report"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$report" >> "$GITHUB_STEP_SUMMARY"; fi
