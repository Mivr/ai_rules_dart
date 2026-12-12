#!/usr/bin/env bash
# What this workspace fetches, and when (docs/swiftpm-model.md). Runs on Linux and macOS and needs no Swift:
#   1. a target that reaches no Apple target names and fetches no `@swift_*` repository;
#   2. fetching a package of the model runs no `swift`;
#   3. two workspaces that share a repository cache download its archive once.
# The archive's URL does not exist (`example.invalid`), so a fetch works only from --distdir or a cache.
# Usage: check_fetches.sh [bazel]
set -o errexit -o nounset -o pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
bazel="${1:-bazel}"
tmp="$(mktemp -d)"
a="$tmp/a" b="$tmp/b" cache="$tmp/cache" log="$tmp/swift_calls"
finish() {
  for base in "$a" "$b"; do "$bazel" --output_base="$base" shutdown >/dev/null 2>&1 || true; done
  chmod -R u+w "$tmp" 2>/dev/null || true
  rm -rf "$tmp"
}
trap finish EXIT
fail() {
  echo "check_fetches: $1" >&2
  [ ! -s "$tmp/out" ] || tail -20 "$tmp/out" >&2
  exit 1
}
run() { # <output base> <command> [args]: bazel with the shared cache and no other
  local base="$1" command="$2"
  shift 2
  "$bazel" --output_base="$base" "$command" --repository_cache="$cache" --repo_contents_cache= "$@" >"$tmp/out" 2>&1
}
# Directories only: Bazel keeps a marker file beside each repository.
fetched() { find "$1/external" -maxdepth 1 -type d -name '*+swift_pkg_*' | grep -c . || true; }

# Every `swift` on PATH is this one; Bazel's server hands PATH on to repository rules.
mkdir -p "$tmp/bin" "$cache"
printf '#!/bin/sh\necho "swift $*" >>"%s"\nexit 1\n' "$log" >"$tmp/bin/swift"
chmod +x "$tmp/bin/swift"
export PATH="$tmp/bin:$PATH"

package="$(sed -n 's/^ *"@\(swift_pkg_[0-9a-f]*\)\/\/:Native",$/\1/p' BUILD.bazel | head -1)"
[ -n "$package" ] || fail "BUILD.bazel names no @swift_pkg_* repository"

run "$a" build //:plain || fail "//:plain does not build"
run "$a" query 'deps(//:plain)' || fail "//:plain cannot be queried"
! grep -q 'swift_pkg' "$tmp/out" || fail "//:plain depends on a package of the model"
[ "$(fetched "$a")" = 0 ] || fail "building //:plain fetched a package of the model"

# The check below would prove nothing if the fetch worked without the cache.
! run "$b" fetch "@$package//:Native" || fail "the archive was fetched with an empty cache and no --distdir"
run "$a" fetch "@$package//:Native" --distdir=. || fail "the package cannot be fetched from --distdir"
[ "$(fetched "$a")" = 1 ] || fail "expected one fetched package, found $(fetched "$a")"
run "$b" fetch "@$package//:Native" || fail "a second workspace did not find the archive in the shared cache"
[ ! -s "$log" ] || fail "a fetch ran swift: $(cat "$log")"
echo "check_fetches: ok"
