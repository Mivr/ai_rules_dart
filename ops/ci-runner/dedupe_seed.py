#!/usr/bin/env python3
"""Hardlink identical regular files under one directory, so a seed pays for each distinct file once.

Usage: dedupe_seed.py [--dry-run] <directory>

The warm-up fills `contents/` with one unpacked copy of every repository per marker hash: the same Dart SDK, Flutter
engine or LLVM tree appears once per workspace that fetched it (about half of a seed is such copies). Two files are
joined when they have the same size, owner, mode and sha256. Slots read the seed through an overlay or copy it, and
nothing writes into it, so a shared inode is safe; `du` counts a hardlinked file once. Symlinks are not followed or
joined. Prints one summary line on stdout; an error names the path and exits 1.
"""
import collections
import hashlib
import os
import stat
import sys

MAX_LINKS = 30000  # ext4 allows 65000 links to one inode; stay well under so a new copy always fits


def _regular_files(root):
    """(size, path) of every non-empty regular file under root, symlinks excluded."""
    for base, _dirs, names in os.walk(root):
        for name in names:
            path = os.path.join(base, name)
            st = os.lstat(path)
            if stat.S_ISREG(st.st_mode) and st.st_size > 0:
                yield st, path


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def _join(canonical, path):
    """Replace path by a hardlink to canonical, atomically. Returns False when canonical has too many links."""
    if os.stat(canonical).st_nlink >= MAX_LINKS:
        return False
    tmp = f"{path}.dedupe.{os.getpid()}"
    os.link(canonical, tmp)
    os.replace(tmp, path)
    return True


def _dedupe_group(entries, dry_run):
    """entries: [(stat, path)] of one size. Returns (files joined, bytes saved)."""
    by_key = collections.defaultdict(list)
    for st, path in entries:
        key = (st.st_uid, st.st_gid, stat.S_IMODE(st.st_mode), _sha256(path))
        by_key[key].append((st, path))
    joined = saved = 0
    for same in by_key.values():
        canonical = same[0]
        for st, path in same[1:]:
            if (st.st_dev, st.st_ino) == (canonical[0].st_dev, canonical[0].st_ino):
                continue
            if not dry_run and not _join(canonical[1], path):
                canonical = (st, path)
                continue
            joined += 1
            saved += st.st_size
    return joined, saved


def dedupe(root, dry_run=False):
    by_size = collections.defaultdict(list)
    for st, path in _regular_files(root):
        by_size[st.st_size].append((st, path))
    joined = saved = 0
    for entries in by_size.values():
        if len(entries) > 1:
            j, s = _dedupe_group(entries, dry_run)
            joined, saved = joined + j, saved + s
    return joined, saved


def main(argv):
    dry_run = "--dry-run" in argv
    args = [a for a in argv if a != "--dry-run"]
    if len(args) != 1 or not os.path.isdir(args[0]):
        print("usage: dedupe_seed.py [--dry-run] <directory>", file=sys.stderr)
        return 2
    try:
        joined, saved = dedupe(args[0], dry_run)
    except OSError as err:
        print(f"dedupe_seed.py: {err.filename or args[0]}: {err.strerror}", file=sys.stderr)
        return 1
    verb = "would join" if dry_run else "joined"
    print(f"dedupe_seed.py: {verb} {joined} duplicate files, {saved >> 20} MB of {args[0]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
