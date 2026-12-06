#!/usr/bin/env bash
# Which Linux e2e legs of flutter-ci.yaml can a pull request's diff reach?
#
# Usage: linux_e2e_legs.sh SCOPE_SH RULES_FILE LEG[,LEG...] < changed-paths
#   SCOPE_SH    ci_scope.sh (a path it calls inert for flutter reaches no leg)
#   RULES_FILE  linux_e2e_legs.txt (see its header)
#   LEG,...     every leg id the caller has (a rule may name only these)
#   stdin       the changed paths, one per line (renames as a delete and an add)
# Prints the ids of the legs the diff reaches, in LEG order, one per line. Exit 0. Exit 2: usage or
# input error, named on stderr; an empty path list is an error (never "no leg").
# SOUND DIRECTION: a path no `own` line matches belongs to every leg.
set -o errexit -o nounset -o pipefail
die() { echo "linux_e2e_legs: $*" >&2; exit 2; }
[ "$#" -eq 3 ] || die "usage: linux_e2e_legs.sh SCOPE_SH RULES_FILE LEG[,LEG...] < changed-paths"
scope="$1"; rules="$2"
[ -f "$scope" ] || die "classifier $scope not found"
[ -f "$rules" ] || die "rules file $rules not found"
IFS=, read -r -a legs <<<"$3"
declare -A known=()
for l in "${legs[@]}"; do [ -n "$l" ] || die "an empty leg id in $3"; known[$l]=1; done

patterns=(); owners=()
while read -r kind pattern owner extra; do
  case "$kind" in
    "" | "#"*) continue ;;
    own) [ -n "$pattern" ] && [ -n "$owner" ] && [ -z "$extra" ] || die "$rules: bad own line: $kind $pattern $owner $extra" ;;
    *) die "$rules: unknown rule kind '$kind'" ;;
  esac
  if [ "$owner" != - ]; then
    IFS=, read -r -a names <<<"$owner"
    for n in "${names[@]}"; do [ -n "${known[$n]:-}" ] || die "$rules: owner '$n' is not one of the legs ($3)"; done
  fi
  patterns+=("$pattern"); owners+=("$owner")
done <"$rules"

declare -A touched=()
seen=0
while IFS= read -r path || [ -n "$path" ]; do
  [ -n "$path" ] || continue
  seen=$((seen + 1))
  rc=0
  bash "$scope" flutter <<<"$path" >/dev/null || rc=$?
  case "$rc" in 0) continue ;; 1) ;; *) die "ci_scope.sh failed (exit $rc) on $path" ;; esac
  matched=0
  for i in "${!patterns[@]}"; do
    # shellcheck disable=SC2254
    case "$path" in ${patterns[$i]}) ;; *) continue ;; esac
    matched=1
    [ "${owners[$i]}" != - ] || continue
    IFS=, read -r -a names <<<"${owners[$i]}"
    for n in "${names[@]}"; do touched[$n]=1; done
  done
  if [ "$matched" -eq 0 ]; then for l in "${legs[@]}"; do touched[$l]=1; done; fi
done
[ "$seen" -gt 0 ] || die "the path list is empty"
for l in "${legs[@]}"; do if [ -n "${touched[$l]:-}" ]; then echo "$l"; fi; done
