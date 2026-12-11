#!/bin/bash
# Tells the pipeline the Mac mini's Actions runner can take jobs: while the runner's listener
# process is up, writes the current epoch seconds to the repository variable
# MAC_RUNNER_HEARTBEAT, which .github/workflows/runner-route.yaml reads. launchd runs this every
# 2 minutes (local.ai-rules.heartbeat.plist). Shell because launchd is the interface; it only
# reports, the decision is in runner-route.yaml.
set -euo pipefail
repo="${AI_RULES_REPO:-Mivr/ai_rules_dart}"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
if pgrep -qf 'Runner.Listener'; then
  gh variable set MAC_RUNNER_HEARTBEAT --repo "$repo" --body "$(date +%s)"
fi
