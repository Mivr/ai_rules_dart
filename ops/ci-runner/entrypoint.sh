#!/usr/bin/env bash
# Container entry point: run exactly one GitHub Actions job, then exit.
#
# The host supervisor (slot.py) asks GitHub for a just-in-time runner configuration (single use, tied to this
# runner's name and labels) and writes it to this container's stdin. It is never a file on the host mount, never
# a command line argument of `docker run` and never a long-lived registration token. The runner is ephemeral:
# GitHub removes it after one job, and the container is started with --rm.
set -euo pipefail

DIST_DIR="${DIST_DIR:-/opt/actions-runner}"
RUN_DIR="${RUN_DIR:-/home/runner/actions-runner}"

die() { printf 'aird-entrypoint: ERROR: %s\n' "$*" >&2; exit 1; }

IFS= read -r -t 30 jit || die "no JIT runner configuration on stdin within 30 s; slot.py writes one line"
[ -n "$jit" ] || die "the JIT runner configuration on stdin was empty"

mkdir -p "$RUN_DIR" || die "cannot create $RUN_DIR"
cp -a "$DIST_DIR/." "$RUN_DIR/" || die "cannot copy the runner distribution from $DIST_DIR to $RUN_DIR"
cd "$RUN_DIR" || die "cannot enter $RUN_DIR"

printf 'aird-entrypoint: image %s, starting one ephemeral job\n' "$(cat /etc/aird-image-id)"
ACTIONS_RUNNER_INPUT_JITCONFIG="$jit" exec ./run.sh
