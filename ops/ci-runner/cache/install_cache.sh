#!/usr/bin/env bash
# Start (or replace) the dedicated CI cache container `aird-ci-cache` on THIS host, published on <host ip>:47093.
# It never touches other containers. Usage: install_cache.sh <bind ip> [state dir]
# The image defaults to the NativeLink build the referee already runs on both Xeons (referee-nl:<tag>); override
# with AIRD_CACHE_IMAGE. Data (100 GB CAS cap) lives in <state dir>/cache-data.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
bind="${1:?usage: install_cache.sh <bind ip> [state dir]}"
state="${2:-$HOME/aird-runner}"
image="${AIRD_CACHE_IMAGE:-referee-nl:54e6ab32c0de5724}"
[[ "$bind" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "install_cache.sh: bind must be an IPv4 address, got '$bind'" >&2; exit 2; }
want_id="${AIRD_CACHE_IMAGE_ID:-sha256:54d8856f661afa1a2e105b5c4bc9f8852b0d8b5cb26bf5d84e4ce12babdb6405}"
have_id="$(docker image inspect "$image" --format '{{.Id}}' 2>/dev/null)" || { echo "install_cache.sh: image $image is not on this host; set AIRD_CACHE_IMAGE" >&2; exit 1; }
[ "$have_id" = "$want_id" ] || { echo "install_cache.sh: $image has id $have_id, pinned $want_id (cache/README.md); set AIRD_CACHE_IMAGE_ID to accept another build" >&2; exit 1; }
mkdir -p "$state/cache-data"
docker rm -f aird-ci-cache > /dev/null 2>&1 || true
docker run -d --name aird-ci-cache --restart unless-stopped --cpus 4 --memory 8g --memory-swap 8g --pids-limit 1024 \
    --user "$(id -u):$(id -g)" --cap-drop ALL --security-opt no-new-privileges --label aird-ci-cache=1 \
    -p "${bind}:47093:47093" \
    -v "$state/cache-data:/data" -v "$(pwd)/server.json5:/etc/aird-cache.json5:ro" \
    --entrypoint /nativelink "$image" /etc/aird-cache.json5 > /dev/null
echo "install_cache.sh: aird-ci-cache listening on ${bind}:47093 (instance name aird)"
