#!/usr/bin/env bash
# CI-NET: publish the repository cache a warm-up filled, for the slots to seed from (they mount <dir> read-only at
# /opt/aird-cache and copy /opt/aird-cache/repos/content_addressable).
#
# Usage: publish_seed.sh <ro-cache dir> <new directory name inside it>
# Keeps `contents/` (the unpacked repositories: slots with --repo-overlay-dir lay a writable overlay over the seed and
# need it, extracting them again is half of a cold start) unless AIRD_SEED_KEEP_CONTENTS=0, which is for slots that
# copy the seed (the tree is 5x larger than content_addressable/). Prunes the oldest files of content_addressable/
# until it is at most AIRD_SEED_MAX_MB (default 3072, 16384 with contents), then points the `repos` symlink at the new
# directory with an atomic rename, so a job always sees a whole seed. A replaced seed is kept for AIRD_SEED_KEEP_SECONDS after it was replaced (a job may still use it); the total size and the free disk are checked first.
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

# Join identical files by hardlink (dedupe_seed.py): the warm-up unpacks the same SDK once per workspace, so about half
# of a seed is copies. AIRD_SEED_DEDUPE=0 skips it.
dedupe="${AIRD_SEED_DEDUPE:-1}"
[[ "$dedupe" =~ ^[01]$ ]] || { echo "publish_seed.sh: AIRD_SEED_DEDUPE must be 0 or 1, got '$dedupe'" >&2; exit 2; }
if [ "$dedupe" = 1 ]; then
    before="$(du -sm "$new" | cut -f1)"
    python3 -I "$(dirname "${BASH_SOURCE[0]}")/dedupe_seed.py" "$new" \
        || { rm -rf "${new:?}"; echo "publish_seed.sh: NOT published: deduplicating $name failed; the previous seed stays" >&2; exit 1; }
    echo "publish_seed.sh: $name was ${before} MB before deduplication"
fi

# What the seed costs on disk, in total (content_addressable and contents), and whether the disk can take it.
total="$(du -sm "$new" | cut -f1)"
max_total="${AIRD_SEED_MAX_TOTAL_MB:-24576}"
min_free="${AIRD_SEED_MIN_FREE_MB:-20480}"
free_mb="$(df -Pm "$dir" | awk 'NR==2 { print $4 }')"
[[ "$max_total" =~ ^[0-9]+$ && "$min_free" =~ ^[0-9]+$ ]] || { echo "publish_seed.sh: AIRD_SEED_MAX_TOTAL_MB and AIRD_SEED_MIN_FREE_MB must be numbers" >&2; exit 2; }
if (( total > max_total )); then
    top="$(du -sm "$new"/content_addressable "$new"/contents/*/* 2>/dev/null | sort -rn | head -3 | awk '{ printf "%s MB %s; ", $1, $2 }' || true)"
    rm -rf "${new:?}"
    echo "publish_seed.sh: NOT published: $name is ${total} MB in total, over AIRD_SEED_MAX_TOTAL_MB=${max_total}; largest: ${top:-none}; the previous seed stays" >&2
    exit 1
fi
if (( free_mb < min_free )); then
    rm -rf "${new:?}"
    echo "publish_seed.sh: NOT published: ${free_mb} MB free under $dir, under AIRD_SEED_MIN_FREE_MB=${min_free}; the previous seed stays" >&2
    exit 1
fi

# Atomic swap: the symlink is replaced by a rename. The seed it replaces is `touch`ed, so its mtime is the time it was
# replaced; a seed is deleted only when it was replaced more than AIRD_SEED_KEEP_SECONDS ago (default 8 h, over the 7 h
# of the longest job): a job that started just before the swap may still have it as the lower directory of its overlay,
# and two warm-ups within a few hours must not delete it.
keep_s="${AIRD_SEED_KEEP_SECONDS:-28800}"
[[ "$keep_s" =~ ^[0-9]+$ ]] || { echo "publish_seed.sh: AIRD_SEED_KEEP_SECONDS must be a number, got '$keep_s'" >&2; exit 2; }
old="$(readlink "$dir/repos" 2>/dev/null || true)"
ln -sfn "$name" "$dir/repos.link.$$"
mv -T "$dir/repos.link.$$" "$dir/repos"
if [ -n "$old" ] && [ -d "$dir/$old" ]; then touch "$dir/$old"; fi
now="$(date +%s)"
# A seed a slot's overlay volume still has as its lower directory stays too (an idle slot can hold it for days); when
# the volumes cannot be inspected, nothing is removed.
if used="$("$(dirname "${BASH_SOURCE[0]}")/seed_in_use.sh" "$dir")"; then
    for d in "$dir"/repos.[0-9]*; do
        [ -e "$d" ] || continue
        b="$(basename "$d")"
        [ "$b" = "$name" ] && continue
        grep -qxF -- "$b" <<< "$used" && continue
        if (( now - $(stat -c %Y "$d") >= keep_s )); then rm -rf "${d:?}"; fi
    done
else
    echo "publish_seed.sh: cannot tell which seeds are in use; no old seed is removed" >&2
fi
left="$(du -sm "$dir" | cut -f1)"
echo "publish_seed.sh: repos -> $name (${total} MB in total, content_addressable ${size} MB of cap ${max_mb} MB), previous ${old:-none} kept for ${keep_s}s, ${left} MB in $dir, ${free_mb} MB free"
