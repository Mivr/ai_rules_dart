"""Unit tests for what the extension makes of a pin: the sources' repositories and the hub."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//flutter/private/apple_model:extension.bzl", "plan_pin", "stale_plugins")

visibility(["//flutter/private/apple_model/..."])

def _pod(source, dependencies = [], linkage = "dynamic", should_build = True, sources = ["a.m"], pod_flags = {}, user_flags = {}):
    return {
        "build": {"linkage": linkage, "module_name": "M", "should_build": should_build, "swift_version": None},
        "checksum": "0123",
        "compiler_flags_by_file": {},
        "dependencies": dependencies,
        "features": {"on_demand_resources": None, "prepare_command": None, "script_phases": [], "test_specs": []},
        "flags": {"pod": pod_flags, "target": {}, "user": user_flags},
        "frameworks": [],
        "headers": {"all": [], "mapped": {}, "private": [], "project": [], "public": {}},
        "libraries": [],
        "non_arc_sources": [],
        "resource_bundles": {"M_Privacy": {"files": ["PrivacyInfo.xcprivacy"], "settings": {"*": {"SKIP_INSTALL": "YES"}}}},
        "resources": [],
        "source": source,
        "sources": sources,
        "vendored": {"dynamic_frameworks": [], "dynamic_libraries": [], "static_frameworks": [], "static_libraries": [], "xcframeworks": []},
        "version": "1.0.0",
        "weak_frameworks": [],
        "xcconfig": {"*": {"A": "B"}},
    }

def _archive(name, owner = "x", sha256 = "f" * 64):
    return {"archive": "https://github.com/%s/%s/archive/abc.tar.gz" % (owner, name), "commit": "abc", "git": "https://github.com/%s/%s.git" % (owner, name), "sha256": sha256, "strip_prefix": name + "-abc", "tag": "1.0.0"}

def _model(runner_pods):
    return {
        "aggregate_targets": {
            "Pods-Runner": {"platform": {"deployment_target": "15.0", "name": "ios"}, "pods": runner_pods, "user_targets": ["Runner"]},
            "Pods-RunnerTests": {"platform": {"deployment_target": "15.0", "name": "ios"}, "pods": {"*": []}, "user_targets": ["RunnerTests"]},
        },
        "pods": {
            "Flutter": _pod({"path": "app:ios/Flutter"}, should_build = None, sources = []),
            "LibA": _pod(_archive("liba"), dependencies = ["LibB"], pod_flags = {"HEADER_SEARCH_PATHS": ["${PODS_ROOT}/Named/inc"]}),
            "LibB": _pod(_archive("libb"), user_flags = {"GCC_PREPROCESSOR_DEFINITIONS": ["B=1"]}),
            "Lonely": _pod(_archive("lonely")),
            "Named": _pod({"flatten": True, "http": "https://dl.example.com/named.tar.gz", "sha256": "e" * 64, "size": 1, "type": "tgz"}, should_build = None, sources = []),
            "my_plugin": _pod({"path": "pub:hosted/pub.dev/my_plugin-1.2.3/ios"}, dependencies = ["Flutter", "LibA"], linkage = "static"),
        },
        "pods_project": {"build_settings": {
            "*": {"CLANG_ENABLE_MODULES": "YES", "GCC_C_LANGUAGE_STANDARD": "gnu11"},
            "Debug": {"GCC_PREPROCESSOR_DEFINITIONS": ["POD_CONFIGURATION_DEBUG=1"], "ONLY_ACTIVE_ARCH": "YES"},
        }},
        "pub_packages": {
            "my_plugin": {"archive": "https://pub.dev/api/archives/my_plugin-1.2.3.tar.gz", "dir": "pub:hosted/pub.dev/my_plugin-1.2.3", "sha256": "d" * 64, "source": "hosted", "version": "1.2.3"},
            "no_pod_plugin": {"archive": "https://pub.dev/api/archives/no_pod_plugin-1.0.0.tar.gz", "dir": "pub:hosted/pub.dev/no_pod_plugin-1.0.0", "sha256": "c" * 64, "source": "hosted", "version": "1.0.0"},
        },
        "schema": 1,
    }

_ALL = ["Flutter", "LibA", "LibB", "Lonely", "Named", "my_plugin"]

def _sources_test_impl(ctx):
    env = unittest.begin(ctx)
    plan = plan_pin("pin", "//:apple_model.json", _model({"*": _ALL}))
    asserts.equals(env, [
        "pin__dl_example_com_named",
        "pin__github_com_x_liba_archive_abc",
        "pin__github_com_x_libb_archive_abc",
        "pin__github_com_x_lonely_archive_abc",
        "pin__pub_my_plugin",
    ], sorted(plan.sources))

    # A hosted plugin is fetched as pub fetches it; its pod's root is the path below the package.
    plugin = plan.sources["pin__pub_my_plugin"]
    asserts.equals(env, {"kind": "http", "sha256": "d" * 64, "type": "tar.gz", "url": "https://pub.dev/api/archives/my_plugin-1.2.3.tar.gz"}, plugin.fetch)
    asserts.equals(env, "r/ios", plugin.spec["deps"]["my_plugin"]["root"])
    asserts.equals(env, {"flatten": True, "kind": "http", "sha256": "e" * 64, "type": "tar.gz", "url": "https://dl.example.com/named.tar.gz"}, plan.sources["pin__dl_example_com_named"].fetch)
    asserts.equals(env, "libb-abc", plan.sources["pin__github_com_x_libb_archive_abc"].fetch["strip_prefix"])

    # A repository is told of its own pods, of what they depend on (the frameworks under them
    # too) and of the pods their settings name, and of no other pod of the pin.
    asserts.equals(env, ["Flutter", "LibA", "LibB", "my_plugin"], sorted(plugin.spec["deps"]))
    asserts.equals(env, ["LibA", "LibB", "Named"], sorted(plan.sources["pin__github_com_x_liba_archive_abc"].spec["deps"]))
    asserts.equals(env, ["LibB"], sorted(plan.sources["pin__github_com_x_libb_archive_abc"].spec["deps"]))
    asserts.equals(env, {"framework": True, "label": "@pin__github_com_x_liba_archive_abc//:LibA", "root": "r"}, plugin.spec["deps"]["LibA"])
    asserts.equals(env, {"framework": False, "label": "@pin//:Flutter", "root": ""}, plugin.spec["deps"]["Flutter"])
    asserts.equals(env, ["LibA", "LibB"], plugin.spec["pods"]["my_plugin"]["framework_deps"])

    # Only what the rules read of a pod reaches its repository, and of the Pods project.
    asserts.false(env, "checksum" in plugin.spec["pods"]["my_plugin"])
    asserts.false(env, "xcconfig" in plugin.spec["pods"]["my_plugin"])
    asserts.equals(env, {"M_Privacy": {"files": ["PrivacyInfo.xcprivacy"]}}, plugin.spec["pods"]["my_plugin"]["resource_bundles"])
    asserts.equals(env, {"*": {"GCC_C_LANGUAGE_STANDARD": "gnu11"}, "Debug": {"GCC_PREPROCESSOR_DEFINITIONS": ["POD_CONFIGURATION_DEBUG=1"]}}, plugin.spec["project"])
    asserts.equals(env, "15.0", plugin.spec["min_os"])
    asserts.equals(env, "Flutter", plugin.spec["engine"])
    return unittest.end(env)

_sources_test = unittest.make(_sources_test_impl)

def _hub_test_impl(ctx):
    env = unittest.begin(ctx)
    hub = plan_pin("pin", "//:apple_model.json", _model({"*": _ALL})).hub
    asserts.equals(env, "Flutter", hub["engine"])
    asserts.equals(env, "@pin//:Flutter", hub["labels"]["Flutter"])
    asserts.equals(env, "@pin__pub_my_plugin//:my_plugin", hub["labels"]["my_plugin"])

    # CocoaPods' own linkage: what it builds and links dynamically is a framework; a pod that
    # declares `static_framework` and a pod with nothing to compile are not.
    asserts.equals(env, ["LibA", "LibB", "Lonely"], hub["frameworks"])
    asserts.equals(env, ["Pods-Runner", "Pods-RunnerTests"], sorted(hub["aggregates"]))
    runner = hub["aggregates"]["Pods-Runner"]
    asserts.equals(env, _ALL, runner["pods"]["Debug"])
    asserts.equals(env, runner["pods"]["Debug"], runner["pods"]["Release"])
    asserts.equals(env, ["LibA", "LibB", "Lonely"], runner["frameworks"]["Profile"])
    asserts.equals(env, "15.0", runner["min_os"])

    # What a pod tells its user to define is the aggregate's.
    asserts.equals(env, ["B=1"], runner["defines"])
    asserts.equals(env, [], hub["aggregates"]["Pods-RunnerTests"]["defines"])

    # The app's plugins as the pin saw them: with a pod, and without (no podspec).
    asserts.equals(env, ["my_plugin"], hub["plugins"])
    asserts.equals(env, ["no_pod_plugin"], hub["plugins_without_pod"])
    return unittest.end(env)

_hub_test = unittest.make(_hub_test_impl)

def _one_source_two_spellings_test_impl(ctx):
    env = unittest.begin(ctx)

    # Two pods of one archive whose podspecs spell its owner `x` and `X` (Firebase's do): one
    # repository, named from the lower-case source, so that a file system that ignores case
    # holds it once.
    model = _model({"*": _ALL})
    model["pods"]["LibB"] = _pod(_archive("liba", owner = "X"), user_flags = {"GCC_PREPROCESSOR_DEFINITIONS": ["B=1"]})
    plan = plan_pin("pin", "//:apple_model.json", model)
    asserts.equals(env, [
        "pin__dl_example_com_named",
        "pin__github_com_x_liba_archive_abc",
        "pin__github_com_x_lonely_archive_abc",
        "pin__pub_my_plugin",
    ], sorted(plan.sources))
    asserts.equals(env, ["LibA", "LibB"], sorted(plan.sources["pin__github_com_x_liba_archive_abc"].spec["pods"]))
    asserts.equals(env, "@pin__github_com_x_liba_archive_abc//:LibB", plan.hub["labels"]["LibB"])

    # No two repository names of a plan differ only in case.
    lowered = {repository.lower(): True for repository in plan.sources}
    asserts.equals(env, len(plan.sources), len(lowered))
    return unittest.end(env)

_one_source_two_spellings_test = unittest.make(_one_source_two_spellings_test_impl)

def _two_archives_one_name_impl(ctx):
    # Another archive (another sha256) under a name that differs from LibA's only in case.
    model = _model({"*": _ALL})
    model["pods"]["LibB"] = _pod(_archive("liba", owner = "X", sha256 = "a" * 64))
    plan_pin(ctx.label.name, "//:apple_model.json", model)
    return []

_two_archives_one_name = rule(
    doc = "Plans a pin whose pods name two archives under repository names that differ only in case.",
    implementation = _two_archives_one_name_impl,
)

def _two_archives_one_name_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "the pods LibA and LibB name two sources whose repository names differ only in case, and they are not the same archive")
    asserts.expect_failure(env, "https://github.com/x/liba/archive/abc.tar.gz and https://github.com/X/liba/archive/abc.tar.gz")
    return analysistest.end(env)

_two_archives_one_name_test = analysistest.make(_two_archives_one_name_test_impl, expect_failure = True)

def _stale_plugins_test_impl(ctx):
    env = unittest.begin(ctx)
    hub = plan_pin("pin", "//:apple_model.json", _model({"*": _ALL})).hub
    asserts.equals(env, {"my_plugin": "1.2.3", "no_pod_plugin": "1.0.0"}, hub["plugin_versions"])
    locked = {"my_plugin": {"version": "1.2.3"}, "no_pod_plugin": {"version": "1.0.0"}, "path": {"version": "1.9.1"}}
    asserts.equals(env, [], stale_plugins(hub["plugin_versions"], locked))

    # A plugin bumped or removed after the pin: the lines name it with both versions.
    locked = {"my_plugin": {"version": "1.2.4"}, "path": {"version": "1.9.1"}}
    asserts.equals(env, [
        "my_plugin 1.2.3 (pubspec.lock has 1.2.4)",
        "no_pod_plugin 1.0.0 (pubspec.lock has no such package)",
    ], stale_plugins(hub["plugin_versions"], locked))
    return unittest.end(env)

_stale_plugins_test = unittest.make(_stale_plugins_test_impl)

def _per_configuration_test_impl(ctx):
    env = unittest.begin(ctx)
    debug_only = [p for p in _ALL if p != "Lonely"]
    hub = plan_pin("pin", "//:apple_model.json", _model({"Debug": _ALL, "Profile": _ALL, "Release": debug_only})).hub
    runner = hub["aggregates"]["Pods-Runner"]
    asserts.equals(env, _ALL, runner["pods"]["Debug"])
    asserts.equals(env, debug_only, runner["pods"]["Release"])
    asserts.equals(env, ["LibA", "LibB", "Lonely"], runner["frameworks"]["Debug"])
    asserts.equals(env, ["LibA", "LibB"], runner["frameworks"]["Release"])
    return unittest.end(env)

_per_configuration_test = unittest.make(_per_configuration_test_impl)

def plan_test_suite(name):
    """Declares the suite: one `small` test target per test.

    Args:
        name: The suite's name.
    """
    unittest.suite(
        name,
        *[partial.make(test, size = "small") for test in [
            _sources_test,
            _hub_test,
            _one_source_two_spellings_test,
            _per_configuration_test,
            _stale_plugins_test,
        ]]
    )
    _two_archives_one_name(name = name + "_two_archives_fixture", tags = ["manual"])
    _two_archives_one_name_test(
        name = name + "_two_archives_one_name",
        size = "small",
        target_under_test = ":" + name + "_two_archives_fixture",
    )
