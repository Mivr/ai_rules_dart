#!/usr/bin/env bash
# Writes a description of an iOS .app to stdout: what a build of this workspace has in it, with
# nothing that differs between two builds of the same source (no UUIDs, paths, timestamps, signatures
# or hashes of files that carry them). Needs a Mac (file, lipo, otool, nm, plutil).
#
#   describe_app.sh <Runner.app> <GeneratedPluginRegistrant.m>
set -o errexit -o nounset -o pipefail

if [ "$#" -ne 2 ] || [ ! -d "$1" ] || [ ! -f "$2" ]; then
  echo "usage: describe_app.sh <Runner.app> <GeneratedPluginRegistrant.m>" >&2
  exit 2
fi
app="$(cd "$1" && pwd)"
registrant="$2"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../tools/ios_bundle/listing.sh
. "$here/../../tools/ios_bundle/listing.sh"
export LC_ALL=C

# Every file, as `listing` writes it. Code signatures differ with the signing identity and the
# build; the bundle's own Info.plist and the compiled storyboards, nibs and asset catalog differ
# with the Xcode that built them. Only what holds code is read for what it is.
all="$(listing "$app" | grep -v -E '^\./(.*/)?_CodeSignature/')"
# `otool -L` of a universal file names the file once for each architecture and lists the
# libraries once for each: the names go and each library is listed once.
all="$(awk -F'\t' -v OFS='\t' '$2 ~ /^macho / {
  n = split($2, parts, " links="); n = split(parts[2], libs, " "); out = ""; delete seen
  for (i = 1; i <= n; i++) if (libs[i] !~ /^\.\// && !(libs[i] in seen)) { seen[libs[i]] = 1; out = out libs[i] " " }
  sub(/ $/, "", out)
  $2 = parts[1] " links=" out
} { print }' <<<"$all")"

echo "## embedded frameworks (Mach-O files under Frameworks/)"
grep -E '^\./Frameworks/.*[[:space:]]macho ' <<<"$all" || true

echo "## images (every other Mach-O file)"
{ grep -E "$(printf '\t')macho " <<<"$all" || true; } | { grep -v -E '^\./Frameworks/' || true; }

echo "## registered classes (the image that defines each class GeneratedPluginRegistrant.m registers)"
# Every Mach-O file of the app and the Objective-C class symbols it defines.
images="$(cd "$app" && find . -type f | sort | while read -r f; do
  if file -b "$f" | grep -q 'Mach-O'; then echo "$f"; fi
done)"
# The symbols of each image in a file of its own (macOS has bash 3.2: no associative arrays).
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
n=0
while read -r image; do
  n=$((n + 1))
  echo "${image#./}" > "$work/$n.image"
  nm -m -U -arch arm64 "$app/$image" > "$work/$n.symbols" 2> /dev/null || true
done <<<"$images"
{ grep -o -E '\[[A-Za-z0-9_]+ registerWithRegistrar:' "$registrant" || true; } | sed -e 's/^\[//' -e 's/ registerWithRegistrar://' | sort -u | while read -r class; do
  holders=""
  for symbols in "$work"/*.symbols; do
    # A Swift class registered by name is `_TtC<module length><module><name length><name>`.
    # (grep on a file, not `nm | grep -q`: grep's early exit would end nm with SIGPIPE, which
    # `pipefail` reports.)
    if grep -q -E "external _OBJC_CLASS_[$]_(_TtC[0-9]+[A-Za-z0-9_]*[0-9]+)?$class\$" "$symbols"; then
      holders="$holders $(cat "${symbols%.symbols}.image")"
    fi
  done
  printf '%s\t%s\n' "$class" "${holders# }"
done | sed -e 's/\t$/\tNOT DEFINED IN ANY IMAGE/'

echo "## resource bundles (.bundle directories)"
(cd "$app" && find . -type d -name '*.bundle' | sort | sed 's|^\./||')

echo "## privacy manifests (path, sha256 of the file)"
grep -E '/PrivacyInfo\.xcprivacy'"$(printf '\t')" <<<"$all" | sed 's|^\./||' || true

echo "## every other file (path)"
grep -v -E "$(printf '\t')macho " <<<"$all" | cut -f1 | grep -v -E '\.bundle/|/PrivacyInfo\.xcprivacy$' | sed 's|^\./||' || true

echo "## Info.plist (plutil -p, less the keys of the machine and Xcode that built it)"
plist_keys "$app/Info.plist"
