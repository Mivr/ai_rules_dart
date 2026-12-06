#!/usr/bin/env bash
# Tests of scripts/perf_gate_issue.sh against a fake `gh` that logs its calls. Offline.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_GH_LOG"
case "$1 $2" in
    "issue list") [ "${FAKE_GH_FAIL:-}" = list ] && exit 1; printf '%s' "${FAKE_GH_OPEN:-}" ;;
    "issue create") [ "${FAKE_GH_FAIL:-}" = create ] && exit 1; echo "https://x/issues/9" ;;
    *) ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FAKE_GH_LOG="$tmp/log"
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fail=1; fi; }
red='{"sha":"bbb","since":"aaa","red":[{"id":"app61k.big_body.rules","now":70.0,"baseline":60.0,"delta":0.1667,"reasons":["slower: median 70 s against 60 s"]}],"unusable":[],"green":[]}'
green='{"sha":"ccc","since":null,"red":[],"unusable":[],"green":["a"]}'
run() { # name verdict open expected-status [fail-call]
    : >"$tmp/log"; printf '%s' "$2" >"$tmp/v.json"
    FAKE_GH_OPEN="$3" FAKE_GH_FAIL="${5:-}" bash "$here/scripts/perf_gate_issue.sh" "$tmp/v.json" "https://run/1" >"$tmp/out" 2>&1
    check "$1: status" "$4" "$?"
}
calls() { grep -c "^issue $1" "$tmp/log"; }

run "red, none open creates" "$red" "" 0
check "red, none open: one create" 1 "$(calls create)"
check "red, none open: label" 1 "$(grep '^issue create' "$tmp/log" | grep -c -- '--label perf-gate-61k')"
check "red, none open: names the flow" 1 "$(grep -c 'app61k.big_body.rules' "$tmp/log")"
check "red, none open: commit range" 1 "$(grep -c 'aaa.*bbb' "$tmp/log")"

run "red, open comments" "$red" "42" 0
check "red, open: comment on 42" 1 "$(grep -c '^issue comment 42' "$tmp/log")"
check "red, open: no create" 0 "$(calls create)"
check "red, open: not closed" 0 "$(calls close)"

run "green, open closes" "$green" "42" 0
check "green, open: comment" 1 "$(calls comment)"
check "green, open: close" 1 "$(grep -c '^issue close 42' "$tmp/log")"

run "green, none open does nothing" "$green" "" 0
check "green, none open: only the list" 1 "$(wc -l <"$tmp/log" | tr -d ' ')"

run "list failure names the call" "$red" "" 2 list
check "list failure message" 1 "$(grep -c 'gh issue list failed' "$tmp/out")"
run "create failure names the call" "$red" "" 2 create
check "create failure message" 1 "$(grep -c 'gh issue create failed' "$tmp/out")"
: >"$tmp/log"; bash "$here/scripts/perf_gate_issue.sh" "$tmp/none.json" u >"$tmp/out" 2>&1
check "missing verdict" 2 "$?"
[ "$fail" = 0 ] && echo "perf_gate_issue_test OK"
exit "$fail"
