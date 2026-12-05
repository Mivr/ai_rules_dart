#!/usr/bin/env bash
# Does a diff change anything a macOS leg of the Full workflows builds or runs?
#
# Usage: macos_relevance.sh <base> <head> [--module dart|flutter]
#   <base> <head>   commits (any rev git resolves); the diff is `git diff base head`
#   --module        whose macOS legs: dart (dart-full.yaml's test-macos), flutter (the
#                   core tier of flutter-full.yaml). Without it a path is inert only
#                   when it is inert for both.
# Exit:   0  inert: no changed path is relevant (an empty diff is inert)
#         1  relevant: the relevant paths are printed on stdout, one per line
#         2  usage or input error, named on stderr (never a silent "relevant")
# Run from inside the repository (any directory of it).
#
# DEFAULT-DENY: a path is inert only when a line of macos_inert_paths.txt (next to this
# script) says so for the module; its header gives the format and the evidence. A
# `floor` line makes a path inert only when its diff has the shape of a floor commit
# (the `ai_rules_dart` version line; the floor table's floor/current/resolved lines).
# Renames count as a delete and an add, so both paths are judged.
#
# Used by the release gates (release_gate.sh: a Full proof on an ancestor whose diff to
# the tagged commit is inert) and by the Full workflows' dedupe jobs.
set -o errexit -o nounset -o pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rules_file="${MACOS_INERT_PATHS:-$here/macos_inert_paths.txt}"

die() {
  echo "macos_relevance: $*" >&2
  exit 2
}

module=""
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --module)
      [ "$#" -ge 2 ] || die "--module needs dart or flutter"
      module="$2"
      shift 2
      ;;
    --module=*)
      module="${1#--module=}"
      shift
      ;;
    -*) die "unknown option $1 (usage: macos_relevance.sh <base> <head> [--module dart|flutter])" ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done
[ "${#args[@]}" -eq 2 ] || die "usage: macos_relevance.sh <base> <head> [--module dart|flutter]"
case "$module" in
  "" | dart | flutter) ;;
  *) die "--module '$module' is not dart or flutter" ;;
esac
[ -f "$rules_file" ] || die "inert paths file $rules_file not found"

base="$(git rev-parse --verify --quiet "${args[0]}^{commit}")" || die "cannot resolve ${args[0]} to a commit"
head="$(git rev-parse --verify --quiet "${args[1]}^{commit}")" || die "cannot resolve ${args[1]} to a commit"


# Rules: parallel arrays (kind, scope, pattern, shape) read once.
kinds=()
scopes=()
patterns=()
shapes=()
while read -r kind scope pattern shape extra; do
  case "$kind" in
    "" | "#"*) continue ;;
    inert) [ -n "$pattern" ] && [ -z "$shape" ] || die "$rules_file: bad inert line: $kind $scope $pattern $shape" ;;
    floor) [ -n "$shape" ] && [ -z "$extra" ] || die "$rules_file: bad floor line: $kind $scope $pattern" ;;
    *) die "$rules_file: unknown rule kind '$kind'" ;;
  esac
  kinds+=("$kind")
  scopes+=("$scope")
  patterns+=("$pattern")
  shapes+=("${shape:-}")
done <"$rules_file"


# floor_shaped <path> <kind>: does the path's diff have only floor-commit lines?
floor_shaped() {
  local path="$1" shape="$2" re lines
  case "$shape" in
    dep) re='^[-+]bazel_dep\(name = "ai_rules_dart", version = "[0-9]+\.[0-9]+\.[0-9]+"(, repo_name = "rules_dart")?\)$' ;;
    json) re='^[-+][[:space:]]*"(floor|current|resolved)": "[0-9]+\.[0-9]+\.[0-9]+",?$' ;;
    *) die "$rules_file: unknown floor shape '$shape'" ;;
  esac
  lines="$(git diff -U0 --no-renames "$base" "$head" -- "$path" | grep -E '^[-+]' | grep -vE '^(\+\+\+|---) ' || true)"
  [ -n "$lines" ] || return 1
  ! grep -vqE "$re" <<<"$lines"
}

# inert_for <module> <path>: 0 when a rule makes the path inert for the module.
inert_for() {
  local m="$1" path="$2" i scope
  for i in "${!kinds[@]}"; do
    scope="${scopes[$i]}"
    case "$scope" in
      both | "$m") ;;
      dart | flutter) continue ;;
      *) die "$rules_file: unknown scope '$scope'" ;;
    esac
    # shellcheck disable=SC2254
    case "$path" in
      ${patterns[$i]}) ;;
      *) continue ;;
    esac
    if [ "${kinds[$i]}" = inert ]; then return 0; fi
    if floor_shaped "$path" "${shapes[$i]}"; then
      echo "macos_relevance: $path has floor-commit shape; inert for $m" >&2
      return 0
    fi
  done
  return 1
}

relevant=()
while IFS= read -r -d '' path; do
  if [ -n "$module" ]; then
    inert_for "$module" "$path" || relevant+=("$path")
  else
    { inert_for dart "$path" && inert_for flutter "$path"; } || relevant+=("$path")
  fi
done < <(git -c core.quotepath=false diff --name-only --no-renames -z "$base" "$head" --)

if [ "${#relevant[@]}" -gt 0 ]; then
  printf '%s\n' "${relevant[@]}"
  exit 1
fi
exit 0
