"""Binary targets of `swiftpm_model.json` (slice 4 of docs/swiftpm-model.md). Pure functions, no fetch.

A SwiftPM `binaryTarget(url:, checksum:)` is a zip with one xcframework. Each binary target a plugin
reaches becomes its own repository (`swiftpm_binary_repo.bzl`), fetched by `url` with the manifest
`checksum` (SwiftPM's sha256 of the zip) as the digest, so Bazel's repository cache serves it and a
wrong checksum fails the fetch. The repository holds one `flutter_apple_xcframework_import` named like
the target; the package repository aliases `<target>_lib` to it, which is the name the translator's
product blocks and dependency edges already use for a source target.

A package whose reached targets are all binary needs no source archive: its repository is created with
`source_unused`, downloads nothing, and holds only the aliases.
"""

visibility(["//flutter/...", "//tests/..."])

_NAME_CHARS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-"

# Mach-O `filetype` values (`mach/loader.h`): an object file is what a static archive holds.
_MH_OBJECT = 1
_MH_DYLIB = 6
_MH_BUNDLE = 8

_AR_MAGIC = [0x21, 0x3c, 0x61, 0x72, 0x63, 0x68, 0x3e, 0x0a]  # "!<arch>\n"
_MACHO_LE = [[0xcf, 0xfa, 0xed, 0xfe], [0xce, 0xfa, 0xed, 0xfe]]
_FAT = [0xca, 0xfe, 0xba, 0xbe]
_FAT64 = [0xca, 0xfe, 0xba, 0xbf]

# The bytes `swiftpm_binary_linkage` needs: the fat header and the first architecture's entry.
HEADER_BYTES = 24

def swiftpm_binary_repo_name(identity, target, checksum):
    """The repository name of one binary target.

    Args:
        identity: The SwiftPM identity of the package.
        target: The binary target's name.
        checksum: The manifest `checksum`, SwiftPM's sha256 of the zip.

    Returns:
        `swift_binary_<identity>_<target>_<checksum>`; a changed archive is a new repository, and the
        digest lets Bazel's repository cache serve it. Characters a repository name cannot hold in the
        target name become `_`.
    """
    safe = "".join([c if c in _NAME_CHARS else "_" for c in target.elems()])
    return "swift_binary_{identity}_{target}_{checksum}".format(identity = identity, target = safe, checksum = checksum)

def swiftpm_binary_repos(model, reached):
    """The repository of each binary target the model's plugins reach.

    Args:
        model: The decoded and validated `swiftpm_model.json`.
        reached: What `swiftpm_model_reached_packages` returns: package identity to reached targets.

    Returns:
        A dict of package identity to a dict of binary target name to its repository name. A package
        that reaches no binary target is absent.
    """
    found = {}
    for identity, names in reached.items():
        targets = model["packages"][identity]["targets"]
        for name in names:
            target = targets[name]
            if target["kind"] == "binary":
                found.setdefault(identity, {})[name] = swiftpm_binary_repo_name(identity, name, target["checksum"])
    return found

def swiftpm_binary_source_unused(package, reached_targets):
    """Whether no reached target of a package needs its source archive.

    Args:
        package: The package's model entry.
        reached_targets: The names of the package's reached targets.

    Returns:
        True when there is at least one reached target and every one is binary.
    """
    if not reached_targets:
        return False
    for name in reached_targets:
        if package["targets"][name]["kind"] != "binary":
            return False
    return True

def swiftpm_binary_alias_block(identity, name, target, repo):
    """The package BUILD rule that makes `<name>_lib` the binary target's import.

    Args:
        identity: The package identity.
        name: The binary target's name.
        target: The target's model entry.
        repo: The binary target's repository name, or "" when no plugin reaches it.

    Returns:
        `struct(needs_unsupported, text)`: the BUILD text, and whether it uses `swiftpm_unsupported`.
    """
    if repo:
        return struct(needs_unsupported = False, text = "alias(\n    name = {name},\n    actual = {actual},\n    tags = [\"manual\"],\n    visibility = [\"//visibility:public\"],\n)".format(
            name = repr(name + "_lib"),
            actual = repr("@{repo}//:{name}".format(repo = repo, name = name)),
        ))
    message = "SwiftPM package {identity}: binary target {name} ({url}) is not reached by any plugin of swiftpm_model.json, so no repository fetches it; run `bazel run //:swiftpm_pin`".format(
        identity = repr(identity),
        name = repr(name),
        url = target["url"],
    )
    return struct(needs_unsupported = True, text = "swiftpm_unsupported(\n    name = {name},\n    message = {message},\n    tags = [\"manual\"],\n    visibility = [\"//visibility:public\"],\n)".format(
        name = repr(name + "_lib"),
        message = repr(message),
    ))

def swiftpm_binary_source_free_build(identity, package, reached_targets, binary_repos):
    """The BUILD text of a package whose reached targets are all binary.

    Only the binary aliases and the products made of binary targets only: the other targets have no
    source here, and nothing reaches them.

    Args:
        identity: The package identity.
        package: The package's model entry.
        reached_targets: The names of the package's reached targets.
        binary_repos: A dict of binary target name to repository name for this package.

    Returns:
        The BUILD text.
    """
    blocks = ["load(\"@rules_swift//swift:swift.bzl\", \"swift_library_group\")"]
    for name in reached_targets:
        blocks.append(swiftpm_binary_alias_block(identity, name, package["targets"][name], binary_repos[name]).text)
    for product in sorted(package["products"].keys()):
        members = package["products"][product]
        if [m for m in members if package["targets"][m]["kind"] != "binary"]:
            continue
        if len(members) == 1:
            blocks.append("alias(\n    name = {name},\n    actual = {actual},\n    visibility = [\"//visibility:public\"],\n)".format(name = repr(product), actual = repr(":" + members[0] + "_lib")))
        else:
            blocks.append("swift_library_group(\n    name = {name},\n    deps = [\n        {deps},\n    ],\n    visibility = [\"//visibility:public\"],\n)".format(
                name = repr(product),
                deps = ",\n        ".join([repr(":" + m + "_lib") for m in members]),
            ))
    return "\n\n".join(blocks) + "\n"

