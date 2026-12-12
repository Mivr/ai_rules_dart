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

# keep_links, which describe_app.sh applies to the Mach-O lines: the same app on another Xcode (an
# extra system library) and on another machine (temporary paths as names) gives the same lines.
. "$here/keep_links.sh"
mk() { printf './Runner.debug.dylib\tmacho archs=x86_64,arm64 links=%s\n./Frameworks/Sentry.framework/Sentry\tmacho archs=arm64 links=%s\n./Info.plist\tabc /usr/lib/x\n' "$1" "$2"; }
want="$(mk '@rpath/Flutter.framework/Flutter @rpath/Runner.debug.dylib' '@rpath/Sentry.framework/Sentry')"
a="$(mk '/System/Library/Frameworks/CoreMedia.framework/CoreMedia /usr/lib/libSystem.B.dylib /usr/lib/swift/libswiftCoreMedia.dylib @rpath/Flutter.framework/Flutter @rpath/Flutter.framework/Flutter @rpath/Runner.debug.dylib' '/usr/lib/libSystem.B.dylib @rpath/Sentry.framework/Sentry')"
b="$(mk '/System/Library/Frameworks/CoreMedia.framework/CoreMedia /usr/lib/libSystem.B.dylib @rpath/Flutter.framework/Flutter @rpath/Runner.debug.dylib' '/private/var/folders/ab/cd/T/swbuild.tmp.X/arm64-apple /usr/lib/libSystem.B.dylib @rpath/Sentry.framework/Sentry /private/var/folders/ab/cd/T/swbuild.tmp.Y/arm64-apple')"
[ "$(keep_links <<<"$a")" = "$want" ] || bad "keep_links: another Xcode's system library is kept"
[ "$(keep_links <<<"$b")" = "$want" ] || bad "keep_links: a temporary path of the machine is kept"

# links_of, which listing applies to every Mach-O file: an image's own install name is no link, be it
# an @rpath name or a temporary path of the build machine. Needs a Mac's otool and a C compiler.
if command -v otool > /dev/null && command -v cc > /dev/null && [ "$(uname)" = Darwin ]; then
  . "$here/../../tools/ios_bundle/listing.sh"
  echo 'int f(void) { return 1; }' > "$work/f.c"
  cc -dynamiclib -o "$work/a.dylib" -install_name @rpath/Sentry.framework/Sentry "$work/f.c" -lSystem 2> /dev/null || bad "links_of: cannot build the fixture"
  cc -dynamiclib -o "$work/b.dylib" -install_name /private/var/folders/ab/cd/T/swbuild.tmp.X/arm64-apple "$work/f.c" -lSystem 2> /dev/null || bad "links_of: cannot build the fixture"
  la="$(links_of "$work/a.dylib")"; lb="$(links_of "$work/b.dylib")"
  [ "$la" = "$lb" ] || bad "links_of: an install name changes the links ('$la' and '$lb')"
  case "$la$lb" in *Sentry* | *swbuild*) bad "links_of: the install name is listed ('$la' '$lb')" ;; esac
  [ "$(links_of "$work/a.dylib")" = "/usr/lib/libSystem.B.dylib " ] || bad "links_of: libSystem is lost ('$la')"
  # A universal dylib of two architectures whose install names differ: otool -D prints two names, the
  # case that gave a multi-line value. A real @rpath dependency of it is kept, its own names are not.
  cc -dynamiclib -arch arm64 -o "$work/dep.dylib" -install_name @rpath/Dep.framework/Dep "$work/f.c" -lSystem 2> /dev/null || bad "links_of: cannot build the fixture"
  cc -dynamiclib -arch x86_64 -o "$work/dep2.dylib" -install_name @rpath/Dep.framework/Dep "$work/f.c" -lSystem 2> /dev/null || bad "links_of: cannot build the fixture"
  cc -dynamiclib -arch arm64 -o "$work/u3.dylib" -install_name @rpath/U.framework/U "$work/f.c" "$work/dep.dylib" -lSystem 2> /dev/null || bad "links_of: cannot build the fixture"
  cc -dynamiclib -arch x86_64 -o "$work/u4.dylib" -install_name /private/var/folders/ab/cd/T/swbuild.tmp.Z/x86_64-apple "$work/f.c" "$work/dep2.dylib" -lSystem 2> /dev/null || bad "links_of: cannot build the fixture"
  lipo -create "$work/u3.dylib" "$work/u4.dylib" -output "$work/uni.dylib" 2> /dev/null || bad "links_of: cannot lipo the fixture"
  lu="$(links_of "$work/uni.dylib")"
  case "$lu" in *Dep.framework/Dep*) ;; *) bad "links_of: the @rpath dependency of a universal dylib is lost ('$lu')" ;; esac
  case "$lu" in *swbuild* | *U.framework*) bad "links_of: an install name of a universal dylib is listed ('$lu')" ;; esac
fi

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
