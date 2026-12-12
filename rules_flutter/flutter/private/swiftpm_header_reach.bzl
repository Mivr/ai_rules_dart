"""The headers a C-family SwiftPM target reaches, found by reading its includes.

A target's `headerSearchPath` may name a directory that holds much more than the target needs
(`FirebaseCore` names the package root, `../..`). Making every header under it an input of every
compile would stage the whole package for each one. This reads what the sources and headers include
and lists the files an include resolves to: a quoted include against the including file's directory,
then each search path; an angle include against each search path. An include that resolves nowhere
is a system header or one of a dependency, and is left alone. `#if` is not evaluated, so a header an
inactive branch includes is listed too: the list is a superset of what one compile reads, and exact for
what any compile of the target can read. A header chosen by a macro (`#include HEADER`) is not found;
SwiftPM has the same blind spot only for `-I` order, not for the file, so such a target fails its
compile with a missing header, never with a wrong result.
"""

load(":swiftpm_paths.bzl", "swiftpm_join_path", "swiftpm_normalize_relative_path")

visibility(["//flutter/...", "//tests/..."])

_SCANNED_EXTENSIONS = ["h", "hh", "hpp", "hxx", "inc", "def", "c", "m", "mm", "cc", "cpp", "cxx"]

def _quoted_or_angle(text):
    """Read one `"name"` or `<name>` at the start of `text`; return `(name, quoted)` or None."""
    text = text.lstrip()
    if text.startswith("\""):
        end = text.find("\"", 1)
        return (text[1:end], True) if end > 1 else None
    if text.startswith("<"):
        end = text.find(">", 1)
        return (text[1:end], False) if end > 1 else None
    return None

def swiftpm_scan_includes(text):
    """The `#include`/`#import`/`__has_include` operands of one source text.

    Args:
        text: The file's contents.

    Returns:
        A list of `(name, quoted)` tuples, in file order.
    """
    found = []
    for line in text.split("\n"):
        stripped = line.lstrip()
        if stripped.startswith("#"):
            directive = stripped[1:].lstrip()
            for word in ["include_next", "include", "import"]:
                if directive.startswith(word):
                    operand = _quoted_or_angle(directive[len(word):])
                    if operand:
                        found.append(operand)
                    break
        for marker in ["__has_include(", "__has_include_next("]:
            rest = line
            for _ in range(len(line)):
                at = rest.find(marker)
                if at < 0:
                    break
                operand = _quoted_or_angle(rest[at + len(marker):])
                if operand:
                    found.append(operand)
                rest = rest[at + len(marker):]
    return found

def _resolve(name, quoted, including_dir, search_dirs, is_file):
    """The package-relative path an include resolves to, or None."""
    dirs = ([including_dir] if quoted else []) + search_dirs
    for directory in dirs:
        joined = swiftpm_normalize_relative_path(swiftpm_join_path(directory, name))
        if joined.ok and joined.path and is_file(joined.path):
            return joined.path
    return None

def swiftpm_reachable_headers(starts, search_dirs, is_file, read, bound):
    """The files reached from `starts` through includes that resolve in the package.

    Args:
        starts: The package-relative files to read first (sources and headers of the target).
        search_dirs: The package-relative directories an include resolves against, in order.
        is_file: A function from a package-relative path to whether it is a file.
        read: A function from a package-relative path to its text.
        bound: At most this many files are read.

    Returns:
        `struct(ok, error, files)`: `files` is the sorted list of resolved files, the starts not
        included unless an include reaches them.
    """
    reached = {}
    seen = {}
    queue = list(starts)
    for _ in range(bound):
        if not queue:
            return struct(ok = True, error = "", files = sorted(reached.keys()))
        current = queue.pop()
        if current in seen:
            continue
        seen[current] = True
        if current.rsplit(".", 1)[-1] not in _SCANNED_EXTENSIONS:
            continue
        including_dir = current.rpartition("/")[0]
        for name, quoted in swiftpm_scan_includes(read(current)):
            resolved = _resolve(name, quoted, including_dir, search_dirs, is_file)
            if resolved and resolved not in reached:
                reached[resolved] = True
                queue.append(resolved)
    return struct(ok = False, error = "more than %d files reached from the target's sources" % bound, files = [])
