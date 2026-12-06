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
    "issue list")
        [ "${FAKE_GH_FAIL:-}" = list ] && exit 1
        # Apply the caller's --jq to the open issues, as gh does.
        expr=""; while [ "$#" -gt 0 ]; do [ "$1" = "--jq" ] && expr="$2"; shift; done
        jq -r "$expr" "${FAKE_GH_ISSUES:-/dev/null}" ;;
    "issue view") [ "${FAKE_GH_FAIL:-}" = view ] && exit 1; cat "${FAKE_GH_VIEW:-/dev/null}" ;;
    "issue create") [ "${FAKE_GH_FAIL:-}" = create ] && exit 1; echo "https://x/issues/9" ;;
    "label create") if [ "${FAKE_GH_FAIL:-}" = label ]; then exit 1; fi ;;
    *) ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FAKE_GH_LOG="$tmp/log"
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fail=1; fi; }
red='{"sha":"bbb","all_pass":"aaa","red":[{"id":"app61k.big_body.rules","now":70.0,"baseline":60.0,"delta":0.1667,"last_pass":"ppp","reasons":["slower: median 70 s against 60 s"]}],"suspect":[],"unusable":[],"green":[]}'
green='{"sha":"ccc","all_pass":null,"red":[],"suspect":[{"id":"x","delta":0.3,"reasons":["red once"]}],"unusable":[],"green":["a"]}'
T="Perf gate 61k: nightly regression"
none='[]'
exact="[{\"number\":42,\"title\":\"$T\"}]"
near="[{\"number\":7,\"title\":\"$T (old)\"},{\"number\":8,\"title\":\"Perf gate: other\"}]"
both="[{\"number\":7,\"title\":\"$T (old)\"},{\"number\":42,\"title\":\"$T\"}]"
run() { # name verdict open-issues-json expected-status [fail-call]
    : >"$tmp/log"; printf '%s' "$2" >"$tmp/v.json"; printf '%s' "$3" >"$tmp/issues.json"
    FAKE_GH_ISSUES="$tmp/issues.json" FAKE_GH_FAIL="${5:-}" bash "$here/scripts/perf_gate_issue.sh" "$tmp/v.json" "https://run/1" >"$tmp/out" 2>&1
    check "$1: status" "$4" "$?"
}
calls() { grep -c "^issue $1" "$tmp/log"; }

run "red, none open creates" "$red" "$none" 0
check "red, none open: one create" 1 "$(calls create)"
check "red, none open: label" 1 "$(grep '^issue create' "$tmp/log" | grep -c -- '--label perf-gate-61k')"
check "red, none open: names the flow" 1 "$(grep -c 'app61k.big_body.rules' "$tmp/log")"
check "red, none open: the flow's last passing commit and its wording" 2 "$(( $(grep -c 'ppp' "$tmp/log") + $(grep -c "after the flow" "$tmp/log") ))"
check "red, none open: says what all_pass is" 1 "$(grep -c 'no flow at all was red or suspect was at .aaa' "$tmp/log")"
check "the list does not use --search (61k: is a qualifier)" 0 "$(grep '^issue list' "$tmp/log" | grep -c -- '--search')"
lbl="$(grep -n '^label create' "$tmp/log" | cut -d: -f1)"; crt="$(grep -n '^issue create' "$tmp/log" | cut -d: -f1)"
check "the label is created (forced) before the issue" 1 "$([ -n "$lbl" ] && [ -n "$crt" ] && [ "$lbl" -lt "$crt" ] && grep '^label create' "$tmp/log" | grep -q -- '--force' && echo 1 || echo 0)"

run "red, a near-title issue is not ours: creates" "$red" "$near" 0
check "near title: one create" 1 "$(calls create)"
check "near title: no comment on 7 or 8" 0 "$(grep -c '^issue comment' "$tmp/log")"

run "red, exact title among others comments on it" "$red" "$both" 0
check "exact: comment on 42" 1 "$(grep -c '^issue comment 42 ' "$tmp/log")"
check "exact: no create, no label" 0 "$(( $(calls create) + $(grep -c '^label create' "$tmp/log") ))"
check "exact: not closed" 0 "$(calls close)"

# The issue's own text names the flows it is about; it closes only when every one of them passed tonight.
two_flows='app61k.big_body.rules and app61k.models_api.rules are slower'
greens() { printf '{"sha":"ccc","all_pass":null,"red":[],"suspect":%s,"unusable":%s,"green":%s}' "$1" "$2" "$3"; }
view() { printf '%s' "$1" >"$tmp/view.txt"; export FAKE_GH_VIEW="$tmp/view.txt"; }

view "$two_flows"
run "all named flows passed: closes" "$(greens '[]' '[]' '["app61k.big_body.rules","app61k.models_api.rules","other"]')" "$exact" 0
check "closes: comment" 1 "$(calls comment)"
check "closes: close 42" 1 "$(grep -c '^issue close 42' "$tmp/log")"

run "one named flow only suspect tonight: stays open" "$(greens '[{"id":"app61k.models_api.rules"}]' '[]' '["app61k.big_body.rules"]')" "$exact" 0
check "suspect: not closed, no comment" 0 "$(( $(calls close) + $(calls comment) ))"
check "suspect: says which flow is pending" 1 "$(grep -c 'not passed tonight: app61k.models_api.rules' "$tmp/out")"

run "one named flow noisy tonight: stays open" "$(greens '[]' '[{"id":"app61k.big_body.rules"}]' '["app61k.models_api.rules"]')" "$exact" 0
check "noisy: not closed" 0 "$(calls close)"

run "one named flow collecting (in no list): stays open" "$(greens '[]' '[]' '["app61k.big_body.rules"]')" "$exact" 0
check "collecting: not closed" 0 "$(calls close)"

view "slower, but no flow named"
run "an issue that names no flow is left open" "$(greens '[]' '[]' '["a"]')" "$exact" 0
check "no flow named: not closed" 0 "$(calls close)"

view "$two_flows"
run "view failure names the call" "$(greens '[]' '[]' '["a"]')" "$exact" 2 view
check "view failure message" 1 "$(grep -c 'gh issue view failed' "$tmp/out")"

run "nothing red, none open does nothing" "$green" "$none" 0
check "nothing: only the list" 1 "$(wc -l <"$tmp/log" | tr -d ' ')"

run "list failure names the call" "$red" "$none" 2 list
check "list failure message" 1 "$(grep -c 'gh issue list failed' "$tmp/out")"
run "label failure names the call" "$red" "$none" 2 label
check "label failure message" 1 "$(grep -c 'gh label create failed' "$tmp/out")"
check "label failure: no issue created" 0 "$(calls create)"
run "create failure names the call" "$red" "$none" 2 create
check "create failure message" 1 "$(grep -c 'gh issue create failed' "$tmp/out")"
: >"$tmp/log"; bash "$here/scripts/perf_gate_issue.sh" "$tmp/none.json" u >"$tmp/out" 2>&1
check "missing verdict" 2 "$?"
[ "$fail" = 0 ] && echo "perf_gate_issue_test OK"
exit "$fail"
