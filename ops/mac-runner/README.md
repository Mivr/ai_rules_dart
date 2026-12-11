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

1. The Actions runner must start by itself after a reboot. Today it cannot, because it lives on
   the external SSD and launchd services get "Operation not permitted" there. Either grant Full
   Disk Access (System Settings > Privacy & Security > Full Disk Access) to
   `/Volumes/SSD/gh-runner/runner/bin/Runner.Listener` and `/bin/bash`, then
   `cd /Volumes/SSD/gh-runner/runner && ./svc.sh install && ./svc.sh start`; or move the runner
   to the internal disk and install the service there.
2. The heartbeat, with the `gh` login of a repository admin (it sets a variable):

   ```bash
   sed "s|HEARTBEAT_SCRIPT|$PWD/ops/mac-runner/heartbeat.sh|" ops/mac-runner/local.ai-rules.heartbeat.plist > ~/Library/LaunchAgents/local.ai-rules.heartbeat.plist
   launchctl load ~/Library/LaunchAgents/local.ai-rules.heartbeat.plist
   ```

   Run it from a checkout that stays (the plist points at the script in it).
3. Check: `gh variable get MAC_RUNNER_HEARTBEAT --repo Mivr/ai_rules_dart` changes every 2 minutes.

## Capacity

12 cores and 16 GB fit two runner instances (`--name Mihails-Mac-mini-2`, same label
`ai-rules-mac`). Jobs on the Mac mini must not use `sudo` (hosted runners allow it, the Mac mini
does not) and must leave the machine as they found it.
