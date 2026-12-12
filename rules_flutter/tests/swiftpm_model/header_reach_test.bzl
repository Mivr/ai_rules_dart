"""Tests of `swiftpm_reachable_headers`: only what a target includes is an input, however wide its search path."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:swiftpm_header_reach.bzl", "swiftpm_reachable_headers", "swiftpm_scan_includes")

# A package like firebase-ios-sdk: the target names the package root as a search path, and the package
# holds a thousand headers the target never includes.
_FILES = {
    "Core/Sources/App.m": "#import \"Core/Sources/Private/Internal.h\"\n#import <Core/Public/Core.h>\n#import <Foundation/Foundation.h>\n",
    "Core/Sources/Private/Internal.h": "#import \"Sibling.h\"\n#include \"../Shared/Util.h\"\n",
    "Core/Sources/Private/Sibling.h": "#if __has_include(<Core/Extra/Maybe.h>)\n#import <Core/Extra/Maybe.h>\n#endif\n",
    "Core/Shared/Util.h": "",
    "Core/Extra/Maybe.h": "",
    "Core/Public/Core.h": "",
    "Other/Unrelated.h": "#import \"Nothing.h\"\n",
    "Other/Nothing.h": "",
}

def _scan_impl(ctx):
    env = unittest.begin(ctx)
    text = "\n".join([
        "#import \"a.h\"",
        "  #  include <b/c.h>",
        "// #include \"commented_but_scanned_is_fine.h\"",
        "#include_next <d.h>",
        "#if __has_include(<e.h>) && __has_include(\"f.h\")",
        "#define NOT_AN_INCLUDE \"g.h\"",
        "#pragma once",
    ])
    asserts.equals(env, [("a.h", True), ("b/c.h", False), ("d.h", False), ("e.h", False), ("f.h", True)], swiftpm_scan_includes(text))
    return unittest.end(env)

_scan_test = unittest.make(_scan_impl)

def _reach_impl(ctx):
    env = unittest.begin(ctx)
    found = swiftpm_reachable_headers(
        ["Core/Sources/App.m"],
        ["Core/Sources", "Core/Public", ""],
        lambda path: path in _FILES,
        lambda path: _FILES[path],
        1000,
    )
    asserts.true(env, found.ok, found.error)

    # A quoted include resolves against the including file first (`Sibling.h`, `../Shared/Util.h`), then the
    # search paths (`Core/Sources/Private/Internal.h` from the package root); a `__has_include` counts.
    asserts.equals(env, [
        "Core/Extra/Maybe.h",
        "Core/Public/Core.h",
        "Core/Shared/Util.h",
        "Core/Sources/Private/Internal.h",
        "Core/Sources/Private/Sibling.h",
    ], found.files)

    # The package root is a search path, and `Other/` is under it: it is not reached, so not listed.
    asserts.false(env, [f for f in found.files if f.startswith("Other/")] != [], found.files)

    # The system header resolves nowhere and is left alone.
    asserts.false(env, "Foundation/Foundation.h" in found.files)
    return unittest.end(env)

_reach_test = unittest.make(_reach_impl)

def _bound_impl(ctx):
    env = unittest.begin(ctx)
    found = swiftpm_reachable_headers(["Core/Sources/App.m"], ["Core/Sources", ""], lambda path: path in _FILES, lambda path: _FILES[path], 2)
    asserts.false(env, found.ok)
    asserts.true(env, "more than 2 files" in found.error, found.error)
    return unittest.end(env)

_bound_test = unittest.make(_bound_impl)

def swiftpm_header_reach_test_suite(name):
    unittest.suite(
        name,
        partial.make(_scan_test, size = "small"),
        partial.make(_reach_test, size = "small"),
        partial.make(_bound_test, size = "small"),
    )
