# Xeon CI runners for Mivr/ai_rules_dart (CI-12, CI-13, CI-16)

Ephemeral GitHub Actions runners on the two Xeon hosts (`10.42.0.244`, `10.42.0.72`), a firewall that keeps them off
the home network, and the nightly warm-up of the NativeLink remote cache at `10.42.0.72:47093`. The speed-up
measurements that justify it are in the PR that added this directory. **Nothing here registers a runner, changes
repository settings or edits a workflow**: the manager does those steps (below).

| File | What it is |
|---|---|
| `Dockerfile`, `pins.json`, `pins.py`, `build.sh` | the runner image `aird-ci-runner:<id>`: Ubuntu 24.04 by digest, actions runner, gh, bazelisk, actionlint, yq, jq; every download pinned by sha256 and checked twice |
| `sudo-shim.sh`, `entrypoint.sh` | the image's `sudo` replacement and its one-job entry point |
| `slot.py` | the supervisor of one slot: JIT-register, run one job in a hardened container, repeat |
| `seccomp-ci.json` | seccomp profile that lets Bazel's `linux-sandbox` run unprivileged |
| `firewall.sh` | egress rules of the `aird-ci` docker network |
| `install.sh`, `systemd/*` | host installer and units: N slots, firewall, weekly maintenance, nightly warm-up |
| `cache/` | the dedicated NativeLink cache (`server.json5`, `install_cache.sh`): port 47093, instance `aird`, 40 GB |
| `maintain.sh` | weekly image rebuild and prune |
| `warm_cache.sh`, `warm_in_container.sh` | CI-16: run the main workloads with cache upload on |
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
- Free RAM: the slots default to 12 CPUs / 24 GB each, 2 per host. Both hosts also run NativeLink workers
  (20-23 GB) and parked control-pipeline runners; sums of limits exceed the threads, RAM is the binding resource.

## Install (manager, after review)

1. Create the token (see SECURITY.md, "The credential") and pipe it in; never type it on a command line:
   `cat token-file | ssh mihail@HOST 'git clone ... && ~/ai_rules_dart/ops/ci-runner/install.sh --token-from-stdin'`
   (without `--start` this installs units and builds the image and starts nothing).
1b. On 10.42.0.72: `ops/ci-runner/cache/install_cache.sh 10.42.0.72` starts the cache container `aird-ci-cache`.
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
Preinstalled Android SDK/NDK, Node, Chrome and Xvfb of the hosted image are **not** in this image: legs that need
them install them with the repository's own actions (android-ndk does) or stay hosted.

## Which jobs run here (CI-14), and the two kill switches

Two repository variables, both unset by default, which means every job runs on its hosted runner. Only the value
`xeon` routes; anything else (`hosted`, empty, a typo) is hosted. The pull request switch is for jobs of the pull
request workflows only; the other for the Full workflows.

| Variable | Routes (to `self-hosted, linux, x64, aird-xeon`) | When |
|---|---|---|
| `CI_LINUX_RUNNER` | `dart-full.yaml`: `coverage`, `flake-sweep-nightly` | push to main, nightly, dispatch, release gate (never a fork pull request) |
| `CI_PR_RUNNER` | `dart-ci.yaml`: `test (ubuntu-latest, shard 1)`, `e2e-floor (shard 3)`, `flake-sweep` | same-repository pull requests only |

Fork pull requests are always hosted: both expressions compare `github.event.pull_request.head.repo.full_name` with
`github.repository`. A job that is not routed keeps the `runs-on` it had (`ubuntu-latest`). The jobs that name a
matrix flag (`xeon: true`) in `dart-ci.yaml` keep `matrix.os` for the other legs.

Set and unset: `gh variable set CI_PR_RUNNER --body xeon`, `gh variable delete CI_PR_RUNNER`. A value is read when
a job is queued, so a running job is not moved; a job already queued for a runner that is offline stays queued, so
flip the variable and re-run it. Check where a job ran: `gh run view <id> --json jobs --jq '.jobs[]|[.name,.runnerName]'`.

Capacity: 4 slots (2 per host). A pull request routes 3 jobs at once (shard 1, floor shard 3, flake-sweep), so a
second pull request queues behind it; the Full run routes 2. Do not route more jobs without more slots.

Not routed, and why: the Android legs (`gradle models`, `integration_android`, `aar_host`, Flutter Full's
`e2e-linux-nightly` and `e2e-android-linux-sandbox`) need `ANDROID_HOME` with `cmdline-tools`, which this image does
not have (the `android-ndk` action stops with "ANDROID_HOME is not set"); the Flutter CI Linux legs measured no
cold gain (CI-18: 559 s against 525 s hosted) and wait for the remote cache (CI-17); `free-disk`, Docker, Windows and
macOS stay hosted. A job moved here later that has a `free-disk`, swap or KVM-udev step needs
`if: runner.environment == 'github-hosted'` on that step.
