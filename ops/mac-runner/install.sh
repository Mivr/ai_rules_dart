#!/bin/bash
# Installs the Mac mini's Actions runner as a launchd service that starts at login and survives
# reboots, plus the heartbeat that tells runner-route.yaml it is online. Run it on the Mac mini,
# from this checkout, after `config.sh` has registered the runner in RUNNER_DIR:
#
#   ops/mac-runner/install.sh RUNNER_DIR [STATE_DIR]
#   ops/mac-runner/install.sh /Volumes/SSD/gh-runner/runner
#
# STATE_DIR holds the jobs' home, temp folder and hooks (default: RUNNER_DIR's parent). The job
# hooks clear the temp folder and stop the Bazel servers under that home, so a second runner
# instance needs a STATE_DIR of its own, or one instance's hooks would break the other's job:
#
#   ops/mac-runner/install.sh /Volumes/SSD/gh-runner/runner-2 /Volumes/SSD/gh-runner/state-2
#
# It is safe to run again (after a runner update, for example).
# Then grant Full Disk Access to ~/gh-runner-launcher/runner-launcher once (System Settings >
# Privacy & Security > Full Disk Access): launchd jobs cannot read the external SSD without it.
set -euo pipefail
runner_dir="${1:?usage: install.sh RUNNER_DIR [STATE_DIR]}"
runner_dir="$(cd "$runner_dir" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"
bin="$HOME/gh-runner-launcher"
state="${2:-$(dirname "$runner_dir")}"
mkdir -p "$state"
state="$(cd "$state" && pwd)"
# No two runners may share a state folder (see above). This only catches an installed runner in
# a sibling folder of RUNNER_DIR; choosing a STATE_DIR of its own for each instance is the rule.
for other in "$(dirname "$runner_dir")"/*/.env; do
  [ -f "$other" ] && [ "$other" != "$runner_dir/.env" ] || continue
  if grep -qx "HOME=$state/home" "$other"; then
    echo "$(dirname "$other") already uses $state; pass a STATE_DIR of its own"
    exit 1
  fi
done

[ -f "$runner_dir/.runner" ] || { echo "no registered runner in $runner_dir (run config.sh first)"; exit 1; }
mkdir -p "$bin" "$state/hooks" "$state/home" "$state/tmp"

# The launcher: the one binary that holds Full Disk Access. Rebuilding it changes its code
# signature, so only rebuild when the source changed, or the grant would be lost.
if ! cmp -s "$here/runner-launcher.c" "$bin/runner-launcher.c" || [ ! -x "$bin/runner-launcher" ]; then
  clang -O2 -o "$bin/runner-launcher" "$here/runner-launcher.c"
  codesign -f -s - -i local.ai-rules.runner-launcher "$bin/runner-launcher"
  cp "$here/runner-launcher.c" "$bin/runner-launcher.c"
  echo "built $bin/runner-launcher: grant it Full Disk Access"
fi

install -m 755 "$here/hooks/job_started.sh" "$here/hooks/job_completed.sh" "$state/hooks/"
# One instance runs the Xcode jobs (the first, with no STATE_DIR of its own; label ai-rules-mac):
# all instances share Xcode's DerivedData, so only that one may clean it (hooks/job_started.sh).
if [ -z "${2:-}" ]; then touch "$state/hooks/owns-xcode"; else rm -f "$state/hooks/owns-xcode"; fi
install -m 755 "$here/heartbeat.sh" "$bin/heartbeat.sh"

# The runner's environment: home, temp and hooks on the SSD, toolchains from Homebrew.
env_file="$runner_dir/.env"
set_env() { grep -v "^$1=" "$env_file" 2>/dev/null > "$env_file.new" || true; echo "$1=$2" >> "$env_file.new"; mv "$env_file.new" "$env_file"; }
set_env HOME "$state/home"
set_env TMPDIR "$state/tmp"
set_env ACTIONS_RUNNER_HOOK_JOB_STARTED "$state/hooks/job_started.sh"
set_env ACTIONS_RUNNER_HOOK_JOB_COMPLETED "$state/hooks/job_completed.sh"

# The service: svc.sh writes the plist; launchd must start the launcher, not runsvc.sh.
cd "$runner_dir"
[ -f .service ] || ./svc.sh install
plist="$(cat .service)"
label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$plist")"
/usr/libexec/PlistBuddy -c 'Delete :ProgramArguments' "$plist"
/usr/libexec/PlistBuddy -c 'Add :ProgramArguments array' \
  -c "Add :ProgramArguments:0 string $bin/runner-launcher" \
  -c "Add :ProgramArguments:1 string $runner_dir/runsvc.sh" "$plist"
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$plist"

hb="$HOME/Library/LaunchAgents/local.ai-rules.heartbeat.plist"
sed "s|HEARTBEAT_SCRIPT|$bin/heartbeat.sh|" "$here/local.ai-rules.heartbeat.plist" > "$hb"
launchctl bootout "gui/$(id -u)/local.ai-rules.heartbeat" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$hb"
echo "installed $label; check: gh variable get MAC_RUNNER_HEARTBEAT --repo Mivr/ai_rules_dart"
