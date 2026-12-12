"""The repository rule of one SwiftPM binary target (slice 4 of docs/swiftpm-model.md).

Downloads the target's zip by `url` with the manifest `checksum` as its sha256, finds the xcframework in it,
reads whether its binary is a static archive or a dynamic library, and writes a BUILD file with one
`flutter_apple_xcframework_import` named like the target. It runs no `swift` and reads no `Package.swift`.
"""

load(":download.bzl", "pinned_download")
load(":flutter_pub_walk.bzl", "PUB_WALK_BOUND")
load(
    ":swiftpm_binary.bzl",
    "HEADER_BYTES",
    "swiftpm_binary_build",
    "swiftpm_binary_linkage",
    "swiftpm_binary_mismatch_message",
    "swiftpm_binary_parse_od",
    "swiftpm_binary_pick_xcframework",
)

visibility(["//flutter/..."])

_ARCHIVE = ".swiftpm_binary.zip"

def _xcframeworks(ctx):
    """The paths of the `.xcframework` directories in the extracted zip, found by a bounded walk."""
    found = []
    stack = ["."]
    for _ in range(PUB_WALK_BOUND):
        if not stack:
            break
        current = stack.pop()
        for child in ctx.path(current).readdir():
            if not child.is_dir:
                continue
            full = child.basename if current == "." else current + "/" + child.basename
            if child.basename.endswith(".xcframework"):
                found.append(full)
            elif child.basename != "__MACOSX":
                stack.append(full)
    return sorted(found)

def _slice_binary(ctx, xcframework):
    """The path of one slice's binary, the same linkage as every other slice's."""
    for slice_dir in sorted(ctx.path(xcframework).readdir(), key = lambda p: p.basename):
        if not slice_dir.is_dir:
            continue
        for entry in sorted(slice_dir.readdir(), key = lambda p: p.basename):
            name = entry.basename
            if name.endswith(".framework"):
                return entry.get_child(name[:-len(".framework")])
            if name.endswith(".a") or name.endswith(".dylib"):
                return entry
    return None

def _read_at(ctx, binary):
    def read(offset):
        result = ctx.execute(["od", "-An", "-tx1", "-j", str(offset), "-N", str(HEADER_BYTES), str(binary)])
        if result.return_code != 0:
            return []
        return swiftpm_binary_parse_od(result.stdout)

    return read

def _why_not_fetched(ctx):
    """Tells a file whose checksum differs from a URL nobody answered. Runs only when the fetch failed.

    The probe takes the file without a digest, to read its checksum for the message; the bytes are
    deleted at once and never used.
    """
    probe = ctx.download(url = [ctx.attr.url], output = ".probe", allow_fail = True)
    if not probe.success:
        return "no URL answered"
    ctx.delete(".probe")
    return "the file at that URL has the checksum {actual}, which differs from the manifest checksum".format(actual = probe.sha256)

def _impl(ctx):
    identity = ctx.attr.identity
    target = ctx.attr.target
    fetched = pinned_download(ctx, url = [ctx.attr.url], output = _ARCHIVE, sha256 = ctx.attr.checksum, allow_fail = True)
    if not fetched.success:
        fail(swiftpm_binary_mismatch_message(identity, target, ctx.attr.url, ctx.attr.checksum, _why_not_fetched(ctx)))
    ctx.extract(_ARCHIVE, type = "zip")
    ctx.delete(_ARCHIVE)

    picked = swiftpm_binary_pick_xcframework(_xcframeworks(ctx), target)
    if picked.error:
        fail("SwiftPM package {identity}: binary target {target}: {error}.".format(identity = repr(identity), target = repr(target), error = picked.error))
    binary = _slice_binary(ctx, picked.path)
    if binary == None:
        fail("SwiftPM package {identity}: binary target {target}: no slice of {path} holds a framework, `.a` or `.dylib`.".format(identity = repr(identity), target = repr(target), path = picked.path))
    read = _read_at(ctx, binary)
    kind = swiftpm_binary_linkage(read(0), read)
    if kind.error:
        fail("SwiftPM package {identity}: binary target {target}: {path} is {error}.".format(identity = repr(identity), target = repr(target), path = binary, error = kind.error))
    ctx.file("BUILD.bazel", swiftpm_binary_build(identity, target, picked.path, kind.linkage))
    return ctx.repo_metadata(reproducible = True)

swiftpm_binary_target = repository_rule(
    implementation = _impl,
    doc = "One binary target of `swiftpm_model.json`: its zip, fetched by `url` and `checksum`, imported as an xcframework.",
    attrs = {
        "checksum": attr.string(mandatory = True, doc = "The manifest `checksum`: the sha256 of the zip."),
        "identity": attr.string(mandatory = True, doc = "The SwiftPM identity of the package."),
        "target": attr.string(mandatory = True, doc = "The binary target's name."),
        "url": attr.string(mandatory = True, doc = "The zip's URL."),
    },
)
