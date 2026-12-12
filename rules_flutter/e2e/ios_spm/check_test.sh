#!/usr/bin/env bash
# Tests check_description.sh against fixtures made from expected_description.txt: the same description
# passes, and a description without a plugin, a resource bundle, a framework or a privacy manifest
# fails with a diff that names it. Needs no Mac and no Flutter.
set -o errexit -o nounset -o pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="$here/check_description.sh"
expected="$here/expected_description.txt"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
bad() { echo "FAIL $*"; fails=$((fails + 1)); }

# without <name> <grep pattern of the lines to drop>: a copy of the description without those lines.
without() { { grep -v -E "$2" "$expected" || true; } > "$work/$1.txt"; cmp -s "$expected" "$work/$1.txt" && bad "$1: the pattern '$2' matches nothing in the description"; return 0; }
# fails <name> <text the diff must show>
fails_with() {
  local rc=0
  bash "$check" "$work/$1.txt" > "$work/$1.out" 2> "$work/$1.err" || rc=$?
  [ "$rc" = 1 ] || bad "$1: exit $rc, want 1"
  grep -q -F -- "$2" "$work/$1.out" || bad "$1: the diff does not show '$2'"
  grep -q 'is not the one described' "$work/$1.err" || bad "$1: no explanation on stderr"
}

[ -s "$expected" ] || bad "expected_description.txt is empty"
bash "$check" "$expected" > /dev/null || bad "the checked-in description does not pass against itself"

without plugin '^URLLauncherPlugin'"$(printf '\t')"
fails_with plugin '-URLLauncherPlugin'
without bundle '^image_picker_ios_image_picker_ios\.bundle$'
fails_with bundle '-image_picker_ios_image_picker_ios.bundle'
without framework '^\./Frameworks/Sentry\.framework/Sentry'"$(printf '\t')"
fails_with framework '-./Frameworks/Sentry.framework/Sentry'
without privacy '^firebase_messaging_firebase_messaging\.bundle/PrivacyInfo\.xcprivacy'
fails_with privacy '-firebase_messaging_firebase_messaging.bundle/PrivacyInfo.xcprivacy'

# A plugin whose class moved to another image, and a line that is only in the new build.
sed -e 's/^ImagePickerPlugin\tRunner\.debug\.dylib$/ImagePickerPlugin\tNOT DEFINED IN ANY IMAGE/' "$expected" > "$work/moved.txt"
fails_with moved '+ImagePickerPlugin'"$(printf '\t')"'NOT DEFINED IN ANY IMAGE'
{ cat "$expected"; echo "extra.bundle"; } > "$work/added.txt"
fails_with added '+extra.bundle'

# Usage errors are not a mismatch.
rc=0; bash "$check" > /dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || bad "no argument: exit $rc, want 2"
rc=0; bash "$check" "$work/no_such_file.txt" > /dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || bad "a missing file: exit $rc, want 2"

if [ "$fails" -gt 0 ]; then
  echo "$fails failed"
  exit 1
fi
echo "check_test: ok"
