#!/usr/bin/env bash
# Tests of e2e_with_fetch_retry.sh. Offline: the command is a fake script that fails with a fixture until its Nth call.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
w="$here/e2e_with_fetch_retry.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fail=1; fi; }
export RETRY_FETCH_SLEEP=0 CNT="$tmp/count"
cat >"$tmp/fx_network.txt" <<'EOF'
ERROR: no such package '@@rules_java+//java/common': java.io.IOException: Error downloading [https://github.com/x.tar.gz] to /tmp/x: Connect timed out
EOF
cat >"$tmp/fx_tests.txt" <<'EOF'
//apps:a_test                                  FAILED in 3.1s
  Error downloading [https://github.com/x.tar.gz]: Connect timed out
Executed 1 out of 1 test: 1 fails locally.
EOF
cat >"$tmp/fx_other.txt" <<'EOF'
ERROR: build failed: lib/main.dart:3:1: Error: Expected ';'
EOF
cat >"$tmp/cmd.sh" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$CNT" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$CNT"
if [ "$n" -le "$FAILS" ]; then cat "$FIXTURE"; exit 1; fi
echo "built"
EOF
chmod +x "$tmp/cmd.sh"
run() { # name fixture failing-attempts expected-status expected-calls
    rm -f "$CNT"
    FIXTURE="$tmp/$2" FAILS="$3" timeout 60 "$w" "$tmp/cmd.sh" >"$tmp/out" 2>&1; rc=$?
    check "$1: status" "$4" "$rc"; check "$1: calls" "$5" "$(cat "$CNT")"
}
run "network blip runs again"     fx_network.txt 1 0 2
check "output is shown" 1 "$(grep -c '^built$' "$tmp/out")"
run "failure with test results"   fx_tests.txt   9 1 1
run "other failure"               fx_other.txt   9 1 1
run "success"                     fx_other.txt   0 0 1
"$w" >/dev/null 2>&1; check "no command: status" 2 "$?"
[ "$fail" -eq 0 ] && echo "E2E FETCH RETRY TESTS OK"
exit "$fail"
