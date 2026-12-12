#!/usr/bin/env bash
# Compares a description of an app (describe_app.sh) with the one checked in. Exits 0 when they are
# the same; otherwise prints what changed (`-` only in the checked-in description, `+` only in the
# new one) and exits 1.
#
#   check_description.sh <new description> [<checked-in description>]
set -o errexit -o nounset -o pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "usage: check_description.sh <new description> [<checked-in description>]" >&2
  exit 2
fi
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
new="$1"
expected="${2:-$here/expected_description.txt}"
for f in "$new" "$expected"; do
  if [ ! -f "$f" ]; then
    echo "check_description: no such file: $f" >&2
    exit 2
  fi
done

if diff -u --label "checked in: $expected" --label "this build: $new" "$expected" "$new"; then
  echo "check_description: the app is the one described in $(basename "$expected")"
else
  cat >&2 <<MSG

check_description: the app is not the one described in $(basename "$expected").
A line with - is in the checked-in description and not in this build (a plugin, resource bundle or
framework that is gone); a line with + is in this build only. If stock Flutter or a plugin changed on
purpose, regenerate the description (the "Regenerate" section of this directory's README) and check it in.
MSG
  exit 1
fi
