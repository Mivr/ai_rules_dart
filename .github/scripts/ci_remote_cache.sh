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
# No --remote_cache_compression: the NativeLink cache does not support it (Bazel 9.3 fails the build
# with "remote does not support compression"; measured by the CI-18 spike).
#
# Downloads (CI-NET): a second marked block, written on every self-hosted run whatever the cache mode, sets
# --experimental_repository_downloader_retries=5 and --http_timeout_scaling=2 (a blip on bcr.bazel.build, github.com,
# storage.googleapis.com or proxy.golang.org is retried, not fatal) and points --repository_cache at a per-job
# writable directory seeded with the content_addressable/ entries of the host's warmed read-only cache
# (/opt/aird-cache/repos, a symlink the warm-up swaps atomically, ops/ci-runner/warm_cache.sh), so a job downloads only what the warm-up did not see. Where the slot lays a writable overlay over the seed (AIRD_REPO_OVERLAY, slot.py --repo-overlay-dir) that overlay is the job's cache and nothing is copied, so the seed may hold the unpacked repositories too. In
# AIRD_CACHE_MODE=warm the seed directory itself is the repository cache, so the warm-up fills it. Go modules
# (gazelle) come through Bazel's downloader, so the same cache covers them; no GOPROXY change is needed.
#
# Calling this script also turns on the remote-cache flags (mode ro on a PR, warm on main) for the leg, not only the
# repository cache. An overlay that the job cannot write fails the step; a slot that had no seed (AIRD_REPO_OVERLAY_MISSING=1)
# or a seed older than AIRD_SEED_MAX_AGE_DAYS (3) prints a ::warning:: and a line in the job summary.
#
# AIRD_CACHE_ENDPOINT (host:port) comes from the runner container (slot.py --cache-endpoint) and has no default; a routed
# job (mode ro or warm) without it fails with ::error::. Every cold path adds a line to $GITHUB_STEP_SUMMARY.
#
# If the cache endpoint does not answer a TCP connect within 5 s, no cache flag is written, the job runs cold and
# a ::warning:: names the endpoint. `--remote_local_fallback` covers a cache that fails later.
set -euo pipefail

module="${1:?usage: ci_remote_cache.sh <rules_dart|rules_flutter>}"
case "$module" in rules_dart|rules_flutter) ;; *) echo "ci_remote_cache.sh: unknown module '$module' (rules_dart or rules_flutter)" >&2; exit 2 ;; esac

endpoint="${AIRD_CACHE_ENDPOINT:-}"
rc_file="${AIRD_BAZELRC:-$HOME/.bazelrc}"
image_id_file="${AIRD_IMAGE_ID_FILE:-/etc/aird-image-id}"
event="${GITHUB_EVENT_NAME:-}"
ref="${GITHUB_REF:-}"
begin="# >>> aird remote cache (ci_remote_cache.sh)"
end="# <<< aird remote cache"

summary() {  # a line in the job summary on every cold path, so a cold job is never silent
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >>"$GITHUB_STEP_SUMMARY"; fi
}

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

