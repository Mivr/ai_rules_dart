"""A plugin reached only through plain `dart_library` targets is still the application's.

`dart_library` carries no `FlutterInfo`, and a pub package with no plugin
block is one. The fixtures put a Dart plugin with a macOS library one and two
plain Dart libraries below an application, and below a `flutter_library`:

- the application lists the plugin in `FlutterApplicationInfo.plugins`, not
  direct, and carries its macOS library on `apple_plugin_libraries`;
- the generated Dart registrant calls the plugin's `registerWith()`, on the
  host and on Android;
- the `flutter_library` over the Dart libraries carries the plugin on its own
  `FlutterInfo`, and does not count it near.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//flutter:providers.bzl", "FlutterApplicationInfo", "FlutterInfo")
load("//flutter/private:common.bzl", "HOST_COMPATIBLE")
load("//flutter/private:flutter_application.bzl", "flutter_application")

visibility(["//flutter/tests/..."])

_PLUGIN = "plugin_hop_plugin"
_REGISTER = "PluginHopPlugin.registerWith();"
_MACOS_LIB = "//flutter/tests/plugin_hop_fixture/plugin:plugin_macos"

def _cc_info_stub_impl(_ctx):
    return [CcInfo()]

cc_info_stub = rule(
    implementation = _cc_info_stub_impl,
    doc = "An empty `CcInfo`: a plugin's native library, for analysis only.",
)

def _registrant_content(env):
    writes = [
        a
        for a in analysistest.target_actions(env)
        if a.mnemonic == "FileWrite" and a.outputs.to_list()[0].basename.endswith("plugin_registrant.dart")
    ]
    asserts.equals(env, 1, len(writes), "expected one written plugin registrant")
    return writes[0].content if writes else ""

def _app_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[FlutterApplicationInfo]
    plugins = {p.name: p for p in info.plugins}
    asserts.true(env, _PLUGIN in plugins, "the plugin below the Dart libraries is not the application's: %s" % sorted(plugins))
    if _PLUGIN in plugins:
        asserts.false(env, plugins[_PLUGIN].direct, "a plugin reached through a Dart library is not one the application names")
    labels = [lib.label for lib in info.apple_plugin_libraries.to_list()]
    asserts.true(
        env,
        Label(_MACOS_LIB) in labels,
        "the plugin's macOS library is not linked: %s" % labels,
    )
    content = _registrant_content(env)
    asserts.true(env, _REGISTER in content, "the registrant does not register the plugin:\n%s" % content)
    return analysistest.end(env)

def _android_registrant_impl(ctx):
    env = analysistest.begin(ctx)
    content = _registrant_content(env)
    asserts.true(env, _REGISTER in content, "the Android registrant does not register the plugin:\n%s" % content)
    return analysistest.end(env)

def _library_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[FlutterInfo]
    names = [e.name for e in info.plugins.to_list()]
    asserts.true(env, _PLUGIN in names, "the library does not carry the plugin below it: %s" % names)
    asserts.equals(env, (), info.own_plugins)
    asserts.equals(env, (), info.near_plugins, "a plugin behind a Dart library is not near")
    asserts.equals(
        env,
        [Label(_MACOS_LIB)],
        [lib.label for lib in info.apple_plugin_libraries.to_list()],
    )
    return analysistest.end(env)

_app_test = analysistest.make(_app_impl)
_android_registrant_test = analysistest.make(
    _android_registrant_impl,
    config_settings = {"//command_line_option:platforms": str(Label("//flutter/platforms:android_arm64"))},
)
_library_test = analysistest.make(_library_impl)

def plugin_hop_test_suite(name):
    """Defines the tests of plugins reached through plain Dart libraries.

    Args:
        name: The test suite name.
    """
    for app, dep in {
        "_plugin_hop_app_one": "//flutter/tests/plugin_hop_fixture/wrapper",
        "_plugin_hop_app_two": "//flutter/tests/plugin_hop_fixture/outer",
        "_plugin_hop_app_library": "//flutter/tests/plugin_hop_fixture/library",
    }.items():
        flutter_application(
            name = app,
            package_name = "plugin_hop_app",
            main = "lib/language_version_main.dart",
            tags = ["manual"],
            deps = [dep],
        )
    tests = []
    for case in ["one", "two", "library"]:
        _app_test(
            name = name + "_app_" + case,
            target_under_test = ":_plugin_hop_app_" + case,
            target_compatible_with = HOST_COMPATIBLE,
        )
        tests.append(":" + name + "_app_" + case)
    _android_registrant_test(
        name = name + "_android_registrant",
        target_under_test = ":_plugin_hop_app_two",
        target_compatible_with = HOST_COMPATIBLE,
    )
    _library_test(
        name = name + "_library",
        target_under_test = "//flutter/tests/plugin_hop_fixture/library",
    )
    native.test_suite(
        name = name,
        tests = tests + [
            ":" + name + "_android_registrant",
            ":" + name + "_library",
        ],
    )
