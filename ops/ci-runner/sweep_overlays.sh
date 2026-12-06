#!/usr/bin/env bash
# Removes the overlays of the repository seed (slot.py --repo-overlay-dir) of jobs whose slot died before it removed
# them (the slot also sweeps its own at start).
# Usage: sweep_overlays.sh <state dir> <runner image>
set -euo pipefail
state="${1:?usage: sweep_overlays.sh <state dir> <image>}"
image="${2:?usage: sweep_overlays.sh <state dir> <image>}"
# Overlays of the repository seed (slot.py --repo-overlay-dir) of jobs whose slot died before it removed them (the slot
# also sweeps its own at start). Only those older than the longest job (AIRD_MAX_JOB_SECONDS, 7 h, plus an hour): a
# younger volume may sit between `docker volume create` and `docker run`, and removing it there makes docker create an
# empty plain volume in its place, so the job would run cold without a word. A root container removes the directories
# (overlayfs' work directory is root's).
if [ -d "$state/overlay" ]; then
    max_age=$(( ${AIRD_MAX_JOB_SECONDS:-25200} + 3600 ))
    now="$(date +%s)"
    docker volume ls -q --filter name=aird-repos- | while IFS= read -r v; do
        created="$(docker volume inspect -f '{{.CreatedAt}}' "$v" 2>/dev/null || true)"
        created_s="$(date -d "$created" +%s 2>/dev/null || echo "$now")"
        if (( now - created_s > max_age )); then
            docker volume rm "$v" > /dev/null 2>&1 && echo "maintain.sh: removed stale overlay volume $v" \
                || echo "maintain.sh: kept overlay volume $v (in use)"
        fi
    done
    find "$state/overlay" -mindepth 1 -maxdepth 1 -mmin "+$(( max_age / 60 ))" -printf '%f\n' | while IFS= read -r d; do
        [ -z "$(docker volume ls -q --filter "name=aird-repos-$d")" ] || continue   # its volume is still there
        docker run --rm --user 0 --network none -v "$state/overlay:/o" --entrypoint rm "$image" -rf "/o/$d" > /dev/null \
            && echo "maintain.sh: removed stale overlay $d"
    done
fi
