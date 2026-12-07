#!/usr/bin/env bash
# Print the names (repos.N) of the seed directories under <ro-cache dir> that a docker volume `aird-repos-*` uses as the
# lower directory of its overlay (slot.py make_overlay writes `o=lowerdir=<resolved seed>,upperdir=...`). An idle slot
# keeps its volume for hours before a job, so such a seed must not be deleted, whatever its age.
# Usage: seed_in_use.sh <ro-cache dir>
# Fails closed: when docker cannot list or inspect the volumes, it prints nothing on stdout, says why on stderr and
# exits 1, and the caller deletes nothing.
set -euo pipefail
dir="${1:?usage: seed_in_use.sh <ro-cache dir>}"
vols="$(docker volume ls -q --filter name=aird-repos- 2>&1)" \
    || { echo "seed_in_use.sh: docker volume ls failed: $vols" >&2; exit 1; }
[ -n "$vols" ] || exit 0
# shellcheck disable=SC2086
opts="$(docker volume inspect -f '{{index .Options "o"}}' $vols 2>&1)" \
    || { echo "seed_in_use.sh: docker volume inspect failed: $opts" >&2; exit 1; }
for d in "$dir"/repos.[0-9]*; do
    [ -e "$d" ] || continue
    b="$(basename "$d")"
    # slot.py writes the resolved path, `lowerdir=<ro cache>/repos.N,upperdir=...`
    if grep -qF -- "/$b," <<< "$opts"; then echo "$b"; fi
done
