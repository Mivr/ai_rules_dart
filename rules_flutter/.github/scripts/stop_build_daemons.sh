#!/usr/bin/env bash
# Prints what the host holds (memory, swap, the five largest processes) and, unless the second
# argument is `report-only`, stops the Gradle, Kotlin compile and Bazel server daemons that an
# e2e workspace left behind, so that the next workspace of a leg starts from a quiet host. The
# daemons of the leg's workspaces otherwise stay up (Gradle's idle timeout is 3 h, Bazel's 3 h
# too) with the heaps they grew. Never fails the step.
set -o nounset
label="${1:-}"
mode="${2:-stop}"
echo "::group::host memory ($label)"
free -m
ps -eo pid,etimes,rss,comm --sort=-rss | head -n 6
if [[ "$mode" != report-only ]]; then
  stopped="$(pgrep -f 'GradleDaemon|KotlinCompileDaemon|gradle-launcher|A-server.jar' 2>/dev/null | wc -l | tr -d ' ')"
  pkill -TERM -f 'GradleDaemon|KotlinCompileDaemon|gradle-launcher|A-server.jar' 2>/dev/null || true
  sleep 2
  pkill -KILL -f 'GradleDaemon|KotlinCompileDaemon|A-server.jar' 2>/dev/null || true
  echo "stopped $stopped daemon process(es); now:"
  free -m | sed -n 1,2p
fi
echo "::endgroup::"
exit 0
