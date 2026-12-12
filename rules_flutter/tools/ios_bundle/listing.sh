# shellcheck shell=bash
# `listing`, the description of an iOS .app that e2e/ios_pods (leg E of flutter-full.yaml) and
# e2e/ios_spm (describe_app.sh) share. Source this file; it only defines functions.

# links_of <Mach-O file>: the libraries it links, sorted, on one line. An image's own install name
# (LC_ID_DYLIB, `otool -D`, one per architecture) is no dependency and is left out: otool -L prints it
# first, and on a hosted Xcode it is a temporary path of the build machine for some frameworks.
links_of() {
  local ids
  ids="$(otool -D "$1" | tail -n +2 | LC_ALL=C sort -u)"
  otool -L "$1" | tail -n +2 | awk '{print $1}' | awk -v ids="$ids" 'BEGIN { n = split(ids, a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") skip[a[i]] = 1 } !($1 in skip)' | LC_ALL=C sort | tr '\n' ' '
}

# listing <.app directory>: a line per file, `path<TAB>contents`; a Mach-O file by its
# architectures and what it links, any other file by its sha256.
listing() (
  cd "$1" && find . -type f | LC_ALL=C sort | while read -r f; do
    if file -b "$f" | grep -q 'Mach-O'; then
      printf '%s\tmacho archs=%s links=%s\n' "$f" "$(lipo -archs "$f" 2> /dev/null | tr ' ' ',')" "$(links_of "$f")"
    else
      printf '%s\t%s\n' "$f" "$(shasum -a 256 "$f" | cut -d' ' -f1)"
    fi
  done
)

# plist_keys <Info.plist>: the plist as `plutil -p` prints it (keys sorted), less the keys of the
# machine and the Xcode that built it, which differ between two builds of the same source.
plist_keys() {
  plutil -p "$1" | grep -v -E '^  "(BuildMachineOSBuild|DTCompiler|DTPlatformBuild|DTPlatformName|DTPlatformVersion|DTSDKBuild|DTSDKName|DTXcode|DTXcodeBuild)" =>'
}
