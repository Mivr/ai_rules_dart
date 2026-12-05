#!/usr/bin/env bash
# Tests floor_pr.sh against a fake `gh`, a fake release tool and a real git repository with a
# local bare origin. Offline, seconds.
set -o errexit -o nounset -o pipefail
export LC_ALL=C
unset CDPATH

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/floor_pr.sh"
work="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$work"' EXIT
PASS=0
FAILS=0
ok() { PASS=$((PASS + 1)); }
bad() {
  FAILS=$((FAILS + 1))
  echo "FAIL $*"
}

export HOME="$work/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$work/gitconfig" TMPDIR="$work/tmp"
mkdir -p "$HOME" "$TMPDIR" "$work/bin" "$work/data"
: >"$GIT_CONFIG_GLOBAL"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GH_TOKEN GITHUB_TOKEN GITHUB_STEP_SUMMARY

# Fake gh: records every call in data/calls. data/draft (default false) is the release's isDraft;
# data/prlist is what `pr list` prints; data/prfail makes `pr create` fail; data/nogh_release
# makes `release view` fail.
cat >"$work/bin/gh" <<'FAKE'
#!/usr/bin/env bash
d="$FAKE_DATA"
echo "$*" >>"$d/calls"
case "$1 $2" in
  "release view") [ ! -f "$d/norelease" ] || { echo "release not found" >&2; exit 1; }
    cat "$d/draft" 2>/dev/null || echo false ;;
  "pr list") cat "$d/prlist" 2>/dev/null || true ;;
  "pr create") [ ! -f "$d/prfail" ] || { echo "Actions may not create pull requests" >&2; exit 1; }
    echo "https://github.com/o/r/pull/7" ;;
  "workflow run") ;;
  *) echo "fake gh: $*" >&2; exit 2 ;;
esac
FAKE
# Fake release tool: the floor is the text of rules_flutter/FLOOR. `floor verify` answers
# data/verify (default exit 0).
cat >"$work/bin/tool" <<'FAKE'
#!/usr/bin/env bash
root=""
for a in "$@"; do case "$a" in --root=*) root="${a#--root=}" ;; esac; done
echo "$*" >>"$FAKE_DATA/toolcalls"
case "$1 $2" in
  "floor check") cat "$root/rules_flutter/FLOOR" ;;
  "floor set") printf '%s\n' "$3" >"$root/rules_flutter/FLOOR" ;;
  "floor verify") [ ! -f "$FAKE_DATA/noverify" ] || { echo "README.md: differs" >&2; exit 1; }
    echo "floor-only ${*: -2:1}" ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$work/bin/gh" "$work/bin/tool"
export PATH="$work/bin:$PATH" FAKE_DATA="$work/data" REPO=o/r FLOOR_TOOL="$work/bin/tool"

origin="$work/origin.git"
clone="$work/clone"
git init -q --bare -b main "$origin"
git clone -q "$origin" "$clone" 2>/dev/null
git -C "$clone" config user.email t@example.invalid
git -C "$clone" config user.name t
git -C "$clone" checkout -q -b main
mkdir -p "$clone/rules_flutter" "$clone/rules_dart/tools"
echo 0.40.0 >"$clone/rules_flutter/FLOOR"
touch "$clone/rules_dart/tools/.keep"
git -C "$clone" add -A
git -C "$clone" commit -q -m base
git -C "$clone" push -q origin main

