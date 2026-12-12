# shellcheck shell=bash
# `keep_links`, the part of describe_app.sh that reduces the Mach-O lines of `listing` to what says
# something about the app. Source this file; it only defines a function.

# keep_links: reads `listing` lines on stdin. `otool -L` of a universal file names the file once for
# each architecture and lists the libraries once for each: the names go and each library is listed
# once. Of the libraries only the @rpath and @executable_path ones say something about the app (which
# of its own images link which). System libraries (/usr/lib, /System) are the SDK's: a runner on
# another Xcode links others (Runner.debug.dylib also links /usr/lib/swift/libswiftCoreMedia.dylib
# there). Any other absolute path is the build machine's (`otool -L` of Sentry.framework prints
# /private/var/folders/.../swbuild.tmp.*/arm64-apple as names).
keep_links() {
  awk -F'\t' -v OFS='\t' '$2 ~ /^macho / {
    n = split($2, parts, " links="); n = split(parts[2], libs, " "); out = ""; delete seen
    for (i = 1; i <= n; i++) if (libs[i] ~ /^@(rpath|executable_path)\// && !(libs[i] in seen)) { seen[libs[i]] = 1; out = out libs[i] " " }
    sub(/ $/, "", out)
    $2 = parts[1] " links=" out
  } { print }'
}
