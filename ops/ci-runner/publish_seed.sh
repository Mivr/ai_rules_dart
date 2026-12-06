#!/usr/bin/env bash
# CI-NET: publish the repository cache a warm-up filled, for the slots to seed from (they mount <dir> read-only at
# /opt/aird-cache and copy /opt/aird-cache/repos/content_addressable).
#
# Usage: publish_seed.sh <ro-cache dir> <new directory name inside it>
# Keeps `contents/` (the unpacked repositories: slots with --repo-overlay-dir lay a writable overlay over the seed and
# need it, extracting them again is half of a cold start) unless AIRD_SEED_KEEP_CONTENTS=0, which is for slots that
# copy the seed (the tree is 5x larger than content_addressable/). Prunes the oldest files of content_addressable/
# until it is at most AIRD_SEED_MAX_MB (default 3072, 16384 with contents), then points the `repos` symlink at the new
# directory with an atomic rename, so a job always sees a whole seed. The previous seed is kept for one more round (a
# job may still be copying it); older ones are deleted.
set -euo pipefail
dir="${1:?usage: publish_seed.sh <ro-cache dir> <new directory name>}"
name="${2:?usage: publish_seed.sh <ro-cache dir> <new directory name>}"
keep_contents="${AIRD_SEED_KEEP_CONTENTS:-1}"
[[ "$keep_contents" =~ ^[01]$ ]] || { echo "publish_seed.sh: AIRD_SEED_KEEP_CONTENTS must be 0 or 1, got '$keep_contents'" >&2; exit 2; }
if [ "$keep_contents" = 1 ]; then max_mb="${AIRD_SEED_MAX_MB:-16384}"; else max_mb="${AIRD_SEED_MAX_MB:-3072}"; fi
[[ "$name" =~ ^repos\.[0-9]+$ ]] || { echo "publish_seed.sh: '$name' is not repos.<number>" >&2; exit 2; }
[[ "$max_mb" =~ ^[0-9]+$ ]] || { echo "publish_seed.sh: AIRD_SEED_MAX_MB must be a number, got '$max_mb'" >&2; exit 2; }
new="$dir/$name"
[ -d "$new/content_addressable" ] || { echo "publish_seed.sh: $new/content_addressable does not exist; the warm-up fetched nothing" >&2; exit 1; }
chmod -R u+w "$new"
if [ "$keep_contents" = 0 ]; then rm -rf "${new:?}/contents"; fi

# Prune: newest first until the cap is reached; the rest goes.
find "$new/content_addressable" -type f -printf '%T@ %s %p\n' | sort -rn \
    | awk -v cap=$((max_mb * 1048576)) '{ total += $2; if (total > cap) { sub(/^[^ ]+ [^ ]+ /, ""); print } }' \
    | while IFS= read -r f; do rm -f -- "$f"; done
size="$(du -sm "$new/content_addressable" | cut -f1)"

# Atomic swap: the symlink is replaced by a rename.
old="$(readlink "$dir/repos" 2>/dev/null || true)"
ln -sfn "$name" "$dir/repos.link.$$"
mv -T "$dir/repos.link.$$" "$dir/repos"
for d in "$dir"/repos.[0-9]*; do
    [ -e "$d" ] || continue
    b="$(basename "$d")"
    [ "$b" = "$name" ] || [ "$b" = "$old" ] || rm -rf "${d:?}"
done
echo "publish_seed.sh: repos -> $name (${size} MB, cap ${max_mb} MB), previous ${old:-none} kept"