dl_begin="# >>> aird downloads (ci_remote_cache.sh)"
dl_end="# <<< aird downloads"
seed="${AIRD_REPO_CACHE_SEED:-/opt/aird-cache/repos}"
repo_cache="${AIRD_REPO_CACHE:-$HOME/.cache/aird-repos}"
seed_age_alarm() {  # the warm-up skips itself on a busy host, so a seed can go stale without anyone seeing it
    local target stamp max_days now
    target="$(readlink -f "$seed" 2>/dev/null || true)"
    stamp="${target##*/repos.}"
    [[ "$target" == */repos.* && "$stamp" =~ ^[0-9]+$ ]] || return 0
    max_days="${AIRD_SEED_MAX_AGE_DAYS:-3}"
    now="$(date +%s)"
    if (( now - stamp > max_days * 86400 )); then
        echo "::warning::ci_remote_cache.sh: the repository seed is $(( (now - stamp) / 86400 )) days old (limit ${max_days}); the warm-up has not published a new one"
        summary "STALE SEED: the repository seed on this runner is $(( (now - stamp) / 86400 )) days old; check aird-ci-warm.service"
    fi
}
write_download_block() {
    local tmp
    mkdir -p "$(dirname "$rc_file")"
    if [ -f "$rc_file" ]; then
        tmp="$(mktemp)"
        awk -v b="$dl_begin" -v e="$dl_end" '$0==b{skip=1} !skip{print} $0==e{skip=0}' "$rc_file" > "$tmp"
        cat "$tmp" > "$rc_file"
        rm -f "$tmp"
    fi
    if [ "${AIRD_CACHE_MODE:-}" = warm ]; then
        repo_cache="$seed"
    elif [ -n "${AIRD_REPO_OVERLAY:-}" ]; then
        # The slot laid a writable overlay over the seed (slot.py --repo-overlay-dir): the job's cache is that
        # directory, with the seed's downloads and unpacked repositories in it and nothing copied.
        [ -d "$AIRD_REPO_OVERLAY" ] || { echo "ci_remote_cache.sh: AIRD_REPO_OVERLAY=${AIRD_REPO_OVERLAY} is not a directory" >&2; exit 1; }
        # The merged root has the owner and mode of the upper directory the slot made, and the job writes as this
        # user: a mismatch is EACCES on the first new entry, deep inside a Bazel fetch. Prove it now.
        probe="$AIRD_REPO_OVERLAY/.aird-write-probe.$$"
        if ! { mkdir "$probe" && : > "$probe/f" && rm -rf "$probe"; } 2>/dev/null; then
            echo "::error::ci_remote_cache.sh: the repository overlay ${AIRD_REPO_OVERLAY} is not writable by uid $(id -u) (owner $(stat -c %u "$AIRD_REPO_OVERLAY"), mode $(stat -c %a "$AIRD_REPO_OVERLAY")); slot.py makes its upper directory 777" >&2
            exit 1
        fi
        repo_cache="$AIRD_REPO_OVERLAY"
    elif [ "${AIRD_REPO_OVERLAY_MISSING:-}" = 1 ]; then
        echo "::warning::ci_remote_cache.sh: the slot had no repository seed to lay an overlay over; this job downloads cold (the warm-up has published nothing, or its seed directory is gone)"
        summary "COLD: no repository seed on this runner; the repositories are downloaded and unpacked from scratch (up to 30 min for an Android leg)"
    fi
    seed_age_alarm
    mkdir -p "$repo_cache"
    if [ -z "${AIRD_REPO_OVERLAY:-}" ] && [ "$repo_cache" != "$seed" ] && [ -d "$seed/content_addressable" ] && [ ! -e "$repo_cache/content_addressable" ]; then
        # Bazel makes cache entries read-only: --no-preserve=mode gives the job's copy normal permissions. A failed
        # or partial copy (the seed was swapped away, the disk is full) is removed and the job runs cold: every
        # download is still verified, so cold is only slower.
        if ! cp -rL --reflink=auto --no-preserve=mode "$seed/content_addressable" "$repo_cache/content_addressable"; then
            rm -rf "${repo_cache:?}/content_addressable"
            echo "::warning::ci_remote_cache.sh: cannot copy the seed $seed to $repo_cache; this job downloads cold"
        fi
    fi
    {
        echo "$dl_begin"
        echo "common --experimental_repository_downloader_retries=5"
        echo "common --http_timeout_scaling=2"
        echo "common --repository_cache=${repo_cache}"
        echo "$dl_end"
    } >> "$rc_file"
    echo "ci_remote_cache.sh: downloads retried 5x, timeouts x2, repository cache ${repo_cache} (seed $seed: $( [ -d "$seed/content_addressable" ] && echo present || echo absent ))"
}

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

write_download_block
case "$mode" in
    off)
        strip_block
        echo "ci_remote_cache.sh: no remote cache for event '${event}' on '${ref}' (mode off)"
        summary "Remote cache: off for event '${event}' on '${ref}' (cold by design)"
        exit 0 ;;
    ro|warm) ;;
    *) echo "ci_remote_cache.sh: AIRD_CACHE_MODE must be off, ro or warm, got '$mode'" >&2; exit 2 ;;
esac

if [ -z "$endpoint" ]; then
    # A routed job (mode ro or warm) with no endpoint is a host configuration error, not a reason to run cold: the
    # outage of the old cache host hid behind a warning. install.sh --cache sets AIRD_CACHE_ENDPOINT in the slot
    # container (slot.py --cache-endpoint) and in the warm-up unit. Only AIRD_CACHE_MODE=off (or an event that gets no
    # cache) runs cold on purpose, and that path never reaches here.
    echo "::error::ci_remote_cache.sh: AIRD_CACHE_ENDPOINT is not set on this runner (mode ${mode}); reinstall the host with install.sh --cache HOST:PORT"
    summary "Remote cache: NOT USED, AIRD_CACHE_ENDPOINT is not set on this runner (host configuration error)"
    exit 1
fi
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
    summary "Remote cache: NOT USED, ${endpoint} did not answer a TCP connect within 5 s; this job ran cold"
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
echo "ci_remote_cache.sh: cache endpoint ${endpoint} (AIRD_CACHE_ENDPOINT), instance ${instance}/${image_id} for ${module}, upload=${upload} (event '${event}', mode ${mode})"
