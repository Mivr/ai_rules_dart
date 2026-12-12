"""Tests of the SwiftPM model's schema, the split rule and the one-SDK-through-both-models check."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private/swiftpm_model:overlap.bzl", "find_overlaps", "source_key")
load("//flutter/private/swiftpm_model:split.bzl", "CHECKED_LINES", "check_split", "pinned_flutter_versions", "plugin_model", "stock_uses_cocoapods")
load("//flutter/private/swiftpm_model:validate.bzl", "validate_model")
load(":firebase_core_model.bzl", "FIREBASE_CORE_MODEL_JSON")

_FILE = "//:swiftpm_model.json"

def _firebase():
    return json.decode(FIREBASE_CORE_MODEL_JSON)

def _only(env, problems):
    """Asserts there is one problem and returns it."""
    asserts.equals(env, 1, len(problems), "problems: %s" % problems)
    return problems[0] if problems else ""

def _has(env, text, *parts):
    for part in parts:
        asserts.true(env, part in text, "%r is not in %r" % (part, text))

# ---------------------------------------------------------------------------------------------
# Schema

def _fixture_valid_impl(ctx):
    env = unittest.begin(ctx)
    model = _firebase()
    asserts.equals(env, [], validate_model(model, _FILE))
    asserts.equals(env, ["firebase-ios-sdk", "googleutilities", "promises"], sorted(model["packages"].keys()))
    asserts.true(env, "FirebaseCoreInternal" in model["packages"]["firebase-ios-sdk"]["targets"])
    return unittest.end(env)

_fixture_valid_test = unittest.make(_fixture_valid_impl)

def _unknown_schema_impl(ctx):
    env = unittest.begin(ctx)
    model = _firebase() | {"schema": 2}
    _has(env, _only(env, validate_model(model, _FILE)), _FILE, "schema", "unknown schema version 2", "bazel run //:swiftpm_pin")
    missing = {k: v for k, v in _firebase().items() if k != "schema"}
    _has(env, _only(env, validate_model(missing, _FILE)), _FILE, "schema", "missing field", "bazel run //:swiftpm_pin")
    return unittest.end(env)

_unknown_schema_test = unittest.make(_unknown_schema_impl)

def _absolute_path_impl(ctx):
    env = unittest.begin(ctx)
    model = _firebase()
    model["packages"]["firebase-ios-sdk"]["targets"]["FirebaseCore"]["path"] = "/Users/me/checkouts/FirebaseCore"
    problem = _only(env, validate_model(model, _FILE))
    _has(env, problem, _FILE, "packages.firebase-ios-sdk.targets.FirebaseCore.path", "absolute path", "bazel run //:swiftpm_pin")

    # In a list, and as a key.
    model = _firebase()
    model["packages"]["promises"]["targets"]["FBLPromises"]["sources"].append("/abs.m")
    model["inputs"]["manifests"]["/abs/Package.swift"] = "sha256:0"
    problems = validate_model(model, _FILE)
    asserts.equals(env, 2, len(problems), "problems: %s" % problems)
    _has(env, "\n".join(problems), "sources[", "/abs/Package.swift")
    return unittest.end(env)

_absolute_path_test = unittest.make(_absolute_path_impl)

def _unknown_kind_impl(ctx):
    env = unittest.begin(ctx)
    model = _firebase()
    model["packages"]["promises"]["targets"]["FBLPromises"]["kind"] = "rust"
    _has(env, _only(env, validate_model(model, _FILE)), _FILE, "packages.promises.targets.FBLPromises.kind", "unknown target kind \"rust\"", "clang, swift, binary", "bazel run //:swiftpm_pin")
    return unittest.end(env)

_unknown_kind_test = unittest.make(_unknown_kind_impl)

def _missing_field_impl(ctx):
    env = unittest.begin(ctx)
    model = _firebase()
    model["packages"]["promises"]["targets"]["FBLPromises"].pop("sources")
    _has(env, _only(env, validate_model(model, _FILE)), _FILE, "packages.promises.targets.FBLPromises.sources", "missing field", "bazel run //:swiftpm_pin")

    model = _firebase()
    model["packages"]["promises"]["source"].pop("sha256")
    _has(env, _only(env, validate_model(model, _FILE)), "packages.promises.source.sha256", "missing field")

    model = _firebase()
    model.pop("sdk_aliases")
    _has(env, _only(env, validate_model(model, _FILE)), "sdk_aliases", "missing field")

    # A binary target needs its url and checksum.
    model = _firebase()
    model["packages"]["promises"]["targets"]["Bin"] = {"kind": "binary", "url": "https://x/y.zip"}
    _has(env, _only(env, validate_model(model, _FILE)), "targets.Bin.checksum", "missing field")
    return unittest.end(env)

_missing_field_test = unittest.make(_missing_field_impl)

def _references_impl(ctx):
    env = unittest.begin(ctx)
    model = _firebase()
    model["packages"]["firebase-ios-sdk"]["targets"]["FirebaseCore"]["deps"].append({"target": "Nope"})
    model["packages"]["firebase-ios-sdk"]["targets"]["FirebaseCore"]["deps"].append({"product": "GULEnvironment", "package": "nobody"})
    model["plugins"]["firebase_core"]["products"].append({"package": "promises", "name": "Missing"})
    problems = validate_model(model, _FILE)
    asserts.equals(env, 3, len(problems), "problems: %s" % problems)
    return unittest.end(env)

_references_test = unittest.make(_references_impl)

# ---------------------------------------------------------------------------------------------
# One SDK through both models

def _apple(pods):
    return {"pods": pods, "pub_packages": {}, "schema": 1}

def _pod_git(url):
    return {"source": {"git": url, "sha256": "f" * 64}}

def _overlap_git_impl(ctx):
    env = unittest.begin(ctx)
    swiftpm = _firebase()
    apple = _apple({"GoogleUtilities": _pod_git("https://github.com/Google/GoogleUtilities.git/")})
    swiftpm["packages"]["googleutilities"]["source"]["url"] = "https://github.com/google/GoogleUtilities"
    result = find_overlaps(swiftpm, apple, "//:swiftpm_model.json", "//:apple_model.json")
    problem = _only(env, result.errors)
    _has(env, problem, "pod `GoogleUtilities`", "//:apple_model.json", "package `googleutilities`", "//:swiftpm_model.json", "github.com/google/googleutilities", "bazel run //:apple_pin", "bazel run //:swiftpm_pin")
    return unittest.end(env)

_overlap_git_test = unittest.make(_overlap_git_impl)

def _overlap_alias_impl(ctx):
    env = unittest.begin(ctx)
    swiftpm = _firebase()
    swiftpm["sdk_aliases"] = {"promises": ["PromisesObjC"]}
    apple = _apple({"PromisesObjC": {"source": {"http": "https://example.com/promises.zip", "sha256": "f" * 64}}})
    result = find_overlaps(swiftpm, apple, "//:swiftpm_model.json", "//:apple_model.json")
    problem = _only(env, result.errors)
    _has(env, problem, "pod `PromisesObjC`", "//:apple_model.json", "package `promises`", "//:swiftpm_model.json", "sdk_aliases", "bazel run //:swiftpm_pin")
    asserts.equals(env, [], result.unchecked)
    return unittest.end(env)

_overlap_alias_test = unittest.make(_overlap_alias_impl)

def _overlap_unchecked_impl(ctx):
    env = unittest.begin(ctx)
    swiftpm = _firebase()
    swiftpm["overlap_unchecked"] = ["PromisesObjC"]
    apple = _apple({"PromisesObjC": {"source": {"http": "https://example.com/promises.zip", "sha256": "f" * 64}}})
    result = find_overlaps(swiftpm, apple)
    asserts.equals(env, [], result.errors)
    asserts.equals(env, ["PromisesObjC"], result.unchecked)
    asserts.equals(env, [], validate_model(swiftpm, _FILE))
    return unittest.end(env)

_overlap_unchecked_test = unittest.make(_overlap_unchecked_impl)

def _overlap_clean_impl(ctx):
    env = unittest.begin(ctx)
    apple = _apple({
        "AFNetworking": _pod_git("https://github.com/AFNetworking/AFNetworking.git"),
        "Flutter": {"source": {"path": "app:ios/Flutter"}},
        "local": {"source": {"path": "app:plugins/local/ios"}},
    })
    result = find_overlaps(_firebase(), apple)
    asserts.equals(env, [], result.errors)
    asserts.equals(env, [], result.unchecked)
    return unittest.end(env)

_overlap_clean_test = unittest.make(_overlap_clean_impl)

def _source_key_impl(ctx):
    env = unittest.begin(ctx)
    for url in [
        "https://GitHub.com/Firebase/firebase-ios-sdk.git",
        "http://github.com/firebase/firebase-ios-sdk/",
        "git@github.com:firebase/firebase-ios-sdk.git",
        "ssh://git@github.com/firebase/firebase-ios-sdk",
        "git://github.com/firebase/firebase-ios-sdk.git/",
    ]:
        asserts.equals(env, "github.com/firebase/firebase-ios-sdk", source_key(url), url)
    asserts.equals(env, None, source_key("https://example.com"))
    asserts.equals(env, None, source_key(None))
    return unittest.end(env)

_source_key_test = unittest.make(_source_key_impl)

# ---------------------------------------------------------------------------------------------
# The split, against each pinned Flutter line

def _split_impl(ctx):
    env = unittest.begin(ctx)
    versions = pinned_flutter_versions()
    asserts.true(env, len(versions) >= 3, "the pinned lines: %s" % versions)

    # Every pinned version has been read against its tag.
    asserts.equals(env, sorted(CHECKED_LINES.keys()), versions)
    for version in versions:
        both = plugin_model(version, True, True)
        asserts.equals(env, "swiftpm", both, version)
        asserts.equals(env, "swiftpm", plugin_model(version, True, False), version)
        asserts.equals(env, "pods", plugin_model(version, False, True), version)
        asserts.equals(env, None, plugin_model(version, False, False), version)

        plugins = {
            "firebase_core": struct(package_swift = True, podspec = True),
            "image_picker_ios": struct(package_swift = True, podspec = False),
            "google_maps_flutter_ios": struct(package_swift = False, podspec = True),
        }

        # One pods-only plugin: stock runs CocoaPods (swiftPackageCount < totalCount).
        asserts.true(env, stock_uses_cocoapods(version, plugins), version)
        asserts.false(env, stock_uses_cocoapods(version, {k: v for k, v in plugins.items() if k != "google_maps_flutter_ios"}), version)

        swiftpm = _firebase()
        swiftpm["plugins"]["image_picker_ios"] = {"products": []}
        apple = {"pods": {}, "pub_packages": {"google_maps_flutter_ios": {}}}
        asserts.equals(env, [], check_split(version, plugins, swiftpm, apple), version)

        # Wrong model, both ways.
        wrong_pods = check_split(version, plugins, swiftpm, {"pub_packages": {"google_maps_flutter_ios": {}, "firebase_core": {}}}, "//:swiftpm_model.json", "//:apple_model.json")
        _has(env, _only(env, wrong_pods), "plugin `firebase_core`", "//:apple_model.json", "belongs in //:swiftpm_model.json", "bazel run //:swiftpm_pin")
        swiftpm["plugins"]["google_maps_flutter_ios"] = {"products": []}
        wrong_swift = check_split(version, plugins, swiftpm, apple, "//:swiftpm_model.json", "//:apple_model.json")
        _has(env, _only(env, wrong_swift), "plugin `google_maps_flutter_ios`", "//:swiftpm_model.json", "belongs in //:apple_model.json", "bazel run //:apple_pin")
    return unittest.end(env)

_split_test = unittest.make(_split_impl)

# ---------------------------------------------------------------------------------------------
# Performance

def _big_model(packages, targets_per_package):
    model = _firebase()
    template = model["packages"]["firebase-ios-sdk"]["targets"]["FirebaseCoreInternal"]
    model["packages"] = {}
    for p in range(packages):
        targets = {}
        for t in range(targets_per_package):
            target = dict(template)
            target["deps"] = [{"target": "t%d" % (t - 1)}] if t else []
            target["sources"] = ["s%d.m" % i for i in range(5)]
            targets["t%d" % t] = target
        model["packages"]["p%d" % p] = {
            "name": "P%d" % p,
            "source": {"url": "https://github.com/x/p%d" % p, "version": "1.0.0", "revision": "0" * 40, "archive": "https://github.com/x/p%d/archive/0.tar.gz" % p, "sha256": "0" * 64},
            "traits": [],
            "targets": targets,
            "products": {"p%d" % p: ["t0"]},
        }
    model["plugins"] = {"plugin": {"products": [{"package": "p0", "name": "p0"}]}}
    return model

def _performance_impl(ctx):
    env = unittest.begin(ctx)

    # 300 packages with 3000 targets, in a `small` test (its default timeout is 60 s). A scan of
    # all packages for each dependency would be 3000 * 300 steps more, and is what this guards.
    model = _big_model(300, 10)
    count = 0
    for package in model["packages"].values():
        count += len(package["targets"])
    asserts.equals(env, 3000, count)
    asserts.equals(env, [], validate_model(model, _FILE))
    apple = _apple({"pod%d" % i: _pod_git("https://github.com/y/pod%d.git" % i) for i in range(300)})
    result = find_overlaps(model, apple)
    asserts.equals(env, [], result.errors)
    return unittest.end(env)

_performance_test = unittest.make(_performance_impl)

def swiftpm_model_test_suite(name):
    """Declares the suite: one `small` test target per test.

    Args:
        name: The suite's name.
    """
    unittest.suite(
        name,
        *[partial.make(test, size = "small") for test in [
            _fixture_valid_test,
            _unknown_schema_test,
            _absolute_path_test,
            _unknown_kind_test,
            _missing_field_test,
            _references_test,
            _overlap_git_test,
            _overlap_alias_test,
            _overlap_unchecked_test,
            _overlap_clean_test,
            _source_key_test,
            _split_test,
            _performance_test,
        ]]
    )
