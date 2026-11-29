"""The stand-in a plugin spoke writes for a refused Apple side (`apple_unbuildable.bzl`).

An app's `pub_packages` reach every plugin package of the lock in the
execution configuration; on a Mac that configuration selects the packages'
macOS sides. The stand-in therefore passes there, and fails analysis with the
refusal everywhere else, but only on a Bazel where
`ctx.configuration.is_tool_configuration()` is public API. On an older Bazel
the call would fail with an API error instead of the refusal, so there the
stand-in fails wherever it is analysed, as it did before the check existed.
"""

visibility(["//flutter/..."])

_DOC = '''\
"""Stands in for the Apple side of a plugin that cannot be read."""

'''

_RULE = """
flutter_apple_plugin_unbuildable = rule(
    implementation = _flutter_apple_plugin_unbuildable_impl,
    attrs = {"message": attr.string(mandatory = True)},
    doc = "Fails analysis with `message`: an Apple build of the plugin reaches it, no other build does.",
)
"""

_FAILS_EVERYWHERE = _DOC + """\
def _flutter_apple_plugin_unbuildable_impl(ctx):
    fail(ctx.attr.message)
""" + _RULE

_PASSES_IN_TOOLS = _DOC + """\
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")

def _flutter_apple_plugin_unbuildable_impl(ctx):
    # An app's `pub_packages` reach a plugin's Apple side in the execution
    # configuration, where nothing builds it: only the packages' files are read.
    if ctx.configuration.is_tool_configuration():
        return [CcInfo()]
    fail(ctx.attr.message)
""" + _RULE

# Per major, the first version where the call is public, as bazel_features
# has it: (release, prerelease identifiers; empty for the release itself).
_FIRST_PUBLIC = {
    8: ((8, 7, 0), []),
    9: ((9, 1, 0), []),
    10: ((10, 0, 0), [(1, "pre"), (0, 20260329), (0, 2)]),
}

def _prerelease_ids(prerelease):
    return [(0, int(i)) if i.isdigit() else (1, i) for i in prerelease.split(".")]

def tool_configuration_public(bazel_version):
    """Whether `ctx.configuration.is_tool_configuration()` is public API in a Bazel.

    The rule of bazel_features' `is_tool_configuration_public`: 8.7.0 and
    later 8.x, 9.1.0 and later 9.x, 10.0.0-pre.20260329.2 and later 10.x,
    with a release candidate counted as its release and any other prerelease
    as earlier than its release. Unlike bazel_features, a later major also
    counts. A development build (an empty version) and a
    version this does not parse count as not public, so the stand-in keeps
    failing wherever it is analysed.

    Args:
        bazel_version: `native.bazel_version`, e.g. `"9.3.0"` or `"9.1.0rc2"`.

    Returns:
        True when the call is public API.
    """
    release = bazel_version.partition(" ")[0]
    prerelease = ""
    for i in range(len(release)):
        if not (release[i].isdigit() or release[i] == "."):
            prerelease = release[i + 1:] if release[i] == "-" else release[i:]
            release = release[:i]
            break
    if prerelease.startswith("rc") and prerelease[2:].isdigit():
        prerelease = ""
    segments = release.split(".")
    if len(segments) != 3 or not all([s.isdigit() for s in segments]):
        return False
    version = tuple([int(s) for s in segments])
    if version[0] not in _FIRST_PUBLIC:
        return version[0] > 10
    first, first_prerelease = _FIRST_PUBLIC[version[0]]
    if version != first:
        return version > first
    if not prerelease:
        return True
    return bool(first_prerelease) and _prerelease_ids(prerelease) >= first_prerelease

def unbuildable_apple_bzl(tool_configuration_is_public):
    """The text of the spoke's `apple_unbuildable.bzl`.

    Args:
        tool_configuration_is_public: `tool_configuration_public(native.bazel_version)`.

    Returns:
        The stand-in that passes in a tool's configuration when the call is
        public API, or the one that fails wherever it is analysed.
    """
    return _PASSES_IN_TOOLS if tool_configuration_is_public else _FAILS_EVERYWHERE
