#!/usr/bin/env bash
# CI-16: nightly, run the main-branch workloads in a runner-image container with remote upload on, so the cache holds
# what the next PR and push jobs need. Started by aird-ci-warm.timer on the host; no GitHub credential is involved
# (the repository is public and the cache is on the LAN). Also usable by hand: warm_cache.sh <state dir>
#
# The repository cache the jobs seed from is filled here: $state/ro-cache is mounted writable at /opt/aird-cache and
# AIRD_CACHE_MODE=warm makes ci_remote_cache.sh use /opt/aird-cache/repos as --repository_cache (CI-NET). Slots mount
# the same directory read-only.
#
# The container has the security options of a job container (slot.py docker_args) and its own CPU and memory limits (below). Uploads go to
# the keyspace of the image that runs this (aird_image=<image id>).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
state="${1:?usage: warm_cache.sh <state dir>}"
# The warm-up runs after the 61k-file measurements' priority: it needs this much memory available (GB), or it does not
# run (the old seed stays, the unit succeeds, and this line is in its journal).
min_gb="${AIRD_WARM_MIN_AVAIL_GB:-16}"
[[ "$min_gb" =~ ^[0-9]+$ ]] || { echo "warm_cache.sh: AIRD_WARM_MIN_AVAIL_GB must be a number, got '$min_gb'" >&2; exit 2; }
# AIRD_WARM_MEMINFO names another meminfo file: the tests feed fixed numbers, production reads /proc/meminfo.
meminfo="${AIRD_WARM_MEMINFO:-/proc/meminfo}"
[[ -r "$meminfo" ]] || { echo "warm_cache.sh: cannot read $meminfo (AIRD_WARM_MEMINFO)" >&2; exit 2; }
avail_kb=$(awk '/^MemAvailable:/ { print $2 }' "$meminfo")
[[ "$avail_kb" =~ ^[0-9]+$ ]] || { echo "warm_cache.sh: no MemAvailable line in $meminfo" >&2; exit 2; }
avail_gb=$(( avail_kb / 1048576 ))
# The seed (about 12 GB), the one it replaces and the overlays of running jobs need disk too.
min_free_gb="${AIRD_WARM_MIN_FREE_GB:-45}"
[[ "$min_free_gb" =~ ^[0-9]+$ ]] || { echo "warm_cache.sh: AIRD_WARM_MIN_FREE_GB must be a number, got '$min_free_gb'" >&2; exit 2; }
free_gb=$(( $(df -Pk "$state" | awk 'NR==2 { print $4 }') / 1048576 ))
if (( free_gb < min_free_gb )); then
    echo "warm_cache.sh: SKIPPED, ${free_gb} GB free under $state, ${min_free_gb} GB needed (AIRD_WARM_MIN_FREE_GB); the previous seed stays" >&2
    exit 0
fi
if (( avail_gb < min_gb )); then
    echo "warm_cache.sh: SKIPPED, ${avail_gb} GB of memory available, ${min_gb} GB needed (AIRD_WARM_MIN_AVAIL_GB); the previous seed stays" >&2
    exit 0
