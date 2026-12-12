"""Tests of SwiftPM binary targets: repositories, source-free packages, linkage and the BUILD texts."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:flutter_pub_apple_swiftpm.bzl", "swiftpm_model_package_build", "swiftpm_model_reached_packages")
load(
    "//flutter/private:swiftpm_binary.bzl",
    "HEADER_BYTES",
    "swiftpm_binary_build",
    "swiftpm_binary_linkage",
    "swiftpm_binary_mismatch_message",
    "swiftpm_binary_parse_od",
    "swiftpm_binary_pick_xcframework",
    "swiftpm_binary_repo_name",
    "swiftpm_binary_repos",
    "swiftpm_binary_source_unused",
)
load("//flutter/private/swiftpm_model:validate.bzl", "validate_model")

_SUM_A = "a" * 64
_SUM_B = "b" * 64

def _swift():
    return {"c99name": "S", "deps": [], "kind": "swift", "path": "Sources/S", "resources": [], "settings": [], "sources": ["S.swift"]}

def _binary(checksum):
    return {"kind": "binary", "url": "https://example.com/%s.zip" % checksum[:2], "checksum": checksum}

def _model(products = None):
    """A package with seven binary targets, as `sentry-cocoa` has, of which a plugin reaches one."""
    targets = {"Source": _swift()}
    for i in range(7):
        targets["Bin%d" % i] = _binary(("%x" % i) * 64)
    return {
        "inputs": {"Package.resolved": "sha256:0", "host_inputs": {"env": [], "files": {}}, "manifests": {}},
        "overlap_unchecked": [],
        "packages": {"sentry-cocoa": {
            "name": "Sentry",
            "products": {"Sentry": ["Bin2"], "Both": ["Bin2", "Bin3"], "Mixed": ["Bin2", "Source"], "Src": ["Source"]},
            "source": {"archive": "https://example.com/s.tar.gz", "revision": "r", "sha256": _SUM_B, "url": "https://example.com/s", "version": "1"},
            "targets": targets,
            "traits": [],
        }},
        "plugins": {"sentry_flutter": {"products": [{"package": "sentry-cocoa", "name": products or "Sentry"}]}},
        "roots": {},
        "schema": 1,
        "sdk_aliases": {},
        "toolchain": {"manifest_choice": {}, "swift": "6.4.2"},
    }

def _repos_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, [], validate_model(_model(), "//:m.json"))
    model = _model()
    reached = swiftpm_model_reached_packages(model)

    # Of seven binary targets only the reached one has a repository (so only it is downloaded).
    repos = swiftpm_binary_repos(model, reached)
    asserts.equals(env, {"sentry-cocoa": {"Bin2": "swift_binary_sentry-cocoa_Bin2_" + "2" * 64}}, repos)
    asserts.equals(env, "swift_binary_p_A_B_" + _SUM_A, swiftpm_binary_repo_name("p", "A B", _SUM_A))
    return unittest.end(env)

_repos_test = unittest.make(_repos_impl)

def _source_unused_impl(ctx):
    env = unittest.begin(ctx)
    package = _model()["packages"]["sentry-cocoa"]
    asserts.true(env, swiftpm_binary_source_unused(package, ["Bin2"]))
    asserts.true(env, swiftpm_binary_source_unused(package, ["Bin2", "Bin3"]))
    asserts.false(env, swiftpm_binary_source_unused(package, ["Bin2", "Source"]))
    asserts.false(env, swiftpm_binary_source_unused(package, []))
    return unittest.end(env)

_source_unused_test = unittest.make(_source_unused_impl)

def _source_free_build_impl(ctx):
    env = unittest.begin(ctx)
    model = _model("Both")
    package = model["packages"]["sentry-cocoa"]
    reached = swiftpm_model_reached_packages(model)["sentry-cocoa"]
    repos = swiftpm_binary_repos(model, {"sentry-cocoa": reached})["sentry-cocoa"]
    built = swiftpm_model_package_build("sentry-cocoa", package, {}, {}, binary_repos = repos, reached_targets = reached, source_unused = True)
    asserts.true(env, built.ok, built.error)
    text = built.text
    asserts.true(env, "actual = \"@swift_binary_sentry-cocoa_Bin2_" + "2" * 64 + "//:Bin2\"" in text, text)
    asserts.true(env, "name = \"Bin3_lib\"" in text and "name = \"Both\"" in text and "name = \"Sentry\"" in text, text)

    # Nothing of the source package: no source target, no product that needs one, no unreached binary target.
    for absent in ["Source_lib", "name = \"Mixed\"", "name = \"Src\"", "Bin4", "swiftpm_unsupported"]:
        asserts.false(env, absent in text, "%r is in\n%s" % (absent, text))
    asserts.equals(env, {}, built.files)
    return unittest.end(env)

_source_free_build_test = unittest.make(_source_free_build_impl)

def _mixed_build_impl(ctx):
    env = unittest.begin(ctx)
    model = _model("Mixed")
    package = model["packages"]["sentry-cocoa"]
    reached = swiftpm_model_reached_packages(model)
    repos = swiftpm_binary_repos(model, reached)["sentry-cocoa"]
    built = swiftpm_model_package_build("sentry-cocoa", package, {}, {}, binary_repos = repos, reached_targets = reached["sentry-cocoa"])
    asserts.true(env, built.ok, built.error)

    # A package that also reaches source keeps its source targets, and the binary target is an alias.
    asserts.true(env, "name = \"Source_lib\"" in built.text, built.text)
    asserts.true(env, "name = \"Bin2_lib\"" in built.text and "//:Bin2\"" in built.text, built.text)

    # The six binary targets nothing reaches fail only if analysed.
    asserts.equals(env, 6, built.text.count("swiftpm_unsupported(\n"), built.text)
    return unittest.end(env)

_mixed_build_test = unittest.make(_mixed_build_impl)

def _bytes(prefix, size = HEADER_BYTES):
    return prefix + [0] * (size - len(prefix))

def _linkage_impl(ctx):
    env = unittest.begin(ctx)
    never = lambda offset: fail("no read expected")
    static = swiftpm_binary_linkage(_bytes([0x21, 0x3c, 0x61, 0x72, 0x63, 0x68, 0x3e, 0x0a]), never)
    asserts.equals(env, "static", static.linkage)
    dylib = swiftpm_binary_linkage(_bytes([0xcf, 0xfa, 0xed, 0xfe, 0, 0, 0, 0, 0, 0, 0, 0, 6, 0, 0, 0]), never)
    asserts.equals(env, "dynamic", dylib.linkage)
    obj = swiftpm_binary_linkage(_bytes([0xcf, 0xfa, 0xed, 0xfe, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0]), never)
    asserts.equals(env, "static", obj.linkage)
    exe = swiftpm_binary_linkage(_bytes([0xcf, 0xfa, 0xed, 0xfe, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0]), never)
    asserts.true(env, "type 2" in exe.error, exe.error)
    text = swiftpm_binary_linkage(_bytes([0x23, 0x21]), never)
    asserts.true(env, text.error != "", "a short file is an error")

    # A universal binary: the first architecture starts at offset 0x1000 (big endian), where a dylib or an archive is.
    fat = _bytes([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 2, 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0x10, 0])
    in_fat = swiftpm_binary_linkage(fat, lambda offset: _bytes([0xcf, 0xfa, 0xed, 0xfe, 0, 0, 0, 0, 0, 0, 0, 0, 6, 0, 0, 0]) if offset == 0x1000 else [])
    asserts.equals(env, "dynamic", in_fat.linkage)
    fat_static = swiftpm_binary_linkage(fat, lambda offset: _bytes([0x21, 0x3c, 0x61, 0x72, 0x63, 0x68, 0x3e, 0x0a]) if offset == 0x1000 else [])
    asserts.equals(env, "static", fat_static.linkage)
    asserts.equals(env, [0xca, 0xfe, 0x0a], swiftpm_binary_parse_od(" ca fe 0a\n"))
    return unittest.end(env)

_linkage_test = unittest.make(_linkage_impl)

def _pick_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "A.xcframework", swiftpm_binary_pick_xcframework(["A.xcframework"], "Other").path)
    asserts.equals(env, "d/B.xcframework", swiftpm_binary_pick_xcframework(["A.xcframework", "d/B.xcframework"], "B").path)
    asserts.true(env, "none is named C.xcframework" in swiftpm_binary_pick_xcframework(["A.xcframework", "B.xcframework"], "C").error)
    asserts.true(env, "no .xcframework" in swiftpm_binary_pick_xcframework([], "C").error)
    return unittest.end(env)

_pick_test = unittest.make(_pick_impl)

def _build_impl(ctx):
    env = unittest.begin(ctx)
    text = swiftpm_binary_build("sentry-cocoa", "Sentry", "Sentry.xcframework", "dynamic")
    for part in ["name = 'Sentry.xcframework'", "glob(['Sentry.xcframework/**'])", "framework = ':Sentry.xcframework'", "linkage = 'dynamic'", "name = 'Sentry'", "flutter_apple_xcframework_import("]:
        asserts.true(env, part in text.replace("\"", "'"), "%r is not in\n%s" % (part, text))
    message = swiftpm_binary_mismatch_message("sentry-cocoa", "Sentry", "https://x/Sentry.zip", _SUM_A, "Checksum was x but wanted y")
    for part in ["\"sentry-cocoa\"", "\"Sentry\"", "https://x/Sentry.zip", _SUM_A]:
        asserts.true(env, part in message, message)
    return unittest.end(env)

_build_test = unittest.make(_build_impl)

def _both_impl(ctx):
    env = unittest.begin(ctx)
    model = _model("Mixed")
    package = model["packages"]["sentry-cocoa"]
    package["targets"]["Source"]["resources"] = [{"path": "Res", "rule": "process"}]
    reached = swiftpm_model_reached_packages(model)
    repos = swiftpm_binary_repos(model, reached)["sentry-cocoa"]
    listing = {"Source": {"Res": ["Res/a.json"]}}
    built = swiftpm_model_package_build("sentry-cocoa", package, {}, {}, listing, repos, reached["sentry-cocoa"])
    asserts.true(env, built.ok, built.error)

    # Resources of the source target and the binary alias are both there.
    asserts.true(env, "name = \"Bin2_lib\"" in built.text, built.text)
    asserts.true(env, ".bundle" in built.text, built.text)
    return unittest.end(env)

_both_test = unittest.make(_both_impl)

def _only_reached_binary_impl(ctx):
    env = unittest.begin(ctx)

    # `sentry_flutter`: one binary target and one source target, both reached, none unreached
    # (the pin leaves unreached targets out). The alias of the binary target must still be written.
    model = _model("Mixed")
    package = model["packages"]["sentry-cocoa"]
    package["targets"] = {"Source": package["targets"]["Source"], "Bin2": package["targets"]["Bin2"]}
    package["products"] = {"Mixed": ["Bin2", "Source"]}
    reached = swiftpm_model_reached_packages(model)
    repos = swiftpm_binary_repos(model, reached)["sentry-cocoa"]
    built = swiftpm_model_package_build("sentry-cocoa", package, {}, {}, binary_repos = repos, reached_targets = reached["sentry-cocoa"])
    asserts.true(env, built.ok, built.error)
    asserts.true(env, "name = \"Bin2_lib\"" in built.text, built.text)
    asserts.false(env, "swiftpm_unsupported" in built.text, built.text)
    return unittest.end(env)

_only_reached_binary_test = unittest.make(_only_reached_binary_impl)

def swiftpm_binary_test_suite(name):
    unittest.suite(
        name,
        partial.make(_repos_test, size = "small"),
        partial.make(_source_unused_test, size = "small"),
        partial.make(_source_free_build_test, size = "small"),
        partial.make(_mixed_build_test, size = "small"),
        partial.make(_linkage_test, size = "small"),
        partial.make(_pick_test, size = "small"),
        partial.make(_build_test, size = "small"),
        partial.make(_both_test, size = "small"),
        partial.make(_only_reached_binary_test, size = "small"),
    )
