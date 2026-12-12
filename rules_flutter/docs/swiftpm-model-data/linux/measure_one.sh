#!/bin/bash
# Runs inside the swift container: measure_one.sh <dir-name>. The package is at /w/<dir-name>
# (read-write copy), results go to /out/<dir-name>.*; timings to /out/<dir-name>.times.
# Nothing from the package is run except SwiftPM's own manifest evaluation.
set -u
d=$1; cd "/w/$d" || exit 1
had_resolved=0; [ -e Package.resolved ] && had_resolved=1
wipe() { rm -rf .build "$HOME/.cache" "$HOME/.swiftpm" "$HOME/.config/swiftpm" "$HOME/.local/share/swiftpm"
         [ $had_resolved = 0 ] && rm -f Package.resolved; return 0; }
t() { # t <label> <outfile> <cmd...>: wall seconds of the command
  local label=$1 out=$2; shift 2
  local s=$(date +%s.%N)
  "$@" >"$out" 2>"$out.err"; local rc=$?
  local e=$(date +%s.%N)
  printf '%s\t%s\t%.2f\n' "$label" "$rc" "$(awk -v s=$s -v e=$e "BEGIN{print e-s}")" >>"/out/$d.times"
  return 0
}
: >"/out/$d.times"
wipe; t resolve_cold /dev/null swift package resolve
      t resolve_warm /dev/null swift package resolve
wipe; t dump_cold "/out/$d.dump.raw" swift package dump-package
      t dump_warm /dev/null swift package dump-package
wipe; t describe_cold "/out/$d.describe.raw" swift package describe --type json
      t describe_warm /dev/null swift package describe --type json
wipe; swift package show-dependencies --format json >"/out/$d.deps.raw" 2>"/out/$d.deps.err"
for f in dump describe deps; do [ -s "/out/$d.$f.raw" ] || cp "/out/$d.$f.raw.err" "/out/$d.$f.fail" 2>/dev/null; done
