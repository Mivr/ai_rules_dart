#!/usr/bin/env bash
# Weekly job (CI-13 (6)): rebuild the runner image from pins.json, switch the slots to it, remove older
# aird-ci-runner images and stale job containers. Touches only objects named aird-ci-runner / labelled aird-ci=1.
# Usage: maintain.sh <state dir>
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
state="${1:?usage: maintain.sh <state dir>}"
[ -d "$state" ] || { echo "maintain.sh: state directory $state does not exist" >&2; exit 1; }

image="$(./build.sh | tail -n 1)"
[[ "$image" =~ ^aird-ci-runner:[0-9a-f]{12}$ ]] || { echo "maintain.sh: build.sh printed '$image', not an image name" >&2; exit 1; }
printf '%s\n' "$image" > "$state/image.new"
mv "$state/image.new" "$state/image"
echo "maintain.sh: slots use $image from their next job on"

# Job containers that outlived their job (a --rm that did not run, e.g. after a docker daemon crash).
docker ps -a --filter label=aird-ci=1 --filter status=exited --format '{{.Names}}' | while IFS= read -r c; do
    [ -n "$c" ] && docker rm "$c" > /dev/null && echo "maintain.sh: removed stale container $c"
done
# Older runner images that no container uses.
docker images --format '{{.Repository}}:{{.Tag}}' --filter 'reference=aird-ci-runner:*' | while IFS= read -r i; do
    [ "$i" = "$image" ] && continue
    docker rmi "$i" > /dev/null 2>&1 && echo "maintain.sh: removed old image $i" || echo "maintain.sh: kept $i (in use)"
done

# Overlays of the repository seed (slot.py --repo-overlay-dir) of jobs whose slot died before it removed them: volumes
# and directories more than a day old. A root container removes the directories (overlayfs' work directory is root's).
if [ -d "$state/overlay" ]; then
    docker volume ls -q --filter name=aird-repos- | while IFS= read -r v; do
        [ -n "$(docker ps -q --filter "volume=$v")" ] || docker volume rm -f "$v" > /dev/null 2>&1 || true
    done
    find "$state/overlay" -mindepth 1 -maxdepth 1 -mtime +0 -printf '%f\n' | while IFS= read -r d; do
        docker run --rm --user 0 --network none -v "$state/overlay:/o" --entrypoint rm "$image" -rf "/o/$d" > /dev/null \
            && echo "maintain.sh: removed stale overlay $d"
    done
fi
