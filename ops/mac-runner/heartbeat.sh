#!/bin/bash
# Tells the pipeline the Mac mini's Actions runner can take jobs: while the runner's listener
# process is up, writes the current epoch seconds to the repository variable
# MAC_RUNNER_HEARTBEAT, which .github/workflows/runner-route.yaml reads. launchd runs this every
# 2 minutes (local.ai-rules.heartbeat.plist), and starts a dispatcher sweep on the Mac mini. Shell
# because launchd is the interface; the routing decision is in runner-route.yaml.
set -euo pipefail
repo="${AI_RULES_REPO:-Mivr/ai_rules_dart}"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
if pgrep -qf 'Runner.Listener'; then
  gh variable set MAC_RUNNER_HEARTBEAT --repo "$repo" --body "$(date +%s)"
  # A dispatcher sweep on this runner (agent-dispatch.yaml, on_mac): it starts what waits for a
  # slot without waiting for a hosted runner. Its concurrency group keeps one running and one
  # pending, so sweeps never pile up behind a busy runner. Not fatal: the heartbeat comes first.
  gh workflow run agent-dispatch.yaml --repo "$repo" --ref main -f on_mac=true >/dev/null 2>&1 || true
fi
