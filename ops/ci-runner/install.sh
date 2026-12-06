#!/usr/bin/env bash
# Install or update the CI runner slots on THIS Xeon host (CI-12). Idempotent. Run as the host user (mihail), with
# sudo available for the systemd units and the firewall.
#
# It registers NOTHING with GitHub and starts nothing unless you pass --start: the slots register themselves
# (slot.py, just-in-time ephemeral runners) once the token file exists and the units are started.
#
#   install.sh [--slots N] [--cpus C] [--memory M] [--state DIR] --cache HOST:PORT [--no-kvm]
#              [--token-from-stdin] [--start] [--render-only DIR]
#              [--perf-slot [--perf-cpuset LIST] [--perf-memory M] [--perf-max-cpu-util PCT]]
#
#   --slots N          runner slots on this host, one job container each          (default 2)
#   --cpus C/--memory M  limits per job container                                  (default 12 / 24g)
#   --state DIR        host directory for state and the installed copy            (default ~/aird-runner)
#   --cache H:P        REQUIRED: remote cache endpoint, the only private address reachable (no default); also set as
#                      AIRD_CACHE_ENDPOINT in the job containers (slot.py --cache-endpoint) and the warm-up unit
#   --no-kvm           do not pass /dev/kvm (Android emulator legs then cannot run)
#   --token-from-stdin read the GitHub token from one line of stdin into <state>/gh-token (mode 600). The token is
#                      a fine-grained PAT limited to Mivr/ai_rules_dart with "Administration: read and write"
#                      (needed to create runner configurations) and "Variables: read and write" (the perf night
#                      window switches the repo variable CI_PR_RUNNER to hosted and back; without it that switch logs
#                      `ERROR route` nightly and does nothing). Never put it on a command line.
#   --perf-slot        OPT-IN (default off): also install the perf61k night slot: a third slot with label perf61k
#                      (never aird-xeon), its own cpuset, memory cap, private disk-cache and warm-workspace volumes under
#                      <state>/perf61k, and the two timers that open the window at 02:00 and close it at 06:30
#                      (Europe/Sofia), draining the PR slots first. README: "The perf61k night slot". Without the flag
#                      nothing of it is rendered, installed or started, and installed perf units are left as they are.
#   --perf-cpuset L    CPUs of the perf slot, whole physical cores with their SMT siblings (default 18-27,46-55: NUMA node 1,
#                      CPUs 46-55 (the warm-up's, over before 02:00), PR slot 4's 26-27 on the live 4 x 5 layout and the
#                      siblings of lane CPUs 18-27: all idle in the window, the PR slots being drained)
#   --perf-memory M    memory cap of the perf container (default 28g)
#   --perf-max-cpu-util PCT  mean use (percent) of the perf CPUs allowed over a 30 s look before the job starts, else
#                      the night is skipped (default 10); processes allowed on those CPUs are named in the log
#   --start            enable and start the firewall and slot units, the cache warm-up and weekly timers
#   --render-only DIR  write the systemd units with their values filled in to DIR and exit; touches nothing else
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
SRC="$(pwd)"

SLOTS=2 CPUS=12 MEMORY=24g STATE="$HOME/aird-runner" CACHE="" KVM=1 TOKEN_STDIN=0 START=0 RENDER=""
PERF=0 PERF_CPUSET="18-27,46-55" PERF_MEMORY=28g PERF_MAX_CPU_UTIL=10
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }
need() { [ "$#" -ge 2 ] || die "$1 needs a value"; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        --slots) need "$@"; SLOTS="$2"; shift 2 ;;
        --cpus) need "$@"; CPUS="$2"; shift 2 ;;
        --memory) need "$@"; MEMORY="$2"; shift 2 ;;
        --state) need "$@"; STATE="$2"; shift 2 ;;
        --cache) need "$@"; CACHE="$2"; shift 2 ;;
        --no-kvm) KVM=0; shift ;;
        --token-from-stdin) TOKEN_STDIN=1; shift ;;
        --start) START=1; shift ;;
        --perf-slot) PERF=1; shift ;;
        --perf-cpuset) need "$@"; PERF_CPUSET="$2"; shift 2 ;;
        --perf-memory) need "$@"; PERF_MEMORY="$2"; shift 2 ;;
        --perf-max-cpu-util) need "$@"; PERF_MAX_CPU_UTIL="$2"; shift 2 ;;
        --render-only) need "$@"; RENDER="$2"; shift 2 ;;
        -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument '$1' (try --help)" ;;
    esac