reset() {
  rm -f "$work"/data/*
  git -C "$clone" checkout -q --detach origin/main
  git -C "$clone" branch -q -D release/floor-0.41.0 2>/dev/null || true
  git -C "$origin" update-ref -d refs/heads/release/floor-0.41.0 2>/dev/null || true
  echo 0.40.0 >"$clone/rules_flutter/FLOOR"
  git -C "$clone" checkout -q -- .
}

# run <name> <want rc> <want output regex> <args...>
run() {
  local name="$1" want="$2" re="$3" rc=0 out
  shift 3
  out="$(cd "$clone" && bash "$script" "$@" 2>&1)" || rc=$?
  if [ "$rc" -ne "$want" ]; then
    bad "$name: exit $rc, want $want: $out"
  elif ! grep -Ezq -- "$re" <<<"$out"; then
    bad "$name: output does not match /$re/: $out"
  else ok; fi
}
has() { grep -Fq -- "$2" "$work/data/$1" 2>/dev/null; } # has <file> <text>
remote_branch() { git -C "$origin" rev-parse -q --verify refs/heads/release/floor-0.41.0 >/dev/null; }
check() { # check <name> <command...>: ok when the command succeeds
  local name="$1"
  shift
  if "$@"; then ok; else bad "$name"; fi
}
not() { ! "$@"; }

reset
run "dry run" 0 "verdict: floor-only 0.41.0.*dry run: would push" --dry-run rules_dart-v0.41.0
check "dry run pushes nothing" not remote_branch
check "dry run opens nothing" not has calls "pr create"

reset
run "happy path" 0 "opened https://github.com/o/r/pull/7" 0.41.0
check "branch pushed" remote_branch
check "pr created against main" has calls "pr create --repo o/r --base main --head release/floor-0.41.0 --title chore(flutter): require ai_rules_dart 0.41.0"
check "flutter ci dispatched on the branch" has calls "workflow run flutter-ci.yaml --repo o/r --ref release/floor-0.41.0"
check "verify got base and head" has toolcalls "floor verify --base="
msg="$(git -C "$origin" log -1 --format=%B refs/heads/release/floor-0.41.0)"
check "subject" test "$(head -n 1 <<<"$msg")" = "chore(flutter): require ai_rules_dart 0.41.0"
# shellcheck disable=SC2016
check "changelog trailer" grep -Fqx 'Changelog: Requires `ai_rules_dart` 0.41.0 or newer' <<<"$msg"
check "bot author" test "$(git -C "$origin" log -1 --format=%an refs/heads/release/floor-0.41.0)" = "github-actions[bot]"
check "floor written" test "$(git -C "$origin" show refs/heads/release/floor-0.41.0:rules_flutter/FLOOR)" = 0.41.0

reset
echo 0.41.0 >"$clone/rules_flutter/FLOOR"
git -C "$clone" commit -q -am floor && git -C "$clone" push -q origin HEAD:main && git -C "$clone" checkout -q --detach origin/main
run "floor already set" 0 "already requires ai_rules_dart 0.41.0: nothing to do" 0.41.0
check "nothing pushed" not remote_branch
git -C "$clone" reset -q --hard HEAD~1 && git -C "$clone" push -q -f origin HEAD:main

reset
echo 0.42.0 >"$clone/rules_flutter/FLOOR"
git -C "$clone" commit -q -am floor && git -C "$clone" push -q origin HEAD:main && git -C "$clone" checkout -q --detach origin/main
run "newer floor on main" 0 "0.42.0, newer than 0.41.0: nothing to do" 0.41.0
git -C "$clone" reset -q --hard HEAD~1 && git -C "$clone" push -q -f origin HEAD:main

reset
echo "https://github.com/o/r/pull/3" >"$work/data/prlist"
run "pr already open" 0 "already open \(https://github.com/o/r/pull/3\): nothing to do" 0.41.0
check "no branch" not remote_branch

reset
touch "$work/data/noverify"
run "verdict refuses" 1 "refusing:.*not exactly the floor change" 0.41.0
check "nothing pushed on refusal" not remote_branch
check "no pr on refusal" not has calls "pr create"

reset
touch "$work/data/prfail"
run "pr create refused" 1 "Allow GitHub Actions to create and approve pull requests" 0.41.0
check "branch kept" remote_branch
check "ci still dispatched" has calls "workflow run flutter-ci.yaml"

reset
run "first run" 0 "opened" 0.41.0
git -C "$clone" checkout -q --detach origin/main
before="$(git -C "$origin" rev-parse refs/heads/release/floor-0.41.0)"
rm -f "$work/data/calls"
run "rerun reuses the branch" 0 "exists without a pull request.*opened" 0.41.0
check "branch untouched" test "$(git -C "$origin" rev-parse refs/heads/release/floor-0.41.0)" = "$before"

reset
touch "$work/data/norelease"
run "no release" 1 "no release rules_dart-v0.41.0" 0.41.0
reset
echo true >"$work/data/draft"
run "draft release" 1 "is a draft" 0.41.0
reset
run "bad version" 1 "must look like 1.2.3" 0.41
reset
echo dirt >"$clone/rules_flutter/dirt"
run "dirty tree" 1 "uncommitted changes" 0.41.0
rm -f "$clone/rules_flutter/dirt"

echo "floor_pr_test: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
