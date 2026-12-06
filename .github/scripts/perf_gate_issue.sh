#!/usr/bin/env bash
# Opens or updates the issue of the nightly 61k perf gate from its verdict.json (written by `bench gate`).
#   perf_gate_issue.sh VERDICT_JSON RUN_URL
# red verdict, no open issue   -> creates one (title below, label perf-gate-61k)
# red verdict, issue open      -> comments with the flows, the delta and the commit range
# green verdict, issue open    -> comments "green again" and closes it
# green or red with nothing open and nothing red -> does nothing
# Needs: gh (GH_TOKEN, GH_REPO), jq. Every failure names the call that failed.
set -euo pipefail
verdict="${1:?usage: perf_gate_issue.sh VERDICT_JSON RUN_URL}"
run_url="${2:?usage: perf_gate_issue.sh VERDICT_JSON RUN_URL}"
title="Perf gate 61k: nightly regression"
label="perf-gate-61k"

[ -f "$verdict" ] || { echo "perf_gate_issue: no verdict file $verdict" >&2; exit 2; }
sha="$(jq -r '.sha' "$verdict")"
since="$(jq -r '.since // empty' "$verdict")"
nred="$(jq '.red | length' "$verdict")"

range="commit \`$sha\`"
if [ -n "$since" ]; then range="commits \`$since\`..\`$sha\` (the last green night to this one)"; fi

open="$(gh issue list --label "$label" --state open --search "$title in:title" --json number --jq '.[0].number // empty')" \
    || { echo "perf_gate_issue: gh issue list failed" >&2; exit 2; }

if [ "$nred" -eq 0 ]; then
    if [ -n "$open" ]; then
        gh issue comment "$open" --body "Green again on $range. Run: $run_url" \
            || { echo "perf_gate_issue: gh issue comment failed" >&2; exit 2; }
        gh issue close "$open" \
            || { echo "perf_gate_issue: gh issue close failed" >&2; exit 2; }
    else
        echo "perf_gate_issue: green and no open issue, nothing to do"
    fi
    exit 0
fi

body="$(jq -r --arg range "$range" --arg url "$run_url" '
    "Red on \($range). Run: \($url)\n\n| flow | now (s) | baseline (s) | change | why |\n|---|---:|---:|---:|---|\n"
    + ([.red[] | "| \(.id) | \(.now) | \(.baseline) | \(if .delta == null then "" else "\((.delta * 1000 | round) / 10)%" end) | \(.reasons | join("; ")) |"] | join("\n"))
' "$verdict")"

if [ -n "$open" ]; then
    gh issue comment "$open" --body "$body" \
        || { echo "perf_gate_issue: gh issue comment failed" >&2; exit 2; }
else
    gh issue create --title "$title" --label "$label" --body "$body" \
        || { echo "perf_gate_issue: gh issue create failed" >&2; exit 2; }
fi
