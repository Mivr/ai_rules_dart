# Xeon CI runners for Mivr/ai_rules_dart (CI-12, CI-13, CI-16)

Ephemeral GitHub Actions runners on the two Xeon hosts (`10.42.0.244`, `10.42.0.72`), a firewall that keeps them off
the home network, and the nightly warm-up of the NativeLink remote cache (the endpoint is `install.sh --cache`; today the
owner's workstation, `10.42.0.1:47093`, data on `/data`). The speed-up
measurements that justify it are in the PR that added this directory. **Nothing here registers a runner, changes
repository settings or edits a workflow**: the manager does those steps (below).

| File | What it is |
|---|---|
| `Dockerfile`, `pins.json`, `pins.py`, `build.sh` | the runner image `aird-ci-runner:<id>`: Ubuntu 24.04 by digest, actions runner, gh, bazelisk, actionlint, yq, jq, JDK 21 and the Android SDK; every download pinned by sha256 and checked twice |
| `install-pinned-archive.sh`, `android-licenses/` | build-time helper that downloads, checks and unpacks one SDK/JDK archive; the SDK licence acceptance file |
| `sudo-shim.sh`, `entrypoint.sh` | the image's `sudo` replacement and its one-job entry point |
| `slot.py` | the supervisor of one slot: JIT-register, run one job in a hardened container, repeat |
| `seccomp-ci.json` | seccomp profile that lets Bazel's `linux-sandbox` run unprivileged |
| `firewall.sh` | egress rules of the `aird-ci` docker network |
| `install.sh`, `systemd/*` | host installer and units: N slots, firewall, weekly maintenance, nightly warm-up |
| `cache/` | the dedicated NativeLink cache (`server.json5`, `install_cache.sh`): port 47093, instance `aird`, 40 GB |
| `maintain.sh` | weekly image rebuild and prune |
| `warm_cache.sh`, `warm_in_container.sh`, `publish_seed.sh`, `dedupe_seed.py`, `sweep_overlays.sh` | CI-16: run the main workloads with cache upload on; CI-NET: publish the repository-cache seed |
| `SECURITY.md` | CI-13: the security model, with the settings the owner must make |
| `tests/` | offline tests: `python3 -m unittest discover -s ops/ci-runner/tests -p 'test_*.py'` |

Also in the repository: `.github/scripts/ci_remote_cache.sh` (the `~/.bazelrc` writer a workflow step calls on a
self-hosted runner: read-only except on pushes to main; never on fork PRs; none on `schedule`) and
`.github/scripts/ci_cache_report.sh` (the cold-vs-warm counter for the job summary).

## Host requirements

- Docker usable by the host user; `python3`; `sudo` for the units and the firewall; `iptables`.
- Unprivileged user namespaces for Bazel's `linux-sandbox`: `kernel.apparmor_restrict_unprivileged_userns=0`
  (both Xeons already have it; `install.sh` refuses a host without it, because Bazel would silently fall back to
  `processwrapper-sandbox`).
- `/dev/kvm` and a `kvm` group for the Android emulator legs (`--no-kvm` otherwise).
- Free RAM: the slots default to 12 CPUs / 24 GB each, 2 per host (the live .244 layout is 4 slots of 5 CPUs / 8 GB, see Capacity). Both hosts also run NativeLink workers
  (20-23 GB) and parked control-pipeline runners; sums of limits exceed the threads, RAM is the binding resource.

## Install (manager, after review)

1. Create the token (see SECURITY.md, "The credential") and pipe it in; never type it on a command line:
   `cat token-file | ssh mihail@HOST 'git clone ... && ~/ai_rules_dart/ops/ci-runner/install.sh --token-from-stdin'`
   (without `--start` this installs units and builds the image and starts nothing).
1b. On the cache host (today the workstation, 10.42.0.1): `ops/ci-runner/cache/install_cache.sh 10.42.0.1 /data/aird-ci` starts the
    cache container `aird-ci-cache`; the hosts are then installed with `install.sh --cache 10.42.0.1:47093` (required, no default).
2. Check: `docker images 'aird-ci-runner'`, `systemctl cat aird-runner@.service`, `sudo ./firewall.sh check` after
   `systemctl start aird-ci-firewall`.
3. `install.sh --start`, then `gh api repos/Mivr/ai_rules_dart/actions/runners --jq '.runners[].name'` lists the
   idle `aird-<host>-<n>-...` runners.
4. Owner settings from SECURITY.md (read-only token for PRs, approval for outside contributors), then the
   kill switches below.

Roll back: `gh variable set CI_LINUX_RUNNER --body hosted`; `touch ~/aird-runner/PAUSE`;
`sudo systemctl disable --now 'aird-runner@*' aird-ci-warm.timer`; `sudo ./firewall.sh remove`.

## Limits of the hosted-image replacement

The image has no Docker. `e2e/apple_pin` ("the pin in its container") and anything else that runs `docker` must stay
on a hosted runner. Steps that call `sudo` get the shim: `sysctl -w` of the two userns keys is verified (not
written), the android-ndk action's `sudo install -m 0644 <f> /etc/bazel.bazelrc` works, and the KVM udev rule, swap
and `udevadm` steps are skipped with a log line; anything else fails with "refused". `free-disk` (removes
preinstalled SDKs and prunes docker images with `sudo rm -rf`/`docker`) must not run on these runners.
The Android toolchain of the hosted image is in this one (CI-IMG), as the hosted image sets it: `JAVA_HOME=/opt/jdk`
(Temurin 21), `ANDROID_HOME=ANDROID_SDK_ROOT=/opt/android-sdk`, `ANDROID_NDK_HOME=ANDROID_NDK_ROOT=ANDROID_NDK_LATEST_HOME`
`=/opt/android-sdk/ndk/28.2.13676358`, with cmdline-tools 23.0, platform-tools 37.0.3, platforms 34, 35 and 36,
build-tools 35.0.0 and 36.0.0 and the NDK, so the `android-ndk` action finds everything installed and downloads
nothing. Node, Chrome and Xvfb of the hosted image are not here.

How the SDK is in the image, and why: baked into the image, one layer per pin (a version bump rebuilds only its layer
and the ones after it), owned by the runner user so the action's `sdkmanager` fallback can write. Not a mounted
volume: the slots would share it and one job could change it for the next. Each archive is downloaded from
`dl.google.com` by URL and checked against the sha256 in `pins.json`, not installed by `sdkmanager` (which checks only
the sha1 that Google's own manifest names). Size: about 3.5 GB on top of 1.8 GB; the layers are shared by all slots.
The emulator and its system image are not in the SDK on purpose: `flutter/private/android_headless_runtime_repo.bzl`
fetches its own pinned emulator, platform-tools and `aosp_atd` API 35 image through Bazel. Those 0.5 GB are a
download per cold container. AGP downloads CMake on demand into the SDK.

The job container mounts an 8 GB tmpfs on `/tmp` (slot.py), and the e2e runner puts the output base and the emulator's
AVD under the temp directory; the emulator then stops with "Your device does not have enough disk space". The image
therefore sets `TMPDIR=/home/runner/tmp` (the container's disk) for every job; `/tmp` stays the tmpfs.

Measured 2026-12-05 on 10.42.0.72, image `aird-ci-runner:8e168f6616a3`, run the way a slot runs it (`--cpus 10
--cpuset-cpus 20-29 --memory 16g`, `/dev/kvm`, the 8 GB `/tmp` tmpfs, TMPDIR from the image; no remote cache, cold; both
real slots were busy, host load average 40-52): the `integration_android` leg's steps took 181 s (build `//tools/e2e_runner`)
+ 1259 s (workspace) = 24 min, and all six tests passed (46-96 s each). An earlier run with 12 CPUs / 24 GB at load 22 took
14.1 min. The hosted median of the whole job is 13.2 min, so on a loaded host the leg is not faster than hosted;
the warm remote cache (CI-17) and an unloaded host are what should change that.

## The cache endpoint (CI-CACHE-EP)

`install.sh --cache HOST:PORT` is the one place the remote cache is named. It feeds the firewall unit, the slot units
(`slot.py --cache-endpoint`, which starts each job container with `-e AIRD_CACHE_ENDPOINT=HOST:PORT`; the actions runner
passes its environment to every step) and the warm-up unit (`Environment=AIRD_CACHE_ENDPOINT=`). `ci_remote_cache.sh` has
no default address: without the variable a job runs cold with a `::warning::`, and `warm_cache.sh` refuses to start.

## Downloads (CI-NET)

A job container starts with no Bazel repository cache, so it used to download everything a hosted job restores. Two
things changed, both in `.github/scripts/ci_remote_cache.sh` (Xeon runners only, whatever the remote-cache mode):

- `common --experimental_repository_downloader_retries=5` and `--http_timeout_scaling=2`: a transient `Connect timed
  out` or TLS handshake timeout from bcr.bazel.build, github.com, storage.googleapis.com or proxy.golang.org is retried.
- `--repository_cache` is a per-job writable directory over the host cache `$STATE/ro-cache/repos`, which every slot
  mounts read-only at `/opt/aird-cache/repos` (slot.py `--ro-cache`). With `--repo-overlay-dir DIR` slot.py gives each
  job a docker local volume that is an overlayfs: the seed (resolved when the job starts) is the lower directory, an
  empty per-job directory under DIR the upper one, and the volume is mounted at `/home/runner/.cache/aird-repos`
  (`AIRD_REPO_OVERLAY`, which `ci_remote_cache.sh` makes the repository cache). Nothing is copied: the job sees the
  seed's downloads and its unpacked repositories at once, and the volume and the upper directory are removed after
  the job. Measured on .244 on 2026-12-06 for the integration_android workspace (`bazel build --nobuild`, 4 CPUs): empty
  cache 33 min, a copy of the seed 20+ min to make (11 GB, the copy alone), read-only seed with an empty contents cache
  15 min, the overlay 2.3 min (the same as a filled cache in place). A seed without the unpacked repositories is
  15 min, so `publish_seed.sh` keeps `contents/` (`AIRD_SEED_KEEP_CONTENTS=0` drops it for slots without overlays).
  The upper directory is made mode 777 (slot.py is not root and cannot chown to the image's runner uid; the parent is
  711), and `ci_remote_cache.sh` proves the overlay writable before Bazel starts (`::error::`, exit 1). A slot with
  no seed passes `AIRD_REPO_OVERLAY_MISSING=1`, and the job prints `::warning::` and a COLD line in its summary; a
  seed older than `AIRD_SEED_MAX_AGE_DAYS` (3) does the same (STALE SEED), because the warm-up skips itself below 16 GB
  available memory or `AIRD_WARM_MIN_FREE_GB` (45) free disk. At start a slot removes the volumes and directories of
  its own earlier jobs (`<slot>-*`); the weekly `sweep_overlays.sh` (from `maintain.sh`) removes any older than the
  longest job plus an hour, never a younger one (a volume removed between `docker volume create` and `docker run`
  would be replaced by an empty plain volume, and the job would run cold without a word). A volume that cannot be
  removed after 5 tries keeps its directory.
  Before it measures, `publish_seed.sh` hardlinks identical files (`dedupe_seed.py`; `AIRD_SEED_DEDUPE=0` skips it): the
  warm-up unpacks the same SDK once per workspace and about half of `contents/` was copies (a 29.5 GB seed on
  2026-12-07 was refused at 24.5 GB). `warm_cache.sh` also removes seed directories that were never published, once
  they are older than `AIRD_SEED_KEEP_SECONDS`. Neither script removes a seed that a slot's `aird-repos-*` overlay volume
  has as its lowerdir (`seed_in_use.sh`; an idle slot holds it for days), and both remove nothing when docker cannot be asked. A refusal names the three largest parts.
  Disk: `publish_seed.sh` refuses a seed over `AIRD_SEED_MAX_TOTAL_MB` (24576, `content_addressable` and `contents/`
  together; the 16 GB cap prunes `content_addressable` only) or with less than `AIRD_SEED_MIN_FREE_MB` (20480) free,
  and prints the total. A replaced seed is deleted by age, `AIRD_SEED_KEEP_SECONDS` (8 h, over the 7 h job limit)
  after it was replaced, not by count. Worst case on disk: two seeds (about 24 GB) plus the overlays of running jobs.
  `ci_remote_cache.sh` also switches on the remote-cache flags of the leg (ro on a PR, warm on a main push): the
  guarded step in `e2e-linux-android` is not only the repository cache.
  Without `--repo-overlay-dir` the job copies `content_addressable/` of the seed with `cp --reflink=auto
  --no-preserve=mode` (Bazel's read-only entries become writable); a failed or partial copy warns and the job runs
  cold. Hardlinks do not work across the bind mount.
  The nightly `warm_cache.sh` mounts `$STATE/ro-cache` writable and fills a new `repos.<time>` directory
  (`AIRD_CACHE_MODE=warm` makes the script use `AIRD_REPO_CACHE_SEED` as the repository cache), then
  `publish_seed.sh` prunes the oldest `content_addressable` files above `AIRD_SEED_MAX_MB` and swaps the `repos`
  symlink with an atomic rename; the previous directory stays one round for a job still using it. A fresh directory
  every night also forgets what main no longer fetches. Gazelle's Go modules come through Bazel's downloader, so the
  same cache covers them; `GOPROXY` is unchanged.

## Which jobs run here (CI-14), and the two kill switches

Two repository variables, both unset by default, which means every job runs on its hosted runner. Only the value
`xeon` routes; anything else (`hosted`, empty, a typo) is hosted. The pull request switch is for jobs of the pull
request workflows only; the other for the Full workflows.

| Variable | Routes (to `self-hosted, linux, x64, aird-xeon`) | When |
|---|---|---|
| `CI_LINUX_RUNNER` | `dart-full.yaml`: `coverage`, `flake-sweep-nightly` | push to main, nightly, dispatch, release gate (never a fork pull request) |
| `CI_LINUX_RUNNER` | `flutter-full.yaml`: `e2e-linux-nightly` (android_example) | same as above |
| `CI_PR_RUNNER` | `dart-ci.yaml`: `test (ubuntu-latest, shard 1)` and `shard 2`, `e2e-floor (shard 3)`, `flake-sweep` (same expression, runs on pushes to main only, hosted); `flutter-ci.yaml`: none (the `E2E Linux Android` legs run hosted) | same-repository pull requests only |

Fork pull requests are always hosted: both expressions compare `github.event.pull_request.head.repo.full_name` with
`github.repository`. A job that is not routed keeps the `runs-on` it had (`ubuntu-latest`). The jobs that name a
matrix flag (`xeon: true`) in `dart-ci.yaml` keep `matrix.os` for the other legs.

Set and unset: `gh variable set CI_PR_RUNNER --body xeon`, `gh variable delete CI_PR_RUNNER`. A value is read when
a job is queued, so a running job is not moved; a job already queued for a runner that is offline stays queued, so
flip the variable and re-run it. Check where a job ran: `gh run view <id> --json jobs --jq '.jobs[]|[.name,.runnerName]'`.

Capacity (the live layout of .244, 56 CPUs / 62 GB, installed 2026-12-06): **4 PR slots of 5 CPUs / 8 GB** (`install.sh --slots 4 --cpus 5
--memory 8g`), on CPUs 26-45: slot 1 is 41-45, slot 2 36-40, slot 3 31-35, slot 4 26-30. `--cpuset auto` packs the slots from the top of
the host's CPU count, which would put them on 46-55; the drop-in `/etc/systemd/system/aird-runner@.service.d/host-cpus.conf`
(`Environment=AIRD_SLOT_HOST_CPUS=46`, read by `slot.py`) lowers that top so CPUs 46-55 stay free. They hold the nightly warm-up (23:30 to
about 01:30, below) and, by day, other lanes; the perf61k slot (CPUs `18-27,46-55`, 28 GB) runs only in its 02:00-06:30 window, while both
the PR slots and the warm-up are stopped. Bazel inside a slot sees the container (HOST_CPUS 5, HOST_RAM 8 GB), so the routed jobs size
their servers from it (`xeon_heap`, `xeon_memory`, `xeon_worker_mb` in `dart-ci.yaml`). A pull request routes 3 Dart jobs (`test` Ubuntu
shards 1 and 2, `e2e-floor` shard 3; `flake-sweep` has the expression but runs on main pushes only since #165), no Flutter job: that is 3 of
the 4 slots, so a second PR queues for the rest. The other `test` and `e2e-floor` shards, the Flutter legs and the Windows shards stay hosted.
Do not route more jobs per PR than there are slots. `xeon_route_test.py` (`.github/workflows/`) pins the routed set, the memory budget and
that no fork, push, schedule or tag path can reach the Xeon.

Android legs are routed by the `xeon: true` line of a leg in the matrix of `e2e-linux-android` in `flutter-ci.yaml`:
add the line to move one. None is routed now: `integration_android` (emulator, the leg that lost hosted runners 3 of
104 times) and `gradle models 1` (1 of 44) were routed while the slots were 10 CPUs / 16 GB; an emulator leg
wants that size, which the 4 x 5 CPU / 8 GB layout does not have. The lane agents' Bazel (about 20 GB each) runs
on the same hosts. Steps that only make sense on hosted
runners: the KVM udev rule and the swap steps are answered (skipped, loudly) by the sudo shim, and the `free-disk`
step of `e2e-linux-nightly` carries `if: runner.environment == 'github-hosted'`.

Not routed, and why: `aar_host` and `gradle models 2` and `3` of `flutter-ci.yaml` and the dev-only
`e2e-android-linux-sandbox` (capacity); the Flutter CI Linux legs measured no cold gain (CI-18: 559 s against 525 s
hosted) and wait for the remote cache (CI-17); `free-disk`, Docker, Windows and macOS stay hosted. A job moved here
later that has a `free-disk`, swap or KVM-udev step needs `if: runner.environment == 'github-hosted'` on a step the
shim does not answer.

**The nightly warm-up** (`aird-ci-warm.timer`, `warm_cache.sh`) starts at 23:30 EET (up to 15 minutes later), runs in a container pinned to CPUs 46-55 with 16 GB (`AIRD_WARM_CPUSET`, `AIRD_WARM_CPUS`, `AIRD_WARM_MEMORY` in the unit change that; an empty `AIRD_WARM_CPUSET` leaves it unpinned) and the unit's `TimeoutStartSec=2h` ends it before the 02:00 perf61k window. It ran 74+ minutes at 12 unpinned CPUs / 24 GB, which collided with the window and with the PR slots. A killed run publishes nothing (the old seed stays). `tests/test_scripts.py` pins the flags and that the timer plus timeout end before 02:00.

## The perf61k night slot (PERF-GATE-61k-b)

An opt-in third slot (`install.sh --perf-slot`, default off) that runs the nightly 61k performance gate
(`rules_dart/ai-docs/performance/perf-gate-61k.md`, `.github/workflows/dart-perf-61k.yaml`) alone on the host, at night.
Nothing here is deployed by the change that adds it; the manager installs it.

**Label.** `self-hosted, linux, x64, perf61k`, and NOT `aird-xeon`. A runner takes every job whose labels are a subset of
its own, so a perf slot that also carried `aird-xeon` would run pull request jobs; `slot.py` refuses that combination, and
a PR job (which asks for `aird-xeon`) can never land on it. The workflow's `runs-on` is the same four labels.

**What the slot gets** (`systemd-perf/aird-runner-perf.service`, one unit, never enabled):

| | |
|---|---|
| CPUs | `18-27,46-55`: 10 physical cores with both SMT siblings (cpu N and N+28), all on NUMA node 1 (node 1 is 14-27,42-55 on the E5-2690 v4 host), `--cpus 20` so `nproc` in the job is 20 |
| Memory | 28g (`--memory-swap` equal, no swap); the clean build peaks at 15 GB, the rest is page cache and the Bazel server. `/proc/meminfo` on the host showed 62 GB total, about 40 GB available by day |
| Warm workspace | `<state>/perf61k/work` mounted at `/var/lib/aird-perf61k` (the generated app and its output base; `PERF_SCRATCH` of the workflow); the window writes `window.json` there (cpuset, load, free disk, governors, turbo) |
| Disk cache | `<state>/perf61k/cache` mounted at `/var/cache/aird-perf61k`, private to this slot (no PR job mounts it) |
| Network | the `aird-ci` network and firewall like every slot; no remote-cache endpoint and no read-only repository seed (the flows must measure local work) |
| Job limit | 16200 s (4.5 h); the workflow's `timeout-minutes` is 240 |

**Why those CPUs.** Read-only inspection of .244 (2026-12-06, when there were 2 PR slots: slot 1 `46-55`, slot 2 `36-45`; today 4 slots sit on 26-45 and 46-55 are the warm-up's): the lane agents' referee worker `0-15`, another lane container `32-35`; by day the lanes use 0-35. `18-27,46-55` is whole cores (sibling pairs), on one NUMA node, shares no CPU or SMT sibling with the referee worker (0-15, 28-43) or the lane container (32-35, which is the siblings of 4-7), and overlaps only CPUs 46-55 (the warm-up's, which ends before 02:00), PR slot 4's CPUs 26-27 and the siblings of lane CPUs 18-27: all idle in the window, the PR slots because they are drained. `--perf-cpuset` changes it.

**The window** (host zone `Europe/Sofia`, EET = UTC+2 in winter, UTC+3 in summer; the timers say the zone, so the clock setting cannot move them):

| Time (EET) | Unit | What |
|---|---|---|
| 02:00 | `aird-perf61k-start.timer` -> `.service` (`perf_window.py start`) | (1) Writes `/run/aird-perf61k/PAUSE-PR`: the PR slots (`--pause-file`) stop registering runners. It is under `/run` (tmpfs), so a reboot in the window can never keep them paused. (2) Waits 45 s, one slot round, for a slot that was mid-registration (invisible to `docker ps`). (3) Looks at the CI containers (label `aird-ci=1`): a PR container that runs a job (has a `Runner.Worker`) is WAITED for, never killed; the cache warm-up (`aird-warm-*`, which has no slot label) is waited for; an idle PR container is retired by first DEREGISTERING its runner with GitHub (the API answers 422 for a runner that has a job, so none can be assigned between the check and the removal), re-checking, then `docker rm -f`; a container that vanishes between two calls counts as gone. (4) Watches the perf CPUs for 30 s: if their mean use is over `--perf-max-cpu-util` (10 %) or processes allowed on them (`Cpus_allowed_list` includes one of them, other than the perf job) use more than 0.5 cores, it waits and looks again, naming the processes. (5) 40 GB free. (6) Writes `window.json`, starts `aird-runner-perf.service` (which starts the sampler). If this is not true by 03:00, or a hand `PAUSE` exists, **the night is skipped**: PR slots resume, nothing starts, the reason is in `journalctl -u aird-perf61k-start` and `<state>/perf61k/last-skip.txt`. **After 2 skipped nights in a row the unit FAILS (exit 3) with an `ALERT` line at priority err**, so `systemctl --failed` and the journal show that the gate is not running. Not `Persistent`: a missed 02:00 is never run in the morning |
| 06:30 | `aird-perf61k-stop.timer` -> `.service` (`perf_window.py stop`) | Writes `PAUSE-PERF` (no new perf job); waits up to 1800 s for a running one (`HARD STOP` in the log when it overruns: 07:00); stops the unit (`ExecStopPost` removes the container; the sampler stops with it). `Persistent`: after a reboot in the window the stop still runs |

**The PR route follows the pause.** `runs-on` has no time of day, so while `PAUSE-PR` exists PR jobs must not go to `aird-xeon`. `start` sets the repo variable `CI_PR_RUNNER` to `hosted` when it is `xeon` (saving `xeon` in `<state>/perf61k/route-prev`); every exit that resumes the PR slots (`stop`, a skipped night, `guard`) sets it back to `xeon` only when `route-prev` says so and the variable is still `hosted` (a value someone changed meanwhile is left alone). The token is read from the token file inside the script and goes in a request header only. An API failure is an `ERROR route` line in the journal, the night goes on, and the state file stays so the next resume retries. A job already queued to `aird-xeon` at 01:59 is not re-routed: it waits for the PR slots until 06:30.

**The PR slots are always resumed.** Every way out of `start` and `stop` removes `PAUSE-PR` unless the perf unit is running: a `try/finally` around each command body, a SIGTERM handler (systemd's timeout), an `ExecStopPost=` `perf_window.py guard` on both services (a crash or SIGKILL) that removes it unless `aird-runner-perf.service` is active, and `/run` itself on reboot. `stop` stops the perf unit even when waiting for the job failed. `tests/test_perf_window.py` has a test for each failure path (docker, the GitHub API, a bad volume, `systemctl`, SIGTERM).

**Polluted nights.** `aird-perf61k-sampler.service` (`PartOf` the perf unit) writes one JSON line per 10 s to `<state>/perf61k/work/cpu-samples.jsonl` (visible to the job as `/var/lib/aird-perf61k/cpu-samples.jsonl`, next to `window.json`): the mean use of the perf CPUs and the CPU time (cores) of every process allowed on them that is not in the perf job's container. `bench gate --samples=` reads it: among the samples taken while the job container existed, 20 % with more than 0.5 cores of foreign CPU time make the night unusable (never red, never a baseline). Both numbers are guesses until an idle night is measured.

**Rotation, a dead sampler, a crash-looping unit.** `start` renames the previous `cpu-samples.jsonl` to `cpu-samples.<stamp>.jsonl` (two weeks kept) before the unit starts, and `window.json` carries `started_epoch`; `bench gate --window-json=` ignores any sample older than that. The workflow fails the judging step when `cpu-samples.jsonl` or `window.json` is missing (`pollution unchecked`): a dead sampler is red, not silent. `bench gate` also fails after 2 nights in a row on which no flow produced a usable number (`--max-unusable-nights`), and says so in the summary. A perf unit that crash-loops keeps `PAUSE-PR` set, so the PR slots stay paused until the 06:30 stop timer resumes them; watch for that on a night the unit restarts repeatedly.

Why 02:00 to 06:30: a dispatch's `timeout-minutes` is 240, a start no later than 03:00 ends by 07:00; a sample of the last 100 pull request `Dart CI` runs (UTC+2 hours) started 3, 6, 3, 8 and 5 runs in hours 01 to 05 and none in hours 15 to 22 of the sample, so there is no hour the PR slots are certainly idle: the drain (wait or skip) is what protects them. The Sunday image rebuild (`aird-ci-maintain.timer`) moved from `Sun 03:30` to `Sun 07:30` so the weekly clean build is not rebuilt under. The cache warm-up (`01:15` plus up to 15 minutes) ends before the window or the load check holds the start back.

**A PR job started in the window waits** (the PR slots are paused from 02:00 to the end of the run, up to 06:30). The previous behaviour of routing it to hosted runners is unchanged when the variable is `hosted`.

**Not isolated by this change:** the other containers on the host that have no cpuset (`nativelink-worker` 54 CPUs, the `rdf-*` gate runners) are not moved off the perf CPUs; the 30 s CPU watch before the start (and the sampler during the night) is what finds them. If they use those CPUs at 02:00 the night is skipped, so a busy host costs a night, not a bad number. `--perf-max-cpu-util` (10 %) and the 0.5 cores of foreign work are guesses until an idle night has been measured. Lane agents are asked to keep off CPUs 18-27 and 46-55 from 02:00 to 07:00 EET.

**Governor.** Not toggled. Read-only on .244: driver `intel_cpufreq` (intel_pstate in passive mode), `scaling_governor` is already `performance` on the CPUs checked (0, 20, 40, 55), `intel_pstate/no_turbo` is 0 (turbo on, which is what developers see; the gate judges change). A toggle would only be built if a later host showed otherwise: `perf_window.py` records the governors of the perf cpuset and the turbo flag in `window.json`, warns if one is not `performance`, and never writes to cpufreq.

**Install and roll back** (the manager, with sudo): `install.sh ... --cache 10.42.0.1:47093 --perf-slot [--start]`. `--perf-slot` creates `<state>/perf61k/{work,cache}`, renders and installs the six units (the perf slot, the sampler, two timers and their two services) and (with `--start`) enables the two timers only. Check: `systemctl list-timers 'aird-perf61k-*'`, `systemd-analyze calendar '*-*-* 02:00:00 Europe/Sofia'`. Dry run of the start without waiting: `sudo systemctl start aird-perf61k-start.service` (it drains and starts the slot at once; `systemctl start aird-perf61k-stop.service` closes it). Roll back: `sudo systemctl disable --now aird-perf61k-start.timer aird-perf61k-stop.timer; sudo systemctl start aird-perf61k-stop.service; rm -f <state>/PAUSE-PR` (the stop service also resumes the PR slots). Install without `--perf-slot` leaves installed perf units as they are.
