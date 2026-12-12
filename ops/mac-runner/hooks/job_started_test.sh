#!/usr/bin/env bash
# Tests job_started.sh with a fake Xcode DerivedData folder: which jobs it refuses, and which
# ones clean the module cache that all runner instances share. Runs on Linux and macOS.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
t="$(mktemp -d)"
trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin" "$t/hooks" "$t/home"
cp "$here/job_started.sh" "$t/hooks/"
printf '#!/bin/sh\necho "%s/dd"\n' "$t" > "$t/bin/defaults"
chmod +x "$t/bin/defaults"
wf=Mivr/ai_rules_dart/.github/workflows
fails=0
# check NAME REF WANT_EXIT WANT_CACHE(kept|gone)
check() {
  local rc=0 cache=gone
  rm -rf "$t/dd"; mkdir -p "$t/dd/ModuleCache.noindex" "$t/dd/Runner-abc"
  env -i PATH="$t/bin:/usr/bin:/bin" HOME="$t/home" TMPDIR="$t/tmp" GITHUB_REPOSITORY=Mivr/ai_rules_dart \
    GITHUB_WORKFLOW_REF="$2" bash "$t/hooks/job_started.sh" >/dev/null 2>&1 || rc=$?
  [ -d "$t/dd/ModuleCache.noindex" ] && [ -d "$t/dd/Runner-abc" ] && cache=kept
  if [ "$rc" != "$3" ] || [ "$cache" != "$4" ]; then
    echo "FAIL $1: exit $rc, cache $cache (want $3, $4)"; fails=$((fails + 1))
  fi
}
check "second instance, an agent run" "$wf/agent-run.yaml@refs/heads/main" 0 kept
check "second instance, a sweep" "$wf/agent-dispatch.yaml@refs/heads/main" 0 kept
touch "$t/hooks/owns-xcode"
check "Xcode instance, an Xcode job" "$wf/flutter-full.yaml@refs/heads/main" 0 gone
check "Xcode instance, a sweep" "$wf/agent-dispatch.yaml@refs/heads/main" 0 kept
check "a pull request" "$wf/flutter-full.yaml@refs/pull/9/merge" 1 kept
check "a branch named to look like main" "$wf/x.yaml@refs/heads/x@refs/heads/main" 1 kept
check "another repository" "Other/repo/.github/workflows/x.yaml@refs/heads/main" 1 kept
check "no workflow ref" "" 1 kept
echo refs/heads/ci/try > "$t/hooks/allow-refs"
check "an allowed branch" "$wf/flutter-full.yaml@refs/heads/ci/try" 0 gone
check "a branch extending an allowed one" "$wf/flutter-full.yaml@refs/heads/ci/try-2" 1 kept
[ "$fails" = 0 ] && echo "job_started_test: ok"
exit "$((fails > 0))"
