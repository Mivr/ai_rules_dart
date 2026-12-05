#!/usr/bin/env bash
# Points Bazel at the Xeon remote cache on self-hosted runners (CI-17's script; the workflow call comes with CI-14).
#
# Usage: ci_remote_cache.sh <module>        module = rules_dart | rules_flutter
#
# Writes a marked block to ${AIRD_BAZELRC:-$HOME/.bazelrc} (the e2e runner's nested Bazel runs read it too) and
# prints the decision. It does nothing on a GitHub-hosted runner. Never uses remote execution.
#
# Keyspace: --remote_instance_name=aird plus --remote_default_exec_properties=aird_image=<image id>. The property is
# part of every action key, so a rebuilt runner image (a new /etc/aird-image-id) starts a fresh keyspace. The server is
# the dedicated one of ops/ci-runner/cache (the shared referee server serves only the empty instance name and rejects
# any other: the CI-18 spike measured "'instance_name' not configured"). <module> is only logged.
#
# Who may write (CI-13 (4)): only `push` to refs/heads/main. A pull request from this repository reads only; a pull
# request from another repository is refused (those jobs must never reach a Xeon). `schedule` and a dispatch with
# `uncached` get no remote cache at all, so the nightly stays cold and still catches what a cache would hide.
# AIRD_CACHE_MODE (set by the host, never by a workflow) overrides: off | ro | warm (read and write; the nightly
# warm job on the host, ops/ci-runner/warm_cache.sh).
#
# No --remote_cache_compression: the NativeLink at 10.42.0.72:47093 does not support it (Bazel 9.3 fails the build
# with "remote does not support compression"; measured by the CI-18 spike).
#
# If the cache endpoint does not answer a TCP connect within 5 s, no cache flag is written, the job runs cold and
# a ::warning:: names the endpoint. `--remote_local_fallback` covers a cache that fails later.
set -euo pipefail

module="${1:?usage: ci_remote_cache.sh <rules_dart|rules_flutter>}"
case "$module" in rules_dart|rules_flutter) ;; *) echo "ci_remote_cache.sh: unknown module '$module' (rules_dart or rules_flutter)" >&2; exit 2 ;; esac

endpoint="${AIRD_CACHE_ENDPOINT:-10.42.0.72:47093}"
rc_file="${AIRD_BAZELRC:-$HOME/.bazelrc}"
image_id_file="${AIRD_IMAGE_ID_FILE:-/etc/aird-image-id}"
event="${GITHUB_EVENT_NAME:-}"
ref="${GITHUB_REF:-}"
begin="# >>> aird remote cache (ci_remote_cache.sh)"
end="# <<< aird remote cache"

strip_block() {  # remove an earlier block so a re-run replaces it
    [ -f "$rc_file" ] || return 0
    local tmp
    tmp="$(mktemp)"
    awk -v b="$begin" -v e="$end" '$0==b{skip=1} !skip{print} $0==e{skip=0}' "$rc_file" > "$tmp"
    cat "$tmp" > "$rc_file"
    rm -f "$tmp"
}

if [ "${RUNNER_ENVIRONMENT:-}" != "self-hosted" ] && [ -z "${AIRD_CACHE_MODE:-}" ]; then
    echo "ci_remote_cache.sh: not a self-hosted runner (RUNNER_ENVIRONMENT='${RUNNER_ENVIRONMENT:-}'); no remote cache"
    exit 0
fi

mode="${AIRD_CACHE_MODE:-}"
if [ -z "$mode" ]; then
    case "$event:$ref" in
        push:refs/heads/main) mode=warm ;;
        push:*|pull_request:*|merge_group:*) mode=ro ;;
        *) mode=off ;;
    esac
    if [ "$event" = "pull_request" ]; then
        head_repo="$(jq -r '.pull_request.head.repo.full_name // empty' "${GITHUB_EVENT_PATH:?GITHUB_EVENT_PATH is not set}")" \
            || { echo "ci_remote_cache.sh: cannot read the pull request event at ${GITHUB_EVENT_PATH}" >&2; exit 1; }
        if [ "$head_repo" != "${GITHUB_REPOSITORY:-}" ]; then
            echo "::error::ci_remote_cache.sh: pull request from '${head_repo}' runs on a self-hosted runner of '${GITHUB_REPOSITORY:-}'; refusing (fork jobs must stay on hosted runners)"
            exit 1
        fi
    fi
    if [ "$event" = "workflow_dispatch" ] && [ "${AIRD_UNCACHED:-}" = "true" ]; then mode=off; fi
fi

case "$mode" in
    off) strip_block; echo "ci_remote_cache.sh: no remote cache for event '${event}' on '${ref}' (mode off)"; exit 0 ;;
    ro|warm) ;;
    *) echo "ci_remote_cache.sh: AIRD_CACHE_MODE must be off, ro or warm, got '$mode'" >&2; exit 2 ;;
esac

[ -r "$image_id_file" ] || { echo "ci_remote_cache.sh: $image_id_file is missing; the runner image must bake its id there" >&2; exit 1; }
image_id="$(tr -d '[:space:]' < "$image_id_file")"
[[ "$image_id" =~ ^[0-9a-f]{12}$ ]] || { echo "ci_remote_cache.sh: $image_id_file does not hold a 12-hex image id" >&2; exit 1; }
[[ "$endpoint" =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || { echo "ci_remote_cache.sh: AIRD_CACHE_ENDPOINT must be host:port, got '$endpoint'" >&2; exit 2; }

host="${endpoint%:*}"
port="${endpoint##*:}"
# shellcheck disable=SC2016  # $1 and $2 belong to the inner shell
if ! timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then
    strip_block
    echo "::warning::ci_remote_cache.sh: remote cache ${endpoint} does not answer; this job runs without it (cold)"
    exit 0
fi

upload=false
[ "$mode" = warm ] && upload=true
instance="aird"
strip_block
mkdir -p "$(dirname "$rc_file")"
{
    echo "$begin"
    echo "build --remote_cache=grpc://${endpoint}"
    echo "build --remote_instance_name=${instance}"
    echo "build --remote_default_exec_properties=aird_image=${image_id}"
    echo "build --remote_upload_local_results=${upload}"
    echo "build --remote_timeout=60"
    echo "build --remote_local_fallback"
    echo "$end"
} >> "$rc_file"
echo "ci_remote_cache.sh: ${endpoint}, instance ${instance}/${image_id} for ${module}, upload=${upload} (event '${event}', mode ${mode})"
