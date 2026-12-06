#!/bin/bash
# Builds `//...` in each workspace under ROOT with closed outlines off, then on, and appends one line per arm to LOG.
# usage: closed_outlines_survey.sh ROOT LOG WORKSPACE...   (WORK=dir for output bases and logs, default $HOME/closed-outlines-survey)
# A workspace passes when both arms end with the same rc and the same ERROR: lines (compare WORK/logs/<ws>-{off,on}.log).
# Wait for 16 GB of available memory before each build; the build is capped at 22 GB (systemd-run) and CPUs 0-35.
set -u
ROOT=$1
LOG=$2
shift 2
WORK=${WORK:-$HOME/closed-outlines-survey}
mkdir -p "$WORK/logs" "$WORK/ob"
for ws in "$@"; do
  for arm in off on; do
    while [ "$(free -g | awk '/Mem:/{print $7}')" -lt 16 ]; do sleep 30; done
    flag="--@rules_dart//dart:closed_outlines=$([ $arm = on ] && echo true || echo false)"
    ob=$WORK/ob/$ws-$arm
    cd "$ROOT/$ws" || continue
    start=$(date +%s)
    timeout 1500 systemd-run --user --scope -q -p MemoryMax=22G -p MemorySwapMax=0 taskset -c 0-35 \
      bazel --output_base="$ob" build //... --keep_going --lockfile_mode=update "$flag" >"$WORK/logs/$ws-$arm.log" 2>&1
    rc=$?
    echo "$ws $arm rc=$rc errors=$(grep -c '^ERROR:' "$WORK/logs/$ws-$arm.log") wall=$(($(date +%s) - start))s" >>"$LOG"
    systemd-run --user --scope -q bazel --output_base="$ob" shutdown >/dev/null 2>&1
    chmod -R u+w "$ob"
    rm -rf "$ob"
  done
done
echo SURVEY_DONE >>"$LOG"
