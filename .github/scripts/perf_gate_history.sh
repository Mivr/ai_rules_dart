#!/usr/bin/env bash
# Downloads the night files of the last successful runs of the 61k gate into DIR (flat: night-*.json).
#   perf_gate_history.sh DIR [LIMIT]
# A listing error (403, network) is fatal: an empty history would make every night "collecting" without a word.
# A run whose artifact has expired or was never written (a dispatch without `report`) is skipped, said so.
# Needs: gh (GH_TOKEN, GH_REPO), jq.
set -euo pipefail
dir="${1:?usage: perf_gate_history.sh DIR [LIMIT]}"
limit="${2:-30}"
mkdir -p "$dir"
ids="$(gh run list --workflow dart-perf-61k.yaml --branch main --status success --limit "$limit" \
    --json databaseId --jq '.[].databaseId')" \
    || { echo "perf_gate_history: gh run list failed (does the job have actions: read?)" >&2; exit 2; }
n=0
for id in $ids; do
    out=""
    if ! out="$(gh run download "$id" --name perf61k-night --dir "$dir/run-$id" 2>&1)"; then
        if grep -q "no valid artifacts found\|no artifact matches" <<<"$out"; then
            echo "perf_gate_history: run $id has no perf61k-night artifact (expired or not a report run), skipped"
            continue
        fi
        echo "perf_gate_history: gh run download $id failed: $out" >&2
        exit 2
    fi
    for f in "$dir/run-$id"/night-*.json; do
        [ -e "$f" ] || continue
        cp "$f" "$dir/"
        n=$((n + 1))
    done
done
echo "perf_gate_history: $n night file(s) in $dir"
