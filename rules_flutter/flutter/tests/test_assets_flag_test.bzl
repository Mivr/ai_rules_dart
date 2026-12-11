"""Analysis tests for `flutter_test_assets` and `//flutter:test_assets`."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//flutter:defs.bzl", "flutter_test", "flutter_test_assets")
load("//flutter/private:common.bzl", "HOST_COMPATIBLE")

visibility(["//flutter/tests/..."])

_PACKAGE = "inputs_fixture"
_MAIN = "lib/language_version_main.dart"
_DEPS = ["//flutter/tests/flutter_test_analyze_fixture/fake_test_api"]
_SHARED = str(Label("//flutter/tests:_shared_test_assets"))
_FLAG = str(Label("//flutter:test_assets"))

def _bundles(env):
    return [a for a in analysistest.target_actions(env) if a.mnemonic == "FlutterAssets"]

def _tree_basenames(env):
    return [f.basename for f in analysistest.target_under_test(env)[OutputGroupInfo].test_assets.to_list()]

def _shared_tree_test_impl(ctx):
    """With the flag set, a pubspec-less test bundles nothing and runs with the shared tree."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    asserts.equals(env, [], [a.mnemonic for a in _bundles(env)])
    asserts.equals(env, ["_shared_test_assets_flutter_assets"], _tree_basenames(env))
    tree = target[OutputGroupInfo].test_assets.to_list()[0]
    asserts.true(env, target[RunEnvironmentInfo].environment["FLUTTER_TEST_ASSETS"].endswith("/" + tree.basename))
    asserts.true(env, tree in target[DefaultInfo].default_runfiles.files.to_list())
    return analysistest.end(env)

def _own_tree_test_impl(ctx):
    """With the flag set, a test whose pubspec names an asset bundles its own tree."""
    env = analysistest.begin(ctx)
    bundles = _bundles(env)
    asserts.equals(env, 1, len(bundles))
    if bundles:
        asserts.true(env, any([f.basename == "asset.txt" for f in bundles[0].inputs.to_list()]))
        asserts.equals(env, ["_own_assets_test_flutter_assets"], [f.basename for f in bundles[0].outputs.to_list()])
    return analysistest.end(env)

def _default_test_impl(ctx):
    """Without the flag, a pubspec-less test bundles its own tree."""
    env = analysistest.begin(ctx)
    asserts.equals(env, 1, len(_bundles(env)))
    asserts.equals(env, ["_default_assets_test_flutter_assets"], _tree_basenames(env))
    return analysistest.end(env)

def _shared_rule_test_impl(ctx):
    """`flutter_test_assets` registers one bundle and provides its tree."""
    env = analysistest.begin(ctx)
    asserts.equals(env, 1, len(_bundles(env)))
    asserts.equals(
        env,
        ["_shared_test_assets_flutter_assets"],
        [f.basename for f in analysistest.target_under_test(env)[DefaultInfo].files.to_list()],
    )
    return analysistest.end(env)

_shared_tree_test = analysistest.make(_shared_tree_test_impl, config_settings = {_FLAG: _SHARED})
_own_tree_test = analysistest.make(_own_tree_test_impl, config_settings = {_FLAG: _SHARED})
_default_test = analysistest.make(_default_test_impl)
_shared_rule_test = analysistest.make(_shared_rule_test_impl)

def test_assets_flag_test_suite(name):
    """Fixtures and tests for the shared test assets.

    Args:
        name: The test suite name.
    """
    flutter_test_assets(name = "_shared_test_assets", tags = ["manual"], testonly = True)
    for fixture, extra in {
        "_shared_assets_test": {},
        "_own_assets_test": {
            "pubspec": "test_assets_fixture/pubspec.yaml",
            "pubspec_srcs": ["test_assets_fixture/asset.txt"],
        },
        "_default_assets_test": {},
    }.items():
        flutter_test(
            name = fixture,
            package_name = _PACKAGE,
            main = _MAIN,
            tags = ["manual"],
            deps = _DEPS,
            **extra
        )
    for suffix, rule, target in [
        ("shared_tree", _shared_tree_test, ":_shared_assets_test"),
        ("own_tree", _own_tree_test, ":_own_assets_test"),
        ("default", _default_test, ":_default_assets_test"),
        ("shared_rule", _shared_rule_test, ":_shared_test_assets"),
    ]:
        rule(name = name + "_" + suffix, target_under_test = target, target_compatible_with = HOST_COMPATIBLE)
    native.test_suite(name = name, tests = [":%s_%s" % (name, s) for s in ["shared_tree", "own_tree", "default", "shared_rule"]])
