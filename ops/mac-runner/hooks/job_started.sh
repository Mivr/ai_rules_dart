#!/bin/bash
# Everything a job writes lives on the SSD; without it mounted, run no job.
[ -d "$HOME" ] || { echo "job_started: $HOME is missing (is the SSD mounted?)"; exit 1; }
# setup-bazel rewrites ~/.bazelrc; start every job from an empty one anyway.
: > "$HOME/.bazelrc"
mkdir -p "$TMPDIR"
# Xcode keeps DerivedData where the account's Xcode settings say (the SSD), not
# under $HOME, and a job's stock `flutter build ios` (project "Runner") leaves
# Clang modules keyed by paths the next job reuses with other files.
dd="$(defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation 2>/dev/null)"
[ -n "$dd" ] || dd="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory | awk '{print $2}')/Library/Developer/Xcode/DerivedData"
rm -rf "$dd/ModuleCache.noindex" "$dd"/Runner-* 2>/dev/null
exit 0
