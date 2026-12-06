#!/usr/bin/env bash
# CI-NET: publish the repository cache a warm-up filled, for the slots to seed from (they mount <dir> read-only at
# /opt/aird-cache and copy /opt/aird-cache/repos/content_addressable).
#
# Usage: publish_seed.sh <ro-cache dir> <new directory name inside it>
# Keeps only content_addressable/ (the extracted `contents/` tree is 5x larger and is not copied by jobs), prunes the
# oldest files until it is at most AIRD_SEED_MAX_MB (default 3072), then points the `repos` symlink at the new
# directory with an atomic rename, so a job always sees a whole seed. The previous seed is kept for one more round (a
# job may still be copying it); older ones are deleted.
set -euo pipefail
dir="${1:?usage: publish_seed.sh <ro-cache dir> <new directory name>}"
name="${2:?usage: publish_seed.sh <ro-cache dir> <new directory name>}"
max_mb="${AIRD_SEED_MAX_MB:-3072}"
[[ "$name" =~ ^repos\.[0-9]+$ ]] || { echo "publish_seed.sh: '$name' is not repos.<number>" >&2; exit 2; }
[[ "$max_mb" =~ ^[0-9]+$ ]] || { echo "publish_seed.sh: AIRD_SEED_MAX_MB must be a number, got '$max_mb'" >&2; exit 2; }
new="$dir/$name"
[ -d "$new/content_addressable" ] || { echo "publish_seed.sh: $new/content_addressable does not exist; the warm-up fetched nothing" >&2; exit 1; }
chmod -R u+w "$new"
rm -rf "${new:?}/contents"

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
