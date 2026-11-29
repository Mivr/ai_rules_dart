"""Tests of the pods of a plugin the app takes by `path:`: the plan, the refusals, the file check."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//flutter/private/apple_model:extension.bzl", "plan_pin")
load("//flutter/private/apple_model:path_pod.bzl", "disk_check", "path_pod_refusals")
load("//flutter/private/apple_model:targets.bzl", "pod_refusals")

visibility(["//flutter/private/apple_model/..."])

_PIN_COMMAND = "Pin again: `bazel run //:apple_pin`."

def _pod(source, dependencies = [], sources = ["Classes/A.swift", "Classes/B.m"], features = {}):
    return {
        "build": {"linkage": "dynamic", "module_name": "local_plugin", "should_build": True, "swift_version": "5.0"},
        "checksum": "0123",
        "compiler_flags_by_file": {},
        "dependencies": dependencies,
        "features": {"info_plist": False, "on_demand_resources": False, "prepare_command": None, "script_phases": []} | features,
        "flags": {"pod": {}, "target": {}, "user": {}},
        "frameworks": [],
        "headers": {"all": ["Classes/B.h"], "mapped": {"local_plugin/B.h": "Classes/B.h"}, "private": [], "project": [], "public": {"local_plugin/B.h": "Classes/B.h"}},
        "libraries": [],
        "non_arc_sources": [],
        "resource_bundles": {},
        "resources": [],
        "source": source,
        "sources": sources,
        "vendored": {"dynamic_frameworks": [], "dynamic_libraries": [], "static_frameworks": [], "static_libraries": [], "xcframeworks": []},
        "version": "0.1.0",
        "weak_frameworks": [],
    }

def _model(plugin_dir = "app:plugins/local_plugin", plugin_source = "path"):
    engine = _pod({"path": "app:ios/Flutter"}, sources = [])
    engine["build"] = engine["build"] | {"should_build": None}
    archive = {"archive": "https://github.com/x/liba/archive/abc.tar.gz", "commit": "abc", "git": "https://github.com/x/liba.git", "sha256": "f" * 64, "strip_prefix": "liba-abc", "tag": "1.0.0"}
    return {
        "aggregate_targets": {
            "Pods-Runner": {"platform": {"deployment_target": "15.0", "name": "ios"}, "pods": {"*": ["Flutter", "LibA", "local_plugin"]}, "user_targets": ["Runner"]},
        },
        "pods": {
            "Flutter": engine,
            "LibA": _pod(archive),
            "local_plugin": _pod({"path": plugin_dir + "/ios"}, dependencies = ["Flutter", "LibA"]),
        },
        "pods_project": {"build_settings": {"*": {}}},
        "pub_packages": {
            "local_plugin": {"dir": plugin_dir, "source": plugin_source, "version": "0.1.0"},
        },
        "schema": 1,
    }

def _plan_test_impl(ctx):
    env = unittest.begin(ctx)
    plan = plan_pin("pin", "//:apple_model.json", _model())
    asserts.equals(env, None, plan.unusable)

    # No repository is fetched for the plugin of the workspace: its pod is a target of its package.
    asserts.equals(env, ["pin__github_com_x_liba_archive_abc"], sorted(plan.sources))
    asserts.equals(env, "@@//plugins/local_plugin:local_plugin", plan.hub["labels"]["local_plugin"])
    asserts.equals(env, ["local_plugin"], plan.hub["plugins"])
    asserts.equals(env, {"local_plugin": "0.1.0"}, plan.hub["plugin_versions"])
    asserts.equals(env, ["plugins/local_plugin"], sorted(plan.packages))

    # The package's spec is a repository's: its pods, and the label and root of each of them and of
    # what they depend on. The pod's root is its directory in the plugin's package.
    spec = plan.packages["plugins/local_plugin"]
    asserts.equals(env, ["local_plugin"], sorted(spec["pods"]))
    asserts.equals(env, {"framework": True, "label": "@@//plugins/local_plugin:local_plugin", "root": "ios"}, spec["deps"]["local_plugin"])
    asserts.equals(env, {"framework": True, "label": "@pin__github_com_x_liba_archive_abc//:LibA", "root": "r"}, spec["deps"]["LibA"])
    asserts.equals(env, "@pin//:Flutter", spec["deps"]["Flutter"]["label"])
    asserts.equals(env, ["LibA"], spec["pods"]["local_plugin"]["framework_deps"])
    asserts.equals(env, "Flutter", spec["engine"])
    asserts.equals(env, "15.0", spec["min_os"])
    asserts.false(env, "checksum" in spec["pods"]["local_plugin"])
    asserts.equals(env, False, spec["pods"]["local_plugin"]["features"]["info_plist"])

    # An app in a package of its repository: the plugin's package is under it.
    app = struct(repo = "", package = "apps/shop", workspace = "/ws")
    plan = plan_pin("pin", "//apps/shop:apple_model.json", _model(), app)
    asserts.equals(env, "@@//apps/shop/plugins/local_plugin:local_plugin", plan.hub["labels"]["local_plugin"])
    asserts.equals(env, ["apps/shop/plugins/local_plugin"], sorted(plan.packages))
    return unittest.end(env)

_plan_test = unittest.make(_plan_test_impl)

def _refusals_test_impl(ctx):
    env = unittest.begin(ctx)
    app = struct(repo = "", package = "", workspace = "/ws/app")

    # A plugin from git: still not built; the pin is unusable, with the reason, and no fail().
    plan = plan_pin("pin", "//:apple_model.json", _model(plugin_source = "git"), app)
    asserts.equals(env, "//:apple_model.json: the plugin local_plugin is a git dependency of the app. These rules build the pods of plugins from a pub server and of plugins taken by `path:` from the workspace; a plugin from git is not built from the model yet. Depend on it from a pub server, or by `path:` from a checkout inside the app's directory, and pin again.", plan.unusable)

    # A path the pin could write only as this machine's: outside the workspace, or inside it and
    # outside the app's directory.
    plan = plan_pin("pin", "//:apple_model.json", _model(plugin_dir = "abs:/elsewhere/local_plugin"), app)
    asserts.true(env, "the plugin local_plugin comes from /elsewhere/local_plugin, outside the workspace (/ws/app). Bazel builds only what is inside the workspace" in plan.unusable, plan.unusable)
    plan = plan_pin("pin", "//:apple_model.json", _model(plugin_dir = "abs:/ws/app/../app_plugins/local_plugin"), struct(repo = "", package = "", workspace = "/ws"))
    asserts.true(env, "outside the app's directory, and the pin wrote it as a path of this machine (abs:)" in plan.unusable, plan.unusable)

    # Another kind of pub source than hosted, path and git.
    plan = plan_pin("pin", "//:apple_model.json", _model(plugin_source = "sdk"), app)
    asserts.true(env, "the plugin local_plugin is a sdk dependency of the app." in plan.unusable, plan.unusable)
    return unittest.end(env)

_refusals_test = unittest.make(_refusals_test_impl)

def _info_plist_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, [], pod_refusals(_pod({"path": "app:x"})))

    # A podspec that adds Info.plist entries is refused by name, beside script phases (T72 section 4).
    asserts.equals(env, [
        "its podspec has script phases",
        "its podspec adds entries to the Info.plist of its framework (info_plist), which these rules do not write",
    ], pod_refusals(_pod({"path": "app:x"}, features = {"info_plist": True, "script_phases": [{"name": "x"}]})))

    # A path pod's prepare_command: CocoaPods runs it in the plugin's directory; refused by name.
    asserts.equals(env, [], path_pod_refusals(_pod({"path": "app:x"})))
    asserts.equals(env, [
        "its podspec has a prepare_command, which CocoaPods runs in the plugin's directory at every `pod install`; these rules do not run it in the workspace. Do what it does in the plugin's files and take it out of the podspec, then pin again",
    ], path_pod_refusals(_pod({"path": "app:x"}, features = {"prepare_command": "touch x"})))
    return unittest.end(env)

_info_plist_test = unittest.make(_info_plist_test_impl)

# The file check runs where a BUILD file is read: the fixture's lines are taken there and handed to
# the test through a rule.
_LinesInfo = provider(doc = "Lines a macro computed at loading.", fields = ["lines"])

def _lines_impl(ctx):
    return [_LinesInfo(lines = ctx.attr.lines)]

_lines = rule(implementation = _lines_impl, attrs = {"lines": attr.string_list()})

def _disk_check_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.equals(env, [
        "the model lists files of it that are not on disk: Classes/Gone.m, Resources/. " + _PIN_COMMAND,
        "files beside its sources are not in the model, so they would not be built: Classes/Added.m. A file added to a plugin is built after a new pin, as stock builds it after `pod install`. " + _PIN_COMMAND,
    ], analysistest.target_under_test(env)[_LinesInfo].lines)
    return analysistest.end(env)

_disk_check_test = analysistest.make(_disk_check_test_impl)

def _disk_check_matches_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.equals(env, [], analysistest.target_under_test(env)[_LinesInfo].lines)
    return analysistest.end(env)

_disk_check_matches_test = analysistest.make(_disk_check_matches_test_impl)

def path_pod_test_suite(name):
    """Declares the suite: one `small` test target per test.

    Args:
        name: The suite's name.
    """
    unittest.suite(
        name,
        *[partial.make(test, size = "small") for test in [
            _plan_test,
            _refusals_test,
            _info_plist_test,
        ]]
    )

    # `fixture_plugin/ios` holds Classes/Listed.m, Classes/Listed.h, Classes/Added.m and notes.txt.
    listed = _pod({"path": "app:x"}, sources = ["Classes/Listed.m"])
    listed["headers"] = {"all": ["Classes/Listed.h"], "mapped": {}, "private": [], "project": [], "public": {}}
    _lines(name = name + "_disk_fixture", lines = disk_check(listed | {"sources": ["Classes/Listed.m", "Classes/Gone.m"], "resources": ["Resources/"]}, "fixture_plugin/ios", _PIN_COMMAND), tags = ["manual"])
    _disk_check_test(name = name + "_disk_check", size = "small", target_under_test = ":" + name + "_disk_fixture")
    _lines(name = name + "_disk_fixture_matches", lines = disk_check(listed | {"sources": ["Classes/Listed.m", "Classes/Added.m"]}, "fixture_plugin/ios", _PIN_COMMAND), tags = ["manual"])
    _disk_check_matches_test(name = name + "_disk_check_matches", size = "small", target_under_test = ":" + name + "_disk_fixture_matches")