def swiftpm_binary_pick_xcframework(found, target):
    """The xcframework a binary target's zip holds.

    Args:
        found: The paths of the `.xcframework` directories in the extracted zip, relative to its root.
        target: The binary target's name.

    Returns:
        `struct(path, error)`: the path, or an error that says what was found.
    """
    if len(found) == 1:
        return struct(path = found[0], error = "")
    named = [f for f in found if f.rsplit("/", 1)[-1] == target + ".xcframework"]
    if len(named) == 1:
        return struct(path = named[0], error = "")
    if not found:
        return struct(path = "", error = "the archive holds no .xcframework directory")
    return struct(path = "", error = "the archive holds {count} .xcframework directories ({found}) and none is named {target}.xcframework".format(count = len(found), found = ", ".join(sorted(found)), target = target))

def swiftpm_binary_parse_od(text):
    """The bytes of `od -An -tx1` output.

    Args:
        text: The output.

    Returns:
        A list of integers.
    """
    return [int(h, 16) for h in text.replace("\n", " ").split(" ") if h]

def _le(data, start):
    return data[start] + data[start + 1] * 256 + data[start + 2] * 65536 + data[start + 3] * 16777216

def _be(data, start, count):
    value = 0
    for i in range(count):
        value = value * 256 + data[start + i]
    return value

def swiftpm_binary_linkage(header, read_at):
    """Whether a framework's binary is a static archive or a dynamic library.

    Args:
        header: The first `HEADER_BYTES` bytes of the file, as integers.
        read_at: A function of a byte offset to the `HEADER_BYTES` bytes at it, for a universal binary.

    Returns:
        `struct(linkage, error)`: `"static"` or `"dynamic"`, or an error saying what the file is.
    """
    first = _plain(header)
    if first.linkage or first.error:
        return first
    offset = _be(header, 16, 8 if header[:4] == _FAT64 else 4)
    inner = _plain(read_at(offset))
    if not inner.linkage and not inner.error:
        return struct(linkage = "", error = "a universal binary whose first architecture is itself universal")
    return inner

def _plain(header):
    """The linkage of a header that is not universal; neither field set means it is universal."""
    if len(header) < HEADER_BYTES:
        return struct(linkage = "", error = "the file is shorter than {n} bytes".format(n = HEADER_BYTES))
    if header[:8] == _AR_MAGIC:
        return struct(linkage = "static", error = "")
    if header[:4] in _MACHO_LE:
        kind = _le(header, 12)
        if kind == _MH_OBJECT:
            return struct(linkage = "static", error = "")
        if kind in (_MH_DYLIB, _MH_BUNDLE):
            return struct(linkage = "dynamic", error = "")
        return struct(linkage = "", error = "a Mach-O file of type {kind}, which is neither an object nor a dynamic library".format(kind = kind))
    if header[:4] in (_FAT, _FAT64):
        return struct(linkage = "", error = "")
    return struct(linkage = "", error = "a file that is neither an `ar` archive nor a Mach-O binary")

def swiftpm_binary_build(identity, target, xcframework, linkage):
    """The BUILD file of one binary target's repository.

    Args:
        identity: The package identity.
        target: The binary target's name.
        xcframework: The path of the `.xcframework` directory in the repository.
        linkage: `"static"` or `"dynamic"`.

    Returns:
        The BUILD text: the xcframework's files, and the import named like the target.
    """
    label = xcframework.rsplit("/", 1)[-1]
    return "\n".join([
        "# The binary target {target} of SwiftPM package {identity}.".format(target = target, identity = identity),
        "load(\"@rules_flutter//flutter:ios.bzl\", \"flutter_apple_xcframework_import\")",
        "",
        "package(default_visibility = [\"//visibility:public\"])",
        "",
        "filegroup(",
        "    name = {label},".format(label = repr(label)),
        "    srcs = glob([{pattern}]),".format(pattern = repr(xcframework + "/**")),
        ")",
        "",
        "flutter_apple_xcframework_import(",
        "    name = {name},".format(name = repr(target)),
        "    framework = {label},".format(label = repr(":" + label)),
        "    linkage = {linkage},".format(linkage = repr(linkage)),
        ")",
        "",
    ])

def swiftpm_binary_mismatch_message(identity, target, url, checksum, error):
    """The failure of a binary target whose archive cannot be fetched or does not match.

    Args:
        identity: The package identity.
        target: The binary target's name.
        url: The target's `url`.
        checksum: The manifest `checksum`.
        error: What the fetch reported.

    Returns:
        The message, naming the target and the package.
    """
    return "SwiftPM package {identity}: binary target {target} could not be fetched from {url} with the manifest checksum {checksum}: {error}. If the checksum is wrong, run `bazel run //:swiftpm_pin` to read it again from the package's Package.swift.".format(
        identity = repr(identity),
        target = repr(target),
        url = url,
        checksum = checksum,
        error = error,
    )
