#!/usr/bin/env bash
# Which core macOS legs of flutter-full.yaml does a diff touch?
#
# Usage: macos_relevance_legs.sh <base> <head> --legs <id>[,<id>...] [--known <id>[,<id>...]]
#   <base> <head>   commits; the diff is `git diff base head`
#   --legs          the leg ids to judge (the `id` fields of the core legs in flutter-full.yaml's
#                   `dedupe` job, or the subset of them still undecided)
#   --known         every leg id there is (default: --legs). The leg file may name only these: a
#                   renamed leg must not leave a path owned by nobody.
# Prints the ids of the legs the diff touches (a subset of --legs, in --legs order), one per line,
# and exits 0; an empty output means no leg is touched. Exit 2: usage or input error, named on
# stderr (never a silent "every leg" or "no leg").
# Run from inside the repository (any directory of it).
#
# Two steps. First `macos_relevance.sh <base> <head> --module flutter` drops every path no core
# leg can see (docs, the other module, e2e workspaces no core leg runs, floor commits). Then each
# remaining path goes through macos_relevance_legs.txt (next to this script): a path no `own`
# line matches belongs to EVERY leg (default-deny: shared code, the workflow, this script and an
# unknown path run all legs); a path an `own` line matches belongs only to the legs it names.
# When several lines match, the legs are the union.
set -o errexit -o nounset -o pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rules_file="${MACOS_LEG_PATHS_FILE:-$here/macos_relevance_legs.txt}"
relevance="${MACOS_LEG_RELEVANCE:-$here/macos_relevance.sh}"

die() {
  echo "macos_relevance_legs: $*" >&2
  exit 2
}

usage="usage: macos_relevance_legs.sh <base> <head> --legs <id>[,<id>...] [--known <id>[,<id>...]]"
legs_arg=""
known_arg=""
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --legs)
      [ "$#" -ge 2 ] || die "--legs needs a comma-separated list of leg ids"
      legs_arg="$2"
      shift 2
      ;;
    --known)
      [ "$#" -ge 2 ] || die "--known needs a comma-separated list of leg ids"
      known_arg="$2"
      shift 2
      ;;
    --legs=*)
      legs_arg="${1#--legs=}"
      shift
      ;;
    -*) die "unknown option $1 ($usage)" ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done
[ "${#args[@]}" -eq 2 ] || die "$usage"
[ -n "$legs_arg" ] || die "--legs is required ($usage)"
[ -f "$rules_file" ] || die "leg paths file $rules_file not found"
[ -f "$relevance" ] || die "classifier $relevance not found"
IFS=, read -r -a legs <<<"$legs_arg"
IFS=, read -r -a known_list <<<"${known_arg:-$legs_arg}"

declare -A known=()
for leg in "${known_list[@]}"; do
  [ -n "$leg" ] || die "an empty leg id in --legs/--known: ${known_arg:-$legs_arg}"
  known[$leg]=1
done
for leg in "${legs[@]}"; do
  [ -n "${known[$leg]:-}" ] || die "--legs names '$leg', which --known does not list"
done

# Rules: parallel arrays read once. `own <pattern> <leg>[,<leg>...]`.
patterns=()
owners=()
while read -r kind pattern owner extra; do
  case "$kind" in
    "" | "#"*) continue ;;
    own) [ -n "$pattern" ] && [ -n "$owner" ] && [ -z "$extra" ] || die "$rules_file: bad own line: $kind $pattern $owner $extra" ;;
    *) die "$rules_file: unknown rule kind '$kind'" ;;
  esac
  patterns+=("$pattern")
  owners+=("$owner")
done <"$rules_file"

# The ids a rule names must be legs the caller judges, so a renamed leg cannot leave a
# workspace owned by nobody (and so run nowhere).
for owner in "${owners[@]}"; do
  IFS=, read -r -a names <<<"$owner"
  for name in "${names[@]}"; do
    [ -n "${known[$name]:-}" ] || die "$rules_file: owner '$name' is not one of the legs (${known_arg:-$legs_arg})"
  done
done

err_file="$(mktemp)"
trap 'rm -f "$err_file"' EXIT
rc=0
paths="$(bash "$relevance" "${args[0]}" "${args[1]}" --module flutter 2>"$err_file")" || rc=$?
err="$(cat "$err_file")"
case "$rc" in
  0) exit 0 ;;
  1) ;;
  *) die "macos_relevance.sh failed (exit $rc): $err" ;;
esac

declare -A touched=()
while IFS= read -r path; do
  matched=0
  for i in "${!patterns[@]}"; do
    # shellcheck disable=SC2254
    case "$path" in
      ${patterns[$i]}) ;;
      *) continue ;;
    esac
    matched=1
    IFS=, read -r -a names <<<"${owners[$i]}"
    for name in "${names[@]}"; do touched[$name]=1; done
  done
  if [ "$matched" -eq 0 ]; then
    for leg in "${legs[@]}"; do touched[$leg]=1; done
  fi
done <<<"$paths"

for leg in "${legs[@]}"; do
  if [ -n "${touched[$leg]:-}" ]; then echo "$leg"; fi
done
exit 0
