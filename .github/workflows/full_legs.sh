#!/usr/bin/env bash
# Which core legs does a dispatch of Flutter Full ask for? (CI-FULL-LEGS)
#
# Usage: full_legs.sh <legs input> <legs.json>
#   <legs input>  the `legs` input: `all` (or empty: the whole run), `macos` (the macOS legs
#                 only, what Flutter CI's `full` call passes) or core leg ids separated by
#                 commas or spaces (`toolchains`, `hello_world,plugin_example`)
#   <legs.json>   the `dedupe` job's leg list: objects with a `tier` and, for core legs, an `id`
# Prints `key=value` lines for $GITHUB_OUTPUT (and stdout):
#   partial=true|false   true when the run is not the whole run: a list of ids or `macos`
#   run-ids=<ids>        the requested core ids, space separated, in leg-list order ("" for all/macos)
#   title=<text>         `partial: <legs>` for a partial run, empty otherwise
# Exit 2, naming what is wrong, for an id that is no core leg, an empty list entry, or a list
# mixed with `all` or `macos`: a dispatch with a typo fails at its first job, before any macOS
# runner is asked for.
#
# A PARTIAL RUN IS NEVER A PROOF. `partial: ...` is in its run name (flutter-full.yaml's
# `run-name`), and macos_skip.sh, release_gate.sh and the auto-release gate skip runs titled so.
set -o errexit -o nounset -o pipefail

die() {
  echo "full_legs: $*" >&2
  exit 2
}

[ "$#" -eq 2 ] || die "usage: full_legs.sh <legs input> <legs.json>"
input="$1"
legs_file="$2"
[ -f "$legs_file" ] || die "leg list $legs_file not found"
known="$(jq -r '[.[] | select(.tier == "core") | .id] | join(" ")' "$legs_file")" || die "$legs_file is not a JSON leg list"
[ -n "$known" ] || die "$legs_file lists no core leg"

emit() { echo "$1=$2"; if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1=$2" >>"$GITHUB_OUTPUT"; fi; }

trimmed="$(tr -d '[:space:]' <<<"$input")"
case "$trimmed" in
  "" | all)
    emit partial false
    emit run-ids ""
    emit title ""
    exit 0
    ;;
  macos)
    emit partial true
    emit run-ids ""
    emit title "partial: macos"
    exit 0
    ;;
esac

requested=""
for id in $(tr ',' ' ' <<<"$input"); do
  case "$id" in
    all | macos) die "legs '$input': '$id' cannot be listed with leg ids" ;;
  esac
  case " $known " in
    *" $id "*) ;;
    *) die "legs '$input': '$id' is not a core leg (core legs: $known)" ;;
  esac
  case " $requested " in *" $id "*) ;; *) requested="${requested:+$requested }$id" ;; esac
done
[ -n "$requested" ] || die "legs '$input' names no leg (core legs: $known)"
ordered=""
for id in $known; do
  case " $requested " in *" $id "*) ordered="${ordered:+$ordered }$id" ;; esac
done
emit partial true
emit run-ids "$ordered"
emit title "partial: ${ordered// /,}"
