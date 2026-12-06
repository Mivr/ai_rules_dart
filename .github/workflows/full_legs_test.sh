#!/usr/bin/env bash
# Tests full_legs.sh, the real leg list of flutter-full.yaml and the partial-run markers
# in the workflow. Offline, seconds.
set -o errexit -o nounset -o pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/full_legs.sh"
wf="$here/flutter-full.yaml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
bad() { echo "FAIL $*"; fails=$((fails + 1)); }

# The leg list as the workflow's `dedupe` job writes it.
sed -n "/cat > \"\$RUNNER_TEMP\/legs.json\" <<'LEGS_EOF'/,/^ *LEGS_EOF/p" "$wf" | sed '1d;$d' | sed 's/^ *//' >"$work/legs.json"
jq -e 'length > 5' "$work/legs.json" >/dev/null || bad "could not extract the leg list from flutter-full.yaml"
core="$(jq -r '[.[] | select(.tier == "core") | .id] | join(" ")' "$work/legs.json")"

# expect <name> <want rc> <want stdout> <input>
expect() {
  local name="$1" want="$2" out="$3" input="$4" rc=0 got
  got="$(bash "$script" "$input" "$work/legs.json" 2>"$work/err")" || rc=$?
  if [ "$rc" -ne "$want" ]; then bad "$name: exit $rc, want $want ($got / $(cat "$work/err"))"
  elif [ "$rc" -eq 0 ] && [ "$got" != "$out" ]; then bad "$name: got '$got', want '$out'"
  fi
}
nl=$'\n'
expect "default all" 0 "partial=false${nl}run-ids=${nl}title=" "all"
expect "empty input is the whole run" 0 "partial=false${nl}run-ids=${nl}title=" ""
expect "macos is partial" 0 "partial=true${nl}run-ids=${nl}title=partial: macos" "macos"
expect "one leg" 0 "partial=true${nl}run-ids=toolchains${nl}title=partial: toolchains" "toolchains"
expect "two legs come out in leg-list order" 0 "partial=true${nl}run-ids=hello_world plugin_example${nl}title=partial: hello_world,plugin_example" "plugin_example, hello_world"
expect "a duplicate counts once" 0 "partial=true${nl}run-ids=toolchains${nl}title=partial: toolchains" "toolchains,toolchains"
expect "unknown leg fails" 2 "" "toolchain"
expect "a nightly leg name fails" 2 "" "ffi_example"
expect "one bad leg among good ones fails" 2 "" "toolchains,nope"
expect "all cannot be listed" 2 "" "all,toolchains"
expect "macos cannot be listed" 2 "" "toolchains,macos"
expect "only commas names no leg" 2 "" ",,"
grep -q "toolchain" "$work/err" || bad "the unknown-leg error does not name the leg"
msg="$(bash "$script" nope "$work/legs.json" 2>&1 || true)"
grep -q "core legs: $core" <<<"$msg" || bad "the error does not list the core legs ($core)"
# Every core leg is accepted by its own id.
for id in $core; do expect "core leg $id" 0 "partial=true${nl}run-ids=$id${nl}title=partial: $id" "$id"; done

# The matrix filter of the `check` step, as the workflow has it: the requested ids narrow the core legs.
# shellcheck disable=SC2016 # the pattern is literal text of the workflow
filter_line="$(grep -F 'matrix=$(jq -c --argjson tiers' "$wf" | head -1)"
[ -n "$filter_line" ] || bad "the matrix filter is not in flutter-full.yaml"
# shellcheck disable=SC2001 # a regex capture, not a plain replacement
jq_prog="$(sed "s/.*--arg ids \"\$RUN_IDS\" '\(.*\)' \"\$RUNNER_TEMP.*/\1/" <<<"$filter_line")"
matrix_for() { # <tiers json> <run-legs> <ids>
  jq -c --argjson tiers "$1" --arg run "$2" --arg ids "$3" "$jq_prog" "$work/legs.json"
}
n="$(matrix_for '["core"]' "" "toolchains" | jq '.include | length')"
[ "$n" = 1 ] || bad "ids=toolchains: $n legs in the matrix, want 1"
[ "$(matrix_for '["core"]' "" "toolchains" | jq -r '.include[0].id')" = toolchains ] || bad "ids=toolchains: the wrong leg"
[ "$(matrix_for '["core"]' "" "hello_world plugin_example" | jq '.include | length')" = 2 ] || bad "two ids: want 2 legs"
[ "$(matrix_for '["core","nightly","extra"]' "" "toolchains" | jq '.include | length')" = 1 ] || bad "ids with every tier asked: only the named core leg may run"
[ "$(matrix_for '["core"]' "" "" | jq '.include | length')" = 5 ] || bad "no ids: all 5 core legs"
[ "$(matrix_for '["core"]' "ios_pods toolchains" "toolchains" | jq '.include | length')" = 1 ] || bad "ids narrow what the skip plan lets run"
[ "$(matrix_for '["core"]' "ios_pods" "toolchains" | jq '.include | length')" = 0 ] || bad "a leg the plan skipped must not run for a partial dispatch"

# The workflow carries the markers the proof readers look for.
grep -q "partial: " "$wf" || bad "flutter-full.yaml has no partial run name"
grep -q "^run-name:" "$wf" || bad "flutter-full.yaml has no run-name"
grep -q "full_legs.sh" "$wf" || bad "flutter-full.yaml does not call full_legs.sh"
[ "$fails" -eq 0 ] && echo "FULL LEGS TESTS OK"
exit "$fails"
