#!/usr/bin/env bash
# Tests of scripts/perf_gate_history.sh against a fake `gh`. Offline.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_GH_LOG"
case "$1 $2" in
    "run list")
        if [ "${FAKE_GH_FAIL:-}" = list ]; then echo "HTTP 403: Resource not accessible by integration" >&2; exit 1; fi
        printf '%s\n' ${FAKE_GH_RUNS:-} ;;
    "run download")
        id="$3"; dir=""; while [ "$#" -gt 0 ]; do [ "$1" = "--dir" ] && dir="$2"; shift; done
        case "$id" in
            101|103) mkdir -p "$dir"; echo '{}' >"$dir/night-2026-12-0${id#10}.json"; echo '{}' >"$dir/rows.jsonl" ;;
            102) echo "no valid artifacts found to download" >&2; exit 1 ;;
            *) echo "HTTP 500: server error" >&2; exit 1 ;;
        esac ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FAKE_GH_LOG="$tmp/log"
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fail=1; fi; }
run() { : >"$tmp/log"; rm -rf "$tmp/h"; FAKE_GH_RUNS="$1" FAKE_GH_FAIL="${2:-}" bash "$here/scripts/perf_gate_history.sh" "$tmp/h" >"$tmp/out" 2>&1; echo $?; }

check "two nights found, an expired artifact skipped" 0 "$(run '101 102 103')"
check "night files copied flat" 2 "$(find "$tmp/h" -maxdepth 1 -name 'night-*.json' | wc -l | tr -d ' ')"
check "the skipped run is named" 1 "$(grep -c 'run 102 has no perf61k-night artifact' "$tmp/out")"
check "the listing takes COMPLETED runs (a red night ends in failure)" 1 "$(run '101' >/dev/null; grep '^run list' "$tmp/log" | grep -c -- '--status completed')"
check "...and not only successful ones" 0 "$(grep '^run list' "$tmp/log" | grep -c -- '--status success')"
check "a listing error is fatal (an empty history would pass silently)" 2 "$(run '101' list)"
check "the listing error names the call and the permission" 1 "$(grep -c 'gh run list failed (does the job have actions: read' "$tmp/out")"
check "a download error other than a missing artifact is fatal" 2 "$(run '101 999')"
check "the download error names the run" 1 "$(grep -c 'gh run download 999 failed' "$tmp/out")"
check "no runs at all is fine and says 0" 0 "$(run '')"
check "zero nights reported" 1 "$(grep -c '0 night file' "$tmp/out")"
[ "$fail" = 0 ] && echo "perf_gate_history_test OK"
exit "$fail"
