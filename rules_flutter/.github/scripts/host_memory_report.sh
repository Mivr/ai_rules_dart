#!/usr/bin/env bash
# Prints what the host holds (memory, swap, the largest processes) when a leg ends, whatever the
# outcome: the step's own sampler lines are the record when the runner is lost, this is the
# record when it is not. Never fails the step.
echo "::group::host memory (${1:-})"
free -m
ps -eo pid,etimes,rss,args --sort=-rss | cut -c1-170 | head -n 8
echo "::endgroup::"
exit 0
