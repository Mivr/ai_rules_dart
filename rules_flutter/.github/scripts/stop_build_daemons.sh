#!/usr/bin/env bash
# Prints what the host holds (memory, swap, the five largest processes) and, unless the second
# argument is `report-only`, stops the Gradle and Kotlin compile daemons that an e2e workspace
# left behind, so that the next workspace of a leg starts from a quiet host (they stay up for 3 h
# of idleness with the heaps they grew). Bazel servers are left alone: stopping them would make
# the next workspace's first command a cold start; the process list shows whether one is large.
# Never fails the step.
set -o nounset
label="${1:-}"
mode="${2:-stop}"
echo "::group::host memory ($label)"
free -m
ps -eo pid,etimes,rss,args --sort=-rss | cut -c1-170 | head -n 6
if [[ "$mode" != report-only ]]; then
  stopped="$(pgrep -f 'GradleDaemon|KotlinCompileDaemon|gradle-launcher' 2>/dev/null | wc -l | tr -d ' ')"
  pkill -TERM -f 'GradleDaemon|KotlinCompileDaemon|gradle-launcher' 2>/dev/null || true
  sleep 2
  pkill -KILL -f 'GradleDaemon|KotlinCompileDaemon' 2>/dev/null || true
  echo "stopped $stopped daemon process(es); now:"
  free -m | sed -n 1,2p
fi
echo "::endgroup::"
exit 0
