#!/usr/bin/env bash
# Opens or updates the issue of the nightly 61k perf gate from its verdict.json (written by `bench gate`).
#   perf_gate_issue.sh VERDICT_JSON RUN_URL
# confirmed red (2 of the last 3 nights), no open issue -> creates one (title below, label perf-gate-61k)
# confirmed red, issue open                            -> comments with the flows, the delta and the commits
# nothing red, issue open                              -> closes it (with a comment) only when EVERY flow the issue names
#                                                        passed tonight; otherwise leaves it open
# nothing red, nothing open                            -> does nothing
# A flow that is red once is "suspect" in the verdict: it never opens an issue.
# Needs: gh (GH_TOKEN, GH_REPO), jq. Every failure names the call that failed.
set -euo pipefail
verdict="${1:?usage: perf_gate_issue.sh VERDICT_JSON RUN_URL}"
run_url="${2:?usage: perf_gate_issue.sh VERDICT_JSON RUN_URL}"
title="Perf gate 61k: nightly regression"
label="perf-gate-61k"

[ -f "$verdict" ] || { echo "perf_gate_issue: no verdict file $verdict" >&2; exit 2; }
sha="$(jq -r '.sha' "$verdict")"
all_pass="$(jq -r '.all_pass // empty' "$verdict")"
nred="$(jq '.red | length' "$verdict")"

# The open issue with exactly this title. `gh issue list --search` parses "61k:" as a qualifier, so the title is
# matched here, on the exact string, among the open issues.
open="$(gh issue list --state open --limit 200 --json number,title \
    --jq "[.[] | select(.title == \"$title\")][0].number // empty")" \
    || { echo "perf_gate_issue: gh issue list failed" >&2; exit 2; }

if [ "$nred" -eq 0 ]; then
    if [ -z "$open" ]; then
        echo "perf_gate_issue: nothing red and no open issue, nothing to do"
        exit 0
    fi
    # Close only when EVERY flow the issue names passed tonight. A night that is noisy, still collecting or suspect
    # for one of them says nothing about the regression, so the issue stays open and says nothing.
    text="$(gh issue view "$open" --json body,comments --jq '[.body] + [.comments[].body] | join("\n")')" \
        || { echo "perf_gate_issue: gh issue view failed" >&2; exit 2; }
    named="$(grep -oE 'app61k\.[a-z0-9_]+\.[a-z0-9_]+' <<<"$text" | sort -u || true)"
    if [ -z "$named" ]; then
        echo "perf_gate_issue: issue #$open names no flow; leaving it open"
        exit 0
    fi
    pending=""
    for flow in $named; do
        jq -e --arg f "$flow" '.green | index($f) != null' "$verdict" >/dev/null || pending="$pending $flow"
    done
    if [ -n "$pending" ]; then
        echo "perf_gate_issue: issue #$open stays open: not passed tonight:$pending"
        exit 0
    fi
    gh issue comment "$open" --body "Every flow named in this issue passed on commit \`$sha\`. Run: $run_url" \
        || { echo "perf_gate_issue: gh issue comment failed" >&2; exit 2; }
    gh issue close "$open" \
        || { echo "perf_gate_issue: gh issue close failed" >&2; exit 2; }
    exit 0
fi

# Per flow: the newest night on which THAT flow passed. The nights after it had the flow red, suspect, noisy or
# collecting, so the regression came in somewhere after that commit; it is not a proven good commit for the nights
# between.
body="$(jq -r --arg sha "$sha" --arg all "$all_pass" --arg url "$run_url" '
    "Confirmed red (on 2 of the last 3 nights) at commit `\($sha)`. Run: \($url)\n\n"
    + "| flow | now (s) | baseline (s) | change | last night this flow passed | why |\n|---|---:|---:|---:|---|---|\n"
    + ([.red[] | "| \(.id) | \(.now) | \(.baseline) | \(if .delta == null then "" else "\((.delta * 1000 | round) / 10)%" end) | \(if .last_pass == null then "none recorded" else "`\(.last_pass)`" end) | \(.reasons | join("; ")) |"] | join("\n"))
    + "\n\nThe regression came in after the flow'"'"'s last passing commit and no later than `\($sha)`. Commits of main in that range: `git log <last pass>..\($sha)`."
    + (if $all == "" then "" else "\nThe last earlier night on which no flow at all was red or suspect was at `\($all)`." end)
' "$verdict")"

if [ -n "$open" ]; then
    gh issue comment "$open" --body "$body" \
        || { echo "perf_gate_issue: gh issue comment failed" >&2; exit 2; }
else
    # --label fails when the label does not exist; --force makes this idempotent.
    gh label create "$label" --force --color D93F0B --description "Nightly 61k perf gate regression" \
        || { echo "perf_gate_issue: gh label create failed" >&2; exit 2; }
    gh issue create --title "$title" --label "$label" --body "$body" \
        || { echo "perf_gate_issue: gh issue create failed" >&2; exit 2; }
fi