done
[[ "$SLOTS" =~ ^[1-9][0-9]?$ ]] || die "--slots must be 1..99, got '$SLOTS'"
[[ "$CPUS" =~ ^[1-9][0-9]*$ ]] || die "--cpus must be a positive integer, got '$CPUS'"
[[ "$MEMORY" =~ ^[1-9][0-9]*[mg]$ ]] || die "--memory must look like 24g, got '$MEMORY'"
[ -n "$CACHE" ] || die "--cache HOST:PORT is required (the remote cache endpoint; no default, so a reinstall cannot renew an address that is gone)"
[[ "$CACHE" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]{1,5}$ ]] || die "--cache must be IPv4:port, got '$CACHE'"
[[ "$PERF_CPUSET" =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] || die "--perf-cpuset must be a CPU list such as 18-27,46-55, got '$PERF_CPUSET'"
[[ "$PERF_MEMORY" =~ ^[1-9][0-9]*[mg]$ ]] || die "--perf-memory must look like 28g, got '$PERF_MEMORY'"
[[ "$PERF_MAX_CPU_UTIL" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--perf-max-cpu-util must be a number, got '$PERF_MAX_CPU_UTIL'"
perf_cpus="$(python3 -c 'import sys
n = 0
for part in sys.argv[1].split(","):
    lo, _, hi = part.partition("-")
    if int(hi or lo) < int(lo): sys.exit("descending range " + part)
    n += int(hi or lo) - int(lo) + 1
print(n)' "$PERF_CPUSET")" || die "--perf-cpuset '$PERF_CPUSET' is not a valid CPU list"
case "$STATE" in /*) ;; *) die "--state must be an absolute path, got '$STATE'" ;; esac
[ "$STATE" != "$HOME" ] && [ "$STATE" != "/" ] || die "--state must be a dedicated directory"

render() {  # render <out dir>: the units with their placeholders filled in
    local out="$1" kvm_gid=0 f
    if [ "$KVM" = 1 ]; then
        kvm_gid="$(getent group kvm | cut -d: -f3)" || true
        [[ "$kvm_gid" =~ ^[0-9]+$ ]] || die "this host has no 'kvm' group; pass --no-kvm or install KVM"
    else
        kvm_gid=""
    fi
    mkdir -p "$out"
    local files=(systemd/*)
    [ "$PERF" = 1 ] && files+=(systemd-perf/*)
    for f in "${files[@]}"; do
        sed -e "s|@PERF_CPUSET@|${PERF_CPUSET}|g" -e "s|@PERF_CPUS@|${perf_cpus}|g" -e "s|@PERF_MEMORY@|${PERF_MEMORY}|g" \
            -e "s|@PERF_MAX_CPU_UTIL@|${PERF_MAX_CPU_UTIL}|g" -e "s|@USER@|$(id -un)|g" -e "s|@DIR@|${STATE}/ci-runner|g" -e "s|@STATE@|${STATE}|g" \
            -e "s|@HOST@|$(hostname -s | tr A-Z_ a-z-)|g" -e "s|@CPUS@|${CPUS}|g" -e "s|@MEMORY@|${MEMORY}|g" \
            -e "s|@CACHE_HOST@|${CACHE%:*}|g" -e "s|@CACHE_PORT@|${CACHE##*:}|g" \
            -e "s|--kvm-gid @KVM_GID@|${kvm_gid:+--kvm-gid $kvm_gid}|" "$f" > "$out/$(basename "$f")"
    done
}

if [ -n "$RENDER" ]; then render "$RENDER"; printf 'install.sh: units written to %s\n' "$RENDER"; exit 0; fi

if [ "$PERF" = 1 ]; then
    host_cpus="$(nproc --all)"
    top="$(tr ',-' '\n' <<<"$PERF_CPUSET" | sort -n | tail -1)"
    [ "$top" -lt "$host_cpus" ] || die "--perf-cpuset names CPU $top but this host has $host_cpus CPUs"
fi
[ "$(id -u)" -ne 0 ] || die "run as the host user, not root: the image user must own the state directory"
for t in docker python3 sudo systemctl; do command -v "$t" >/dev/null 2>&1 || die "$t is not installed or not on PATH"; done
userns="$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)"
[ "$userns" = 0 ] || die "kernel.apparmor_restrict_unprivileged_userns is $userns; set it to 0 (see README, Host requirements)"
python3 pins.py check >/dev/null || die "pins.json is not usable; see the error above"
# shellcheck disable=SC2024  # the rules are read by this shell, root only loads them
if ! sudo iptables-restore --test --noflush < <(./firewall.sh print); then die "the firewall rules do not load on this host"; fi

mkdir -p "$STATE/ro-cache" "$STATE/overlay" "$STATE/ci-runner/systemd"
# The perf slot's volumes are made by the host user (the image user), not by docker as root.
if [ "$PERF" = 1 ]; then mkdir -p "$STATE/perf61k/work" "$STATE/perf61k/cache"; fi
chmod 700 "$STATE"
# The installed copy is what the units run, so deleting the checkout cannot break a running host.
cp -a "$SRC/." "$STATE/ci-runner/"

if [ "$TOKEN_STDIN" = 1 ]; then
    [ ! -t 0 ] || die "--token-from-stdin: stdin is a terminal; pipe the token in"
    token=""
    IFS= read -r -t 10 token || die "no token on stdin within 10 s"
    token="$(printf '%s' "$token" | tr -d '[:space:]')"
    [ -n "$token" ] || die "the token on stdin was empty"
    ( umask 077; printf '%s' "$token" > "$STATE/gh-token" )
    chmod 600 "$STATE/gh-token"
    unset token
    printf 'install.sh: wrote %s (mode 600)\n' "$STATE/gh-token"
fi

image="$(./build.sh | tail -n 1)"
printf '%s\n' "$image" > "$STATE/image"

if ! docker network inspect aird-ci >/dev/null 2>&1; then
    docker network create --driver bridge --subnet 172.29.30.0/24 -o com.docker.network.bridge.name=br-aird aird-ci >/dev/null \
        || die "cannot create the aird-ci docker network (is 172.29.30.0/24 in use? check 'docker network ls')"
fi

units="$(mktemp -d)"
trap 'rm -rf "$units"' EXIT
render "$units"
for f in "$units"/*; do sudo install -m 0644 "$f" "/etc/systemd/system/$(basename "$f")"; done
sudo systemctl daemon-reload
printf 'install.sh: installed %s, image %s, %s slot(s) of %s CPUs / %s\n' "$STATE" "$image" "$SLOTS" "$CPUS" "$MEMORY"

if [ "$START" = 1 ]; then
    [ -f "$STATE/gh-token" ] || die "--start needs $STATE/gh-token (pass --token-from-stdin)"
    sudo systemctl enable --now aird-ci-firewall.service aird-ci-maintain.timer aird-ci-warm.timer
    for i in $(seq 1 "$SLOTS"); do sudo systemctl enable --now "aird-runner@${i}.service"; done
    # Only the two timers: the perf slot itself is never enabled, the window starts and stops it.
    if [ "$PERF" = 1 ]; then sudo systemctl enable --now aird-perf61k-start.timer aird-perf61k-stop.timer; fi
    printf 'install.sh: started. Pause all slots with: touch %s/PAUSE\n' "$STATE"
else
    printf 'install.sh: nothing started. To start: re-run with --start (needs %s/gh-token)\n' "$STATE"
fi
