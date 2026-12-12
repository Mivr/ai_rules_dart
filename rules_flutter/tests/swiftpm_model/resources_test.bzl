"""Tests of SwiftPM resources (slice 5): bundle name, place and files, accessors, and that no compile action reads a resource."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:flutter_pub_apple_swiftpm.bzl", "swiftpm_model_package_build")
load("//flutter/private:swiftpm_resources.bzl", "swiftpm_bundle_name", "swiftpm_resource_plan")

_SHA = "a" * 64

def _target(kind, resources, sources = None):
    base = {"c99name": "T", "deps": [], "kind": kind, "path": "Sources/T", "resources": resources, "settings": [], "sources": sources or (["T.swift"] if kind == "swift" else ["T.c"])}
    if kind == "clang":
        base["public_headers"] = "include"
        base["public_header_files"] = ["T.h"]
    return base

def _model(targets, **extra):
    package = {
        "name": "Pkg",
        "products": {"T": ["T"]},
        "source": {"archive": "https://example.com/a.tar.gz", "revision": "r", "sha256": _SHA, "url": "https://example.com/x", "version": "1.0.0"},
        "targets": targets,
        "traits": [],
    }
    package.update(extra)
    return package

def _build(targets, listing, **extra):
    return swiftpm_model_package_build("pkg", _model(targets, **extra), {}, {}, listing)

_RES = [
    {"path": "Resources", "rule": "process"},
    {"path": "Static", "rule": "copy"},
    {"path": "PrivacyInfo.xcprivacy", "rule": "process"},
]
_LISTING = {
    "Resources": ["Resources/data.json", "Resources/en.lproj/Localizable.strings", "Resources/de.lproj/Localizable.strings"],
    "Static": ["Static/a.txt", "Static/sub/b.txt"],
    "PrivacyInfo.xcprivacy": ["PrivacyInfo.xcprivacy"],
}

def _plan(resources = _RES, listing = _LISTING, localization = ""):
    return swiftpm_resource_plan("Pkg", "T", "Sources/T", resources, listing, localization)

def _dests(plan):
    return {e.src: e.dest for e in plan.entries}

def _name_and_files_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "Pkg_T.bundle", swiftpm_bundle_name("Pkg", "T"))
    plan = _plan()
    asserts.true(env, plan.ok, plan.error)
    asserts.equals(env, "Pkg_T.bundle", plan.bundle)
    asserts.equals(env, {
        "Sources/T/PrivacyInfo.xcprivacy": "PrivacyInfo.xcprivacy",
        "Sources/T/Resources/data.json": "data.json",
        "Sources/T/Resources/de.lproj/Localizable.strings": "de.lproj/Localizable.strings",
        "Sources/T/Resources/en.lproj/Localizable.strings": "en.lproj/Localizable.strings",
        "Sources/T/Static/a.txt": "Static/a.txt",
        "Sources/T/Static/sub/b.txt": "Static/sub/b.txt",
    }, _dests(plan))
    return unittest.end(env)

_name_and_files_test = unittest.make(_name_and_files_impl)

def _info_impl(ctx):
    env = unittest.begin(ctx)
    plain = _plan()
    asserts.false(env, "CFBundleDevelopmentRegion" in plain.info, plain.info)
    localized = _plan(localization = "en")
    asserts.true(env, "<key>CFBundleDevelopmentRegion</key>\n    <string>en</string>" in localized.info, localized.info)
    return unittest.end(env)

_info_test = unittest.make(_info_impl)

def _refusals_impl(ctx):
    env = unittest.begin(ctx)
    assets = _plan([{"path": "A.xcassets", "rule": "process"}], {"A.xcassets": ["A.xcassets/Contents.json"]})
    asserts.false(env, assets.ok)
    asserts.true(env, "A.xcassets" in assets.error, assets.error)

    # `copy` keeps an asset catalog as it is.
    asserts.true(env, _plan([{"path": "A.xcassets", "rule": "copy"}], {"A.xcassets": ["A.xcassets/Contents.json"]}).ok)
    clash = _plan([{"path": "a", "rule": "process"}, {"path": "b", "rule": "process"}], {"a": ["a/x.txt"], "b": ["b/x.txt"]})
    asserts.false(env, clash.ok)
    asserts.true(env, "both go to \"x.txt\"" in clash.error, clash.error)
    missing = _plan([{"path": "gone", "rule": "process"}], {})
    asserts.false(env, missing.ok)
    return unittest.end(env)

_refusals_test = unittest.make(_refusals_impl)

def _swift_build_impl(ctx):
    env = unittest.begin(ctx)
    built = _build({"T": _target("swift", _RES)}, {"T": _LISTING}, name = "Pkg", default_localization = "en")
    asserts.true(env, built.ok, built.error)
    text = built.text

    # The accessor is a source of the library; the bundle is reached through `data` only.
    accessor = "Sources/T/T_resource_bundle_accessor.swift"
    asserts.equals(env, [accessor], built.files.keys())
    asserts.true(env, "extension Foundation.Bundle" in built.files[accessor] and "static let module" in built.files[accessor], built.files[accessor])
    asserts.true(env, "\"Pkg_T.bundle\"" in built.files[accessor], built.files[accessor])
    asserts.true(env, "swiftpm_resource_bundle(\n    name = 'T_resources'," in text.replace("\"", "'"), text)
    asserts.true(env, "bundle = \"Pkg_T.bundle\"" in text, text)
    asserts.true(env, "data = [\":T_bundle\"]" in text, text)
    asserts.true(env, "apple_bundle_import(" in text, text)
    asserts.true(env, "<string>en</string>" in text, text)
    return unittest.end(env)

_swift_build_test = unittest.make(_swift_build_impl)

def _clang_build_impl(ctx):
    env = unittest.begin(ctx)
    built = _build({"T": _target("clang", _RES)}, {"T": _LISTING})
    asserts.true(env, built.ok, built.error)
    text = built.text
    header = built.files["Sources/T/_swiftpm_resources/T_resource_bundle_accessor.h"]
    source = built.files["Sources/T/_swiftpm_resources/T_resource_bundle_accessor.m"]
    asserts.true(env, "#define SWIFTPM_MODULE_BUNDLE T_SWIFTPM_MODULE_BUNDLE()" in header, header)
    asserts.true(env, "@\"Pkg_T.bundle\"" in source, source)
    asserts.false(env, "NSNull" in source, source)
    asserts.true(env, "objc_library(" in text, text)
    asserts.true(env, "\"-include\"" in text and "\"T_resource_bundle_accessor.h\"" in text, text)
    asserts.true(env, "data = [\":T_bundle\"]" in text, text)
    asserts.true(env, "bundle = \"Pkg_T.bundle\"" in text, text)

    # No include directory is the target's source root: a dependent would see its private headers.
    asserts.false(env, "\"Sources/T\"" in text, text)

    # The accessor header is private: it is a source, not a public header.
    asserts.false(env, "hdrs = [\n        'Sources/T/_swiftpm_resources/T_resource_bundle_accessor.h'" in text.replace("\"", "'"), text)
    return unittest.end(env)

_clang_build_test = unittest.make(_clang_build_impl)

def _embed_impl(ctx):
    env = unittest.begin(ctx)
    built = _build({"T": _target("swift", [{"path": "blob.bin", "rule": "embed_in_code"}])}, {"T": {"blob.bin": ["blob.bin"]}})
    asserts.true(env, built.ok, built.error)
    text = built.text

    # Only embedded: no bundle, no accessor, a generated source that the library compiles.
    asserts.false(env, "swiftpm_resource_bundle" in text or "data =" in text, text)
    asserts.equals(env, [], built.files.keys())
    asserts.true(env, "genrule(" in text and "\":T_embedded_resources.swift\"" in text, text)

    # The command is a shell command a genrule can run: it opens its group with a command, and every
    # `$` that is not Bazel's is doubled.
    cmd = text[text.index("cmd = ") + 6:text.index(",\n    tags", text.index("cmd = "))]
    asserts.false(env, "(;" in cmd, cmd)
    asserts.false(env, "( ;" in cmd, cmd)
    asserts.true(env, "s/,$$//" in cmd, cmd)
    bare = cmd.replace("$$", "").replace("$@", "").replace("$(location", "")
    asserts.false(env, "$" in bare, cmd)
    return unittest.end(env)

_embed_test = unittest.make(_embed_impl)

def _embed_clang_impl(ctx):
    env = unittest.begin(ctx)
    built = _build({"T": _target("clang", [{"path": "blob.bin", "rule": "embed_in_code"}])}, {"T": {"blob.bin": ["blob.bin"]}})
    asserts.true(env, built.ok, built.error)
    cmd = built.text[built.text.index("cmd = "):]
    asserts.false(env, "(;" in cmd[:cmd.index("tags")], cmd)
    asserts.true(env, "PackageResources_blob_bin[]" in cmd and "s/,$$//" in cmd, cmd)
    return unittest.end(env)

_embed_clang_test = unittest.make(_embed_clang_impl)

def _xcstrings_impl(ctx):
    env = unittest.begin(ctx)

    # Stock compiles a `.xcstrings` catalog under `process` to `<lang>.lproj/*.strings`; this build
    # does not, so the target is refused by name. `copy` keeps the file as it is.
    listing = {"Localizable.xcstrings": ["Localizable.xcstrings"]}
    refused = _plan([{"path": "Localizable.xcstrings", "rule": "process"}], listing)
    asserts.false(env, refused.ok)
    asserts.true(env, "Localizable.xcstrings" in refused.error and "process" in refused.error, refused.error)
    asserts.true(env, _plan([{"path": "Localizable.xcstrings", "rule": "copy"}], listing).ok)
    inside = _plan([{"path": "R", "rule": "process"}], {"R": ["R/Localizable.xcstrings"]})
    asserts.false(env, inside.ok)
    return unittest.end(env)

_xcstrings_test = unittest.make(_xcstrings_impl)

def _localization_impl(ctx):
    env = unittest.begin(ctx)

    # `.process(_, localization:)`: the pin resolves it per file; a file outside an lproj goes in one.
    plan = _plan(
        [{"path": "Intro.txt", "rule": "process", "localization": "Base"}, {"path": "de.lproj/L.strings", "rule": "process", "localization": "de"}, {"path": "Plain.txt", "rule": "process"}],
        {"Intro.txt": ["Intro.txt"], "de.lproj/L.strings": ["de.lproj/L.strings"], "Plain.txt": ["Plain.txt"]},
    )
    asserts.true(env, plan.ok, plan.error)
    asserts.equals(env, {"Sources/T/Intro.txt": "Base.lproj/Intro.txt", "Sources/T/de.lproj/L.strings": "de.lproj/L.strings", "Sources/T/Plain.txt": "Plain.txt"}, _dests(plan))
    return unittest.end(env)

_localization_test = unittest.make(_localization_impl)

def _none_impl(ctx):
    env = unittest.begin(ctx)

    # A package without resources gets no bundle, no accessor and no extra rule.
    for kind in ["swift", "clang"]:
        built = _build({"T": _target(kind, [])}, {})
        asserts.true(env, built.ok, built.error)
        for part in ["swiftpm_resource_bundle", "apple_bundle_import", "data =", "genrule", "accessor", "-include"]:
            asserts.false(env, part in built.text, "%r is in\n%s" % (part, built.text))
        asserts.false(env, [f for f in built.files.keys() if "accessor" in f], built.files.keys())
    return unittest.end(env)

_none_test = unittest.make(_none_impl)

def _separate_actions_impl(ctx):
    env = unittest.begin(ctx)
    for kind, lib in [("swift", "swift_library("), ("clang", "objc_library(")]:
        text = _build({"T": _target(kind, _RES)}, {"T": _LISTING}).text
        library = text[text.index(lib):text.index(")\n", text.index(lib)) + 1]
        bundle = text[text.index("swiftpm_resource_bundle(\n"):text.index("apple_bundle_import(")]

        # A resource file is no input of the library's compile actions, and a source is no input of the bundle.
        for path in ["Resources/data.json", "Static/a.txt", "PrivacyInfo.xcprivacy"]:
            asserts.false(env, path in library, "%s is in\n%s" % (path, library))
            asserts.true(env, path in bundle, "%s is not in\n%s" % (path, bundle))
        for source in ["T.swift", "T.c", "T.h"]:
            asserts.false(env, "Sources/T/" + source in bundle, bundle)
    return unittest.end(env)

_separate_actions_test = unittest.make(_separate_actions_impl)

def swiftpm_resources_test_suite(name):
    unittest.suite(
        name,
        partial.make(_name_and_files_test, size = "small"),
        partial.make(_info_test, size = "small"),
        partial.make(_refusals_test, size = "small"),
        partial.make(_swift_build_test, size = "small"),
        partial.make(_clang_build_test, size = "small"),
        partial.make(_embed_test, size = "small"),
        partial.make(_embed_clang_test, size = "small"),
        partial.make(_xcstrings_test, size = "small"),
        partial.make(_localization_test, size = "small"),
        partial.make(_none_test, size = "small"),
        partial.make(_separate_actions_test, size = "small"),
    )
