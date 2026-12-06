#!/usr/bin/env bash
# Build-time helper of the Dockerfile: download one pinned archive, check its sha256, unpack it, and move its single
# top-level directory to DEST, owned by UID:GID. Run as root during `docker build`; nothing else uses it.
#
#   install-pinned-archive.sh NAME URL SHA256 DEST UID GID
#
# It stops, naming NAME, when the checksum is empty, UNPINNED or different from the downloaded bytes, when the
# archive type is not .zip/.tar.gz, or when the archive does not hold exactly one top-level directory.
set -euo pipefail

die() { printf 'install-pinned-archive: %s\n' "$*" >&2; exit 1; }

[ "$#" -eq 6 ] || die "usage: NAME URL SHA256 DEST UID GID (got $# arguments)"
name="$1" url="$2" sha="$3" dest="$4" uid="$5" gid="$6"
case "$sha" in ""|UNPINNED) die "$name: sha256 is empty or UNPINNED; pins.json must pin it" ;; esac
[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "$name: sha256 must be 64 lowercase hex digits"
[ -n "$url" ] || die "$name: URL is empty"
[ ! -e "$dest" ] || die "$name: $dest already exists"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
archive="$work/archive"
curl -fsSL --retry 3 -o "$archive" "$url" || die "$name: download of $url failed"
echo "$sha  $archive" | sha256sum -c - >/dev/null || die "$name: sha256 of $url differs from the pin $sha"
mkdir "$work/x"
case "$url" in
    *.zip) unzip -q "$archive" -d "$work/x" ;;
    *.tar.gz) tar -xzf "$archive" -C "$work/x" ;;
    *) die "$name: $url is neither .zip nor .tar.gz" ;;
esac
rm -f "$archive"
tops=("$work"/x/*)
[ "${#tops[@]}" -eq 1 ] && [ -d "${tops[0]}" ] || die "$name: the archive must hold exactly one top-level directory"
install -d -o "$uid" -g "$gid" -m 0755 "$(dirname "$dest")"
mv "${tops[0]}" "$dest"
chown -R "$uid:$gid" "$dest"
printf 'install-pinned-archive: %s -> %s\n' "$name" "$dest"
