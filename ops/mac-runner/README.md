# The Mac mini as an optional fast macOS runner

The agent pipeline (`.github/agents/`) runs macOS work on the Mac mini when it is online and on
hosted `macos-26` when it is not. Nothing requires the Mac mini: it is faster (warm Bazel
caches, bare-metal Apple silicon, which is also where host-specific failures such as #191 show
up), and that is all.

## How a job finds it

`.github/workflows/runner-route.yaml` picks the runner. The Mac mini reports in: `heartbeat.sh`,
run by launchd every 2 minutes, writes the epoch time to the repository variable
`MAC_RUNNER_HEARTBEAT` while the runner's listener process is up. A heartbeat older than 5
minutes sends jobs to hosted macOS. Jobs from untrusted issues never take the Mac mini.

## Install (once, on the Mac mini)

1. Register the runner (Settings > Actions > Runners > New self-hosted runner, macOS ARM64) in
   a folder on the SSD, with the label `ai-rules-mac`:
   `./config.sh --url https://github.com/Mivr/ai_rules_dart --token <token> --labels ai-rules-mac`.
2. From a checkout that stays (the heartbeat sets a repository variable, so its `gh` login must
   be a repository admin):

   ```bash
   ops/mac-runner/install.sh /Volumes/SSD/gh-runner/runner
   ```

   It builds `runner-launcher`, installs the job hooks and the heartbeat, and makes the runner a
   launchd service that starts at login.

   Verified on the Mac mini (2026-12-11): the runner came back as a launchd service under the
   launcher after Full Disk Access was granted to it, took jobs (agent runs, a Flutter Full
   leg), and the heartbeat kept `MAC_RUNNER_HEARTBEAT` fresh.
3. Grant Full Disk Access to `~/gh-runner-launcher/runner-launcher` (System Settings > Privacy &
   Security > Full Disk Access), then run `install.sh` again to restart the service.
4. Check: `gh variable get MAC_RUNNER_HEARTBEAT --repo Mivr/ai_rules_dart` changes every 2
   minutes, and the runner shows Idle on the repository's Runners page.

### Why a launcher

launchd services cannot read the external SSD ("Operation not permitted"): macOS grants disk
access per responsible process, and for a launchd job that is the program launchd starts.
`runner-launcher.c` is that program. It holds the Full Disk Access grant and spawns
`runsvc.sh` as its child, which inherits it. Granting `/bin/bash` instead would give every shell
script on the machine full disk access. `install.sh` rebuilds the launcher only when its source
changed, since a rebuild changes its signature and macOS then drops the grant.

### Only main's workflows

The runner takes jobs by label, and a label is all a workflow needs to name. A pull request
from a branch of this repository (an agent's branch included) runs its own copy of each
workflow at `pull_request` time, before any review, so without a check a branch could run
anything here. `hooks/job_started.sh` therefore fails every job whose `GITHUB_WORKFLOW_REF`
is not a workflow of this repository read from `refs/heads/main` (main takes only reviewed,
green pull requests). Tags are not trusted, since no ruleset protects them: release-gate
runs on a tag stay on hosted macOS. A refused job fails; it does not fall back to hosted,
so a route must send only main's runs here (`runner-route.yaml`'s `self_hosted` input).

The ref is compared whole, after the workflow ref's first `@` (a branch may be named
`x@refs/heads/main`). To try a branch on the Mac mini, add its exact ref to `allow-refs` in the
state folder's `hooks/` (one per line, `#` comments), for example `refs/heads/ci/my-branch`,
and remove it when done.

### Job hooks

`hooks/job_started.sh` refuses jobs while the SSD is missing and clears state a previous job
leaves behind (`~/.bazelrc`, Xcode's module cache). `hooks/job_completed.sh` stops the job's
Bazel servers and, only while the SSD has under 100 GB free, deletes caches oldest-layer first.

## Runner labels

- `ai-rules-mac`: the first instance only. Jobs that need the Mac itself (Full's macOS legs,
  `agent:macos` agent runs) through `.github/workflows/runner-route.yaml`.
- `ai-rules-agent`: both instances. The light agent roles (triage, design, design-review) of
  trusted issues, which `agent-run.yaml` accepts only for those roles with `trusted=true`.

Add a label with `gh api -X POST repos/Mivr/ai_rules_dart/actions/runners/<id>/labels -f 'labels[]=<label>'`
or at registration (`config.sh --labels`).

## Capacity

12 cores and 16 GB fit two runner instances. The second one (`--name Mihails-Mac-mini-2`) gets the
label `ai-rules-agent` only, never `ai-rules-mac`: Xcode keeps one DerivedData folder per account,
so Xcode jobs run on one instance, the only one whose hook cleans that folder. It also needs its
own state folder, since the job hooks clear the temp folder and stop the Bazel servers of the home
they run under:
`ops/mac-runner/install.sh /Volumes/SSD/gh-runner/runner-2 /Volumes/SSD/gh-runner/state-2`.
`install.sh` refuses a state folder that an installed runner in a sibling folder already uses;
it cannot see runners elsewhere, so giving each instance its own folder is up to you.

Jobs on the Mac mini must not use `sudo` (hosted runners allow it, the Mac mini
does not) and must leave the machine as they found it.
