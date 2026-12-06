# Security model of the Xeon CI runners (CI-13)

`Mivr/ai_rules_dart` is a public repository. GitHub's guidance is not to use self-hosted runners with public
repositories, because a pull request can change a workflow and run code on the host. This file lists what keeps
that from happening here. **All items are required before any job is routed to a Xeon.** Items marked OD need the
owner (repository settings or a credential); the rest are enforced by files in this directory.

## What can run on a Xeon

Only jobs whose `runs-on` selects the `aird-xeon` label, and a job selects it only through the expression of CI-14:

```yaml
runs-on: ${{ (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository)
             && vars.CI_LINUX_RUNNER == 'xeon' && fromJSON('["self-hosted","linux","x64","aird-xeon"]') || 'ubuntu-latest' }}
```

1. **No fork code.** A pull request from another repository gets `ubuntu-latest`. The workflows must not use
   `pull_request_target` (grep before CI-14 lands; none today). Defence in depth: `ci_remote_cache.sh` exits 1 with
   an error when a `pull_request` job on a self-hosted runner has a head repository other than this one.
2. **Label discipline.** The slots register with `self-hosted, linux, x64, aird-xeon`; `slot.py` refuses a label
   set without `aird-xeon`, so a bare `runs-on: [self-hosted, linux]` job of another repository cannot land here.
3. **Kill switch.** The repository variable `CI_LINUX_RUNNER` (`hosted` or `xeon`) is read in `runs-on`. One
   `gh variable set CI_LINUX_RUNNER --body hosted` sends every new job back to hosted runners. On the host,
   `touch ~/aird-runner/PAUSE` stops the slots from registering new runners (a running job finishes). A runner that
   is offline leaves a job queued: GitHub cannot fall back by itself, so flip the variable (or run the watchdog of
   CI-14, which needs an admin token on the host: OD).
4. **Repository settings (OD):** keep "Require approval for all external contributors" on; set the workflow token
   to read-only ("Send write tokens to workflows from pull requests" off, default `GITHUB_TOKEN` permissions
   read-only). No secret exists in these jobs; they use only `GITHUB_TOKEN`.

## Isolation of a job

| Control | Where |
|---|---|
| Ephemeral: one job per container, `docker run --rm`, fresh anonymous work volume, runner registered by a single-use JIT configuration | `slot.py`, `entrypoint.sh` |
| No docker socket, no docker client, no `--privileged`, `--cap-drop ALL`, `no-new-privileges` | `slot.py` |
| No host mounts except an optional **read-only** cache directory (`/opt/aird-cache`) | `slot.py` |
| CPU, memory (no swap) and pids limits on every container | `slot.py`, `warm_cache.sh` |
| Seccomp: Docker's default profile plus `clone`/`unshare`/`setns`/`mount`/`umount`/`pivot_root`/`sethostname`/`setdomainname`, so Bazel's `linux-sandbox` works; io_uring, keyctl and bpf stay blocked. AppArmor `unconfined` and `systempaths=unconfined` are needed for the sandbox's mounts and `/proc` | `seccomp-ci.json` (copy of the control repo's `seccomp-gate.json`, from Docker's profile at moby/profiles 6fe7deb1) |
| No root and no `sudo` in the image: `/usr/local/bin/sudo` is a shim that allows exactly the calls the workflows make and prints what it skipped or refuses | `sudo-shim.sh` |
| `/dev/kvm` is passed in only for slots started with a kvm group (Android emulator legs); `--no-kvm` removes it | `install.sh` |
| Egress firewall: containers reach the internet, DNS and the one cache endpoint named by `install.sh --cache HOST:PORT` (required, no default; today `10.42.0.1:47093`, the owner's workstation, data on `/data`), and nothing in 10/8, 172.16/12, 192.168/16, 169.254/16 or 100.64/10, including the host itself and other containers | `firewall.sh`, unit `aird-ci-firewall.service` |
| Images: every download pinned by version and sha256, checked in the build; base image pinned by digest; weekly rebuild and prune | `pins.json`, `Dockerfile`, `maintain.sh` |

What a hostile job can still do: use the container's CPU and memory up to its limits for up to the 7 hour job
limit (`--max-job-seconds`), reach the internet, read and write the remote cache **if** it gets the write flag (see
below), read its own runner credentials (single use, deleted by GitHub after the job). It cannot reach the home
network, the Docker daemon, the host's files or the other containers. Because untrusted code never reaches a Xeon
(item 1), these are the residual risks of **trusted** branches only.

## The cache and poisoning

Everything in the cache is addressed by content and action key, so a blob cannot be replaced, but a hostile job
that may write could publish a wrong *action result* for a key a later job looks up. Therefore (CI-13 (4)):

- Only `push` to `refs/heads/main` and the host's own warm-up (`AIRD_CACHE_MODE=warm`, `warm_cache.sh`) upload.
  A pull request from this repository and a push to another branch read only
  (`--remote_upload_local_results=false`). `schedule` and `uncached` dispatches use no remote cache at all, so the
  nightly stays cold and still catches what a cache would hide.
- Keyspace: `--remote_instance_name=aird` and `--remote_default_exec_properties=aird_image=<image id>`. The image id
  changes with the pins, Dockerfile, shim and entrypoint, so a toolchain image change starts a fresh keyspace. The
  cache is the dedicated NativeLink of `cache/` on port 47093; it has no authentication and no TLS, and the firewall
  lets runner containers reach nothing else on the LAN. The shared referee server (47092) is not used: it serves only
  the empty instance name. A cache hit is not a proof the gate may trust blindly: tests tagged `external`/`no-cache`
  still rerun.
- **Known limit: read-only for pull requests is enforced by the client only.** `ci_remote_cache.sh` writes
  `--remote_upload_local_results=false` for them, but the server accepts writes from any address that can reach it, so a
  job that edits its own `~/.bazelrc` (or calls the cache directly) could still write. The posture is the same as it was
  on the Xeon host: the cache binds the Xeon LAN address only (today 10.42.0.1) and the firewall lets containers reach
  nothing else. Server-side write protection (a separate read-only endpoint or credentials) is a follow-up idea.
- OD (CI-15): the cache is on a private LAN and unreachable from hosted runners, so macOS and Windows stay cold.
  Do not expose it publicly without an authenticating front.

## The credential

The slots need one long-lived credential to create JIT runner configurations: a fine-grained personal access token
limited to `Mivr/ai_rules_dart` with **Administration: read and write** (runner registration) and **Variables: read and write** (the perf night window sets `CI_PR_RUNNER` to `hosted` at 02:00 and back to `xeon` at 06:30, see README) and nothing else (OD). The second use widens what the host token does: it can change that one repo variable, which routes PR jobs. Without the Variables permission the switch logs `ERROR route` every night and stays inert; the live token is a classic login token that has it It lives in
`~/aird-runner/gh-token` (mode 600, directory 700), is read by `slot.py` only, is never passed to a container,
never printed, and `slot.py` refuses a token file that other users can read. Rotate it by replacing the file; the
slots read it before each job. Revoking it stops new runners at once.

## Weekly maintenance and re-review

`aird-ci-maintain.timer` rebuilds the image from the pins (so apt security updates land), moves the slots to it and
removes old images and stale `aird-ci=1` containers. Review this file again when any of these change: who can push
branches to the repository, the workflow set (`pull_request_target`, new `workflow_run` triggers), the cache
endpoint, or the token's scope.
