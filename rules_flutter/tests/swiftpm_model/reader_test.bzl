"""Tests of the model reader: reached packages, repository names, and the BUILD text of a package."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:flutter_pub_apple_swiftpm.bzl", "swiftpm_model_dep_packages", "swiftpm_model_package_build", "swiftpm_model_reached_packages", "swiftpm_model_repo_name")
load("//flutter/private/swiftpm_model:validate.bzl", "validate_model")

_SHA_A = "a" * 64
_SHA_B = "b" * 64
_SHA_C = "c" * 64

def _package(sha, targets, products, name = ""):
    return {
        "name": name or "Pkg" + sha[:1],
        "products": products,
        "source": {"archive": "https://example.com/%s.tar.gz" % sha[:4], "revision": "r", "sha256": sha, "url": "https://example.com/x", "version": "1.0.0"},
        "targets": targets,
        "traits": [],
    }

def _swift(deps = [], resources = []):
    return {"c99name": "S", "deps": deps, "kind": "swift", "path": "Sources/S", "resources": resources, "settings": [], "sources": ["S.swift"]}

def _model(plugins = None):
    if plugins == None:
        plugins = {"native_plugin": {"products": [{"package": "pkg", "name": "Native"}]}}
    clang = {
        "c99name": "Native",
        "deps": [{"target": "Swifty"}, {"package": "lib", "product": "Lib"}, {"package": "lib", "product": "Lib", "when": {"platforms": ["tvos"]}}],
        "kind": "clang",
        "path": "Sources/Native",
        "public_header_files": ["Native.h"],
        "public_headers": "include",
        "resources": [],
        "settings": [
            {"tool": "c", "kind": "header_search_path", "path": "private"},
            {"tool": "c", "kind": "define", "name": "FLAG", "value": "1"},
            {"tool": "c", "kind": "define", "name": "MAC_ONLY", "when": {"platforms": ["macos"]}},
            {"tool": "linker", "kind": "linked_framework", "name": "UIKit"},
        ],
        "sources": ["Native.m"],
    }
    return {
        "inputs": {"Package.resolved": "sha256:0", "host_inputs": {"env": [], "files": {}}, "manifests": {}},
        "overlap_unchecked": [],
        "packages": {
            "pkg": _package(_SHA_A, {
                "Native": clang,
                "Swifty": _swift(),
                "WithResources": _swift(resources = [{"path": "Resources/PrivacyInfo.xcprivacy", "rule": "process"}]),
                "Remote": {"kind": "binary", "url": "https://example.com/r.zip", "checksum": "0"},
            }, {"Native": ["Native"], "NeedsResources": ["WithResources"], "NeedsBinary": ["Remote"]}),
            "lib": _package(_SHA_B, {"Lib": _swift()}, {"Lib": ["Lib"]}),
            "unused": _package(_SHA_C, {"Unused": _swift()}, {"Unused": ["Unused"]}),
        },
        "plugins": plugins,
        "roots": {},
        "schema": 1,
        "sdk_aliases": {},
        "toolchain": {"manifest_choice": {}, "swift": "6.4.2"},
    }

def _build(model, identity = "pkg"):
    repos = {i: swiftpm_model_repo_name(i, p["source"]["sha256"]) for i, p in model["packages"].items()}
    package = model["packages"][identity]
    return swiftpm_model_package_build(identity, package, {d: repos[d] for d in swiftpm_model_dep_packages(package)}, {"Native": ["Sources/Native/private/Native_private.h"]})

def _fixture_valid_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, [], validate_model(_model(), "//:m.json"))
    return unittest.end(env)

_fixture_valid_test = unittest.make(_fixture_valid_impl)

def _repo_names_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "swift_pkg_" + _SHA_A, swiftpm_model_repo_name("pkg", _SHA_A))
    return unittest.end(env)

_repo_names_test = unittest.make(_repo_names_impl)

def _reached_impl(ctx):
    env = unittest.begin(ctx)

    # The plugin reaches `Native`, its same-package dep and the package `lib`; `unused` gets no repository.
    reached = swiftpm_model_reached_packages(_model())
    asserts.equals(env, {"lib": ["Lib"], "pkg": ["Native", "Swifty"]}, reached)

    # Adding one plugin adds exactly the packages it brings.
    more = _model({
        "native_plugin": {"products": [{"package": "pkg", "name": "Native"}]},
        "other_plugin": {"products": [{"package": "unused", "name": "Unused"}]},
    })
    asserts.equals(env, ["lib", "pkg", "unused"], sorted(swiftpm_model_reached_packages(more).keys()))

    # No plugin, no repository.
    asserts.equals(env, {}, swiftpm_model_reached_packages(_model({})))
    return unittest.end(env)

_reached_test = unittest.make(_reached_impl)

def _build_text_impl(ctx):
    env = unittest.begin(ctx)
    built = _build(_model())
    asserts.true(env, built.ok, built.error)
    text = built.text

    # Both kinds, the settings, the condition, the cross-package label and the generated module map.
    for part in ["objc_library(", "swift_library(", "\"Native_lib\"", "-DFLAG=1", "-DMAC_ONLY", "@platforms//os:macos", "-framework", "Sources/Native/private", "Sources/Native/private/Native_private.h", "@swift_lib_" + _SHA_B + "//:Lib", "swift_interop_hint"]:
        asserts.true(env, part in text, "%r is not in\n%s" % (part, text))

    # The tvOS-only dependency never holds on an Apple platform build: the library's `deps` and the
    # `deps` of its module maps name it once each.
    asserts.equals(env, 2, text.count("@swift_lib_"), text)

    # A C-family target with dependencies is given their module maps, as a response file plus
    # inputs, so an `@import` of another package's module resolves; one rule, no module named.
    for part in [
        "load(\"@rules_flutter//flutter/private:swiftpm_module_maps.bzl\", \"swiftpm_module_maps\")",
        "swiftpm_module_maps(\n    name = \"Native_lib_module_maps\"",
        "\"@$(execpath :Native_lib_module_maps)\"",
        "implementation_deps = [\":Native_lib_private_headers\", \":Native_lib_module_maps\"]",
        "\"-fautolink\"",
        "generates_header = True,",
        "generated_header_name = \"Swifty-Swift.h\"",
    ]:
        asserts.true(env, part in text, "%r is not in\n%s" % (part, text))
    asserts.equals(env, ["Sources/Native/include/module.modulemap"], built.files.keys())
    asserts.true(env, "header \"Native.h\"" in built.files["Sources/Native/include/module.modulemap"])

    # Nothing absolute, no home directory, no host.
    for bad in ["/Users/", "/home/", "= \"/", "\"/private"]:
        asserts.false(env, bad in text, "%r is in\n%s" % (bad, text))
    return unittest.end(env)

_build_text_test = unittest.make(_build_text_impl)

def _unsupported_impl(ctx):
    env = unittest.begin(ctx)
    text = _build(_model()).text

    # Both targets build as rules that fail when analysed, and the rest of the package still translates.
    asserts.true(env, "swiftpm_unsupported(\n    name = \"WithResources_lib\"" in text, text)
    asserts.true(env, "does not exist or is empty" in text, text)
    asserts.true(env, "Resources/PrivacyInfo.xcprivacy" in text, text)

    # A binary target no plugin reaches has no repository: it fails only when analysed.
    asserts.true(env, "swiftpm_unsupported(\n    name = \"Remote_lib\"" in text, text)
    asserts.true(env, "not reached by any plugin" in text, text)

    # The product that reaches the unsupported target aliases it, so the failure comes when it is analysed.
    asserts.true(env, "actual = \":WithResources_lib\"" in text, text)
    asserts.true(env, "actual = \":Native_lib\"" in text, text)
    return unittest.end(env)

_unsupported_test = unittest.make(_unsupported_impl)

def _unsafe_flags_impl(ctx):
    env = unittest.begin(ctx)
    model = _model()
    model["packages"]["lib"]["targets"]["Lib"]["settings"] = [{"tool": "c", "kind": "unsafe_flags", "flags": ["-Wx"]}]
    text = _build(model, "lib").text
    asserts.true(env, "unsafeFlags" in text and "swiftpm_unsupported" in text, text)
    return unittest.end(env)

_unsafe_flags_test = unittest.make(_unsafe_flags_impl)

def _in_package_model():
    """A package whose clang target names the package root as a header search path, as `FirebaseCore` does."""
    model = _model()
    model["packages"]["pkg"]["targets"]["Core"] = {
        "c99name": "Core",
        "deps": [],
        "kind": "clang",
        "module_map": {"umbrella": "Public/Core/Core.h"},
        "path": "Core/Sources",
        "public_header_files": ["Core/Core.h"],
        "public_headers": "Public",
        "resources": [],
        "settings": [{"tool": "c", "kind": "header_search_path", "path": "../.."}],
        "sources": ["Core.m"],
    }
    model["packages"]["pkg"]["products"]["Core"] = ["Core"]
    return model

def _in_package_search_path_impl(ctx):
    env = unittest.begin(ctx)
    model = _in_package_model()
    package = model["packages"]["pkg"]
    repos = {i: swiftpm_model_repo_name(i, p["source"]["sha256"]) for i, p in model["packages"].items()}
    built = swiftpm_model_package_build("pkg", package, {d: repos[d] for d in swiftpm_model_dep_packages(package)}, {"Core": ["Core/Sources/Private.h", "Core/Other.h"]})
    asserts.true(env, built.ok, built.error)
    text = built.text
    start = text.index("name = \"Core_lib\"")
    core = text[start:text.index("swift_interop_hint(", start)]

    # `../..` from `Core/Sources` is the package root: allowed inside the package, written as `.`.
    asserts.true(env, "includes = [\n        \".\",\n    ]" in core.replace("\n    ],\n    tags", "\n    ]"), core)
    asserts.true(env, "Core/Other.h" in core and "Core/Sources/Private.h" in core, core)

    # Modules on, so a source can `@import` the module of a Swift target; `SWIFT_PACKAGE` as in SwiftPM.
    asserts.true(env, "enable_modules = True," in core and "module_name = \"Core\"," in core, core)
    asserts.true(env, "\"-DSWIFT_PACKAGE=1\"" in core, core)
    asserts.true(env, "\"-DSWIFT_PACKAGE\"" in text[text.index("name = \"Swifty_lib\""):], text)

    # The model's umbrella header is written relative to the public headers.
    asserts.true(env, "umbrella header \"Core/Core.h\"" in built.files["Core/Sources/Public/module.modulemap"], built.files)
    return unittest.end(env)

_in_package_search_path_test = unittest.make(_in_package_search_path_impl)

def _swift_header_impl(ctx):
    env = unittest.begin(ctx)
    text = _build(_model()).text
    start = text.index("name = \"Swifty_lib\"")
    swifty = text[start:text.index(")\n", start)]

    # An Objective-C source imports a Swift target's module through the generated header and its map.
    asserts.true(env, "generates_header = True," in swifty and "generated_header_name = \"Swifty-Swift.h\"," in swifty, swifty)
    return unittest.end(env)

_swift_header_test = unittest.make(_swift_header_impl)

def swiftpm_reader_test_suite(name):
    unittest.suite(
        name,
        partial.make(_fixture_valid_test, size = "small"),
        partial.make(_repo_names_test, size = "small"),
        partial.make(_reached_test, size = "small"),
        partial.make(_build_text_test, size = "small"),
        partial.make(_unsupported_test, size = "small"),
        partial.make(_unsafe_flags_test, size = "small"),
        partial.make(_in_package_search_path_test, size = "small"),
        partial.make(_swift_header_test, size = "small"),
    )