fi
image="$(tr -d '[:space:]' < "$state/image")"
[[ "$image" =~ ^aird-ci-runner:[0-9a-f]{12}$ ]] || { echo "warm_cache.sh: $state/image does not name an aird-ci-runner image" >&2; exit 1; }
cache_endpoint="${AIRD_CACHE_ENDPOINT:-}"
[ -n "$cache_endpoint" ] || { echo "warm_cache.sh: AIRD_CACHE_ENDPOINT is not set; the unit sets it from install.sh --cache (host:port of the remote cache)" >&2; exit 1; }
# The warm-up is pinned to CPUs 46-55 with 16 GB (it ran with 12 unpinned CPUs and 24 GB, which hit the PR slots and the
# perf window): the live .244 layout puts the 4 PR slots on CPUs 26-45 (README "Capacity"), so 46-55 are free by night until the perf window opens at 02:00. Hosts with another
# layout set AIRD_WARM_CPUSET (empty = unpinned), AIRD_WARM_CPUS and AIRD_WARM_MEMORY in the unit.
warm_cpuset="${AIRD_WARM_CPUSET-46-55}"
warm_cpus="${AIRD_WARM_CPUS:-10}"
warm_memory="${AIRD_WARM_MEMORY:-16g}"
[[ "$warm_cpuset" =~ ^([0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*)?$ ]] || { echo "warm_cache.sh: AIRD_WARM_CPUSET must be a CPU list such as 46-55, got '$warm_cpuset'" >&2; exit 2; }
[[ "$warm_cpus" =~ ^[1-9][0-9]*$ ]] || { echo "warm_cache.sh: AIRD_WARM_CPUS must be a positive integer, got '$warm_cpus'" >&2; exit 2; }
[[ "$warm_memory" =~ ^[1-9][0-9]*[mg]$ ]] || { echo "warm_cache.sh: AIRD_WARM_MEMORY must look like 16g, got '$warm_memory'" >&2; exit 2; }
# Not inside the perf61k window (02:00-06:30 Europe/Sofia, perf_window.py): a run started by hand or by a timer that
# fires late must not hold CPUs 46-55 and 16 GB while the perf slot measures. AIRD_WARM_NOW=HHMM replaces the clock (tests).
now="${AIRD_WARM_NOW:-$(TZ=Europe/Sofia date +%H%M)}"
[[ "$now" =~ ^[0-2][0-9][0-5][0-9]$ ]] || { echo "warm_cache.sh: AIRD_WARM_NOW must be HHMM, got '$now'" >&2; exit 2; }
if (( 10#$now >= 200 && 10#$now < 630 )); then
    echo "warm_cache.sh: SKIPPED, it is $now in Europe/Sofia, inside the perf61k window 02:00-06:30; the previous seed stays" >&2
    exit 0
fi
# A fixed name, so the unit's ExecStopPost and the trap below can kill the container: `docker run --init` makes the
# client's death (systemd's TERM at the unit timeout) unable to leave the --rm container running unseen.
name="aird-warm"
docker rm -f "$name" >/dev/null 2>&1 || echo "warm_cache.sh: no stale $name container to remove" >&2
report="$state/warm-report"
rm -rf "${report:?}"
mkdir -p "$report" "$state/ro-cache"
# Seeds that were never published (a failed or killed warm-up leaves one) or were replaced long ago: remove all but the
# one `repos` points at and any younger than the keep time (a job may still use it). On 2026-12-06 two such directories
# held 32 GB.
keep_s="${AIRD_SEED_KEEP_SECONDS:-28800}"
[[ "$keep_s" =~ ^[0-9]+$ ]] || { echo "warm_cache.sh: AIRD_SEED_KEEP_SECONDS must be a number, got '$keep_s'" >&2; exit 2; }
live="$(readlink "$state/ro-cache/repos" 2>/dev/null || true)"
# A seed that a docker volume of a slot still has as its lower directory stays, whatever its age; when that cannot be
# found out, nothing is deleted.
if used="$(./seed_in_use.sh "$state/ro-cache")"; then
    for d in "$state"/ro-cache/repos.[0-9]*; do
        [ -d "$d" ] || continue
        [ "$(basename "$d")" = "$live" ] && continue
        grep -qxF -- "$(basename "$d")" <<< "$used" && continue
        if (( $(date +%s) - $(stat -c %Y "$d") >= keep_s )); then
            echo "warm_cache.sh: removing the stale seed directory $d" >&2
            rm -rf "${d:?}"
        fi
    done
else
    echo "warm_cache.sh: cannot tell which seeds are in use; no stale seed directory is removed" >&2
fi
# The warm-up fills a new directory; publish_seed.sh swaps it in atomically after the run (a job copying the seed
# sees a whole one) and prunes it to the size cap.
seed_name="repos.$(date +%s)"

args=(
    docker run --rm --init --name "$name" --label aird-ci=1
    --cpus "$warm_cpus" ${warm_cpuset:+--cpuset-cpus "$warm_cpuset"} --memory "$warm_memory" --memory-swap "$warm_memory" --pids-limit 8192 --cap-drop ALL --network aird-ci
    --security-opt "seccomp=$(pwd)/seccomp-ci.json" --security-opt apparmor=unconfined
    --security-opt systempaths=unconfined --security-opt no-new-privileges
    -v /home/runner/work --tmpfs '/tmp:rw,exec,size=8g'
    -v "$state/ro-cache:/opt/aird-cache" -v "$(pwd):/opt/aird-ops:ro" -v "$report:/home/runner/report"
    -e "AIRD_CACHE_ENDPOINT=$cache_endpoint" -e AIRD_CACHE_MODE=warm -e "AIRD_REPO_CACHE_SEED=/opt/aird-cache/$seed_name"
    --entrypoint bash "$image" -c '
        set -euo pipefail
        git clone --quiet --depth 1 https://github.com/Mivr/ai_rules_dart.git /home/runner/work/repo
        exec /opt/aird-ops/warm_in_container.sh /home/runner/work/repo /home/runner/report'
)
echo "warm_cache.sh: $image, cache $cache_endpoint, report $report"
rc=0
# Whatever ends this script (a TERM at the unit's TimeoutStartSec=2h, an error), the container goes with it.
trap 'docker kill "$name" >/dev/null 2>&1 || true' EXIT
trap 'exit 143' TERM INT
# 6600 s plus the 60 s kill grace is 1 h 51 min: under the unit's 2 h, so this timeout, not systemd, ends a long run.
timeout --kill-after=60 6600 "${args[@]}" || rc=$?
# Publish only after a clean fill. rc 0: everything ran. rc 1: warm_in_container.sh ran to its end and one workspace
# failed (its build or test, not a download: Bazel writes each downloaded file after its checksum matched, and the other
# workspaces finished), so every entry is whole. Anything else (124 or 137 from the timeout kill, 125-127 from docker,
# a signal) can leave a truncated entry: the old seed stays and the reason is logged.
case "$rc" in
    0|1) ./publish_seed.sh "$state/ro-cache" "$seed_name" || { echo "warm_cache.sh: publishing the seed $seed_name failed" >&2; rc=1; } ;;
    *) echo "warm_cache.sh: the warm-up container exited with $rc (timeout kill is 124 or 137); not publishing $seed_name, the old seed stays" >&2
       rm -rf "${state:?}/ro-cache/${seed_name:?}" ;;
esac
exit "$rc"
