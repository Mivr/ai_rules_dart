"""Unit and analysis tests for flutter_plugin.bzl."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//flutter:providers.bzl", "FlutterApplePluginInfo", "FlutterInfo")
load("//flutter/private:flutter_bundle.bzl", "FlutterPubPackagesInfo", "flutter_pub_packages")
load("//flutter/private:flutter_info.bzl", "plugin_metadata")
load("//flutter/private:flutter_plugin.bzl", "build_plugin_struct", "flutter_plugin")
load("//flutter/private:plugin_registrant.bzl", "make_registrant_content")
load("//flutter/tests:test_suite.bzl", "small_unittest_suite")

visibility(["//flutter/tests/..."])

def _dart_only_plugin_test_impl(ctx):
    env = unittest.begin(ctx)
    plugin = build_plugin_struct(
        name = "url_launcher_web",
        plugin_platforms = {"web": {"dartPluginClass": "UrlLauncherPlugin"}},
    )
    asserts.equals(env, "url_launcher_web", plugin.name)
    asserts.equals(env, 1, len(plugin.platforms))
    asserts.equals(env, "UrlLauncherPlugin", plugin.platforms["web"]["dartPluginClass"])
    return unittest.end(env)

def _native_only_plugin_test_impl(ctx):
    env = unittest.begin(ctx)
    plugin = build_plugin_struct(
        name = "url_launcher_linux",
        plugin_platforms = {"linux": {"pluginClass": "UrlLauncherLinux"}},
    )
    asserts.equals(env, "url_launcher_linux", plugin.name)
    asserts.equals(env, "UrlLauncherLinux", plugin.platforms["linux"]["pluginClass"])
    asserts.true(env, "dartPluginClass" not in plugin.platforms["linux"])
    return unittest.end(env)

def _multi_platform_plugin_test_impl(ctx):
    """Per-platform classes are preserved — different classes per platform."""
    env = unittest.begin(ctx)
    plugin = build_plugin_struct(
        name = "url_launcher",
        plugin_platforms = {
            "web": {"dartPluginClass": "UrlLauncherWeb"},
            "linux": {"pluginClass": "UrlLauncherLinux"},
            "android": {"pluginClass": "UrlLauncherAndroid", "dartPluginClass": "UrlLauncherAndroidDart"},
        },
    )
    asserts.equals(env, 3, len(plugin.platforms))
    asserts.equals(env, "UrlLauncherWeb", plugin.platforms["web"]["dartPluginClass"])
    asserts.true(env, "dartPluginClass" not in plugin.platforms["linux"])
    asserts.equals(env, "UrlLauncherLinux", plugin.platforms["linux"]["pluginClass"])
    asserts.equals(env, "UrlLauncherAndroidDart", plugin.platforms["android"]["dartPluginClass"])
    return unittest.end(env)

def _empty_platforms_test_impl(ctx):
    env = unittest.begin(ctx)
    plugin = build_plugin_struct(
        name = "stub",
        plugin_platforms = {},
    )
    asserts.equals(env, {}, plugin.platforms)
    return unittest.end(env)

def _implements_field_test_impl(ctx):
    """The plugin struct carries implements beside name and platforms."""
    env = unittest.begin(ctx)
    p_with_impl = build_plugin_struct(
        name = "greeting_alt",
        plugin_platforms = {"android": {"pluginClass": "GreetingAltPlugin"}},
        implements = "greeting",
    )
    asserts.equals(env, "greeting_alt", p_with_impl.name)
    asserts.equals(env, "greeting", p_with_impl.implements)

    p_without_impl = build_plugin_struct(
        name = "greeting_plain",
        plugin_platforms = {},
    )
    asserts.equals(env, "greeting_plain", p_without_impl.name)
    asserts.equals(env, "", p_without_impl.implements)
    return unittest.end(env)

def _fake_apple_plugin_lib_impl(ctx):
    cc_info = CcInfo(compilation_context = cc_common.create_compilation_context())
    return [
        DefaultInfo(),
        cc_info,
        FlutterApplePluginInfo(
            module_name = ctx.label.name,
            platform = ctx.attr.platform,
            swift_srcs = depset(),
            objc_srcs = depset(),
            headers = depset(),
            modulemap = None,
            sdk_frameworks = [],
            sdk_dylibs = [],
        ),
    ]

_fake_apple_plugin_lib = rule(
    implementation = _fake_apple_plugin_lib_impl,
    attrs = {
        "platform": attr.string(mandatory = True),
    },
)

def _fake_bare_cc_lib_impl(_ctx):
    cc_info = CcInfo(compilation_context = cc_common.create_compilation_context())
    return [DefaultInfo(), cc_info]

_fake_bare_cc_lib = rule(
    implementation = _fake_bare_cc_lib_impl,
)

def _apple_plugin_routing_test_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[FlutterInfo]
    by_name = {
        entry.label.name: entry.platform
        for entry in info.apple_plugin_libraries.to_list()
    }
    asserts.equals(env, ctx.attr.expected_platforms, by_name)
    return analysistest.end(env)

_apple_plugin_routing_test = analysistest.make(
    _apple_plugin_routing_test_impl,
    attrs = {
        "expected_platforms": attr.string_dict(mandatory = True),
    },
)

def _apple_libs_missing_provider_fails_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "must provide FlutterApplePluginInfo")
    return analysistest.end(env)

_apple_libs_missing_provider_fails_test = analysistest.make(
    _apple_libs_missing_provider_fails_test_impl,
    expect_failure = True,
)

def _plugin_shape_test_impl(ctx):
    """`plugin_platforms_json` in either shape gives this plugin and this registrant."""
    env = analysistest.begin(ctx)
    entries = analysistest.target_under_test(env)[FlutterInfo].plugins.to_list()
    plugins = [plugin_metadata(e) for e in entries if e.name == ctx.attr.package_name]
    asserts.equals(env, 1, len(plugins))
    plugin = plugins[0]
    asserts.equals(env, json.decode(ctx.attr.expected_platforms_json), plugin.platforms)
    asserts.equals(env, ctx.attr.expected_implements, plugin.implements)

    # The symptom of a dropped platform: the Android Dart registrant has no entry for the plugin.
    registrant = make_registrant_content([plugin], "android")
    asserts.true(
        env,
        ctx.attr.expected_android_dart_class in registrant,
        "Android registrant lacks %s:\n%s" % (ctx.attr.expected_android_dart_class, registrant),
    )
    return analysistest.end(env)

_plugin_shape_test = analysistest.make(
    _plugin_shape_test_impl,
    attrs = {
        "expected_android_dart_class": attr.string(mandatory = True),
        "expected_implements": attr.string(),
        "expected_platforms_json": attr.string(mandatory = True),
        "package_name": attr.string(mandatory = True),
    },
)

def _plugin_shape_error_test_impl(ctx):
    env = analysistest.begin(ctx)
    for message in ctx.attr.messages:
        asserts.expect_failure(env, message)
    return analysistest.end(env)

_plugin_shape_error_test = analysistest.make(
    _plugin_shape_error_test_impl,
    attrs = {"messages": attr.string_list(mandatory = True)},
    expect_failure = True,
)

_t0_test = unittest.make(_dart_only_plugin_test_impl)
_t1_test = unittest.make(_native_only_plugin_test_impl)
_t2_test = unittest.make(_multi_platform_plugin_test_impl)
_t3_test = unittest.make(_empty_platforms_test_impl)
_t4_test = unittest.make(_implements_field_test_impl)

_UNIT_TESTS = (_t0_test, _t1_test, _t2_test, _t3_test, _t4_test)

def _lock_android_plugins_test_impl(ctx):
    """A hub's `packages` names the lock's plugins that have an Android side, with their versions.

    Of three packages: a plugin with an Android implementation, a plugin for iOS only, and an
    app-facing plugin that hands Android to the first (`default_package`) and depends on it, so
    the first is in its closure too. Only the first is an Android plugin of the lock, once.
    """
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[FlutterPubPackagesInfo]
    asserts.equals(env, ["lock_android_plugin 1.2.3"], info.android_plugins)
    asserts.equals(env, ["dev_only_plugin"], info.left_out, "the packages it leaves out, whose plugins it cannot say")
    asserts.equals(
        env,
        ["lock_android_plugin 1.2.3", "lock_facing_plugin 3.0.0", "lock_ios_plugin 2.0.0"],
        info.packages,
        "every package it holds, plugin or not, at its version",
    )
    return analysistest.end(env)

_lock_android_plugins_test = analysistest.make(_lock_android_plugins_test_impl)

def _cycle_and_overlay_plugins_test_impl(ctx):
    """A merged dependency cycle's plugins are the lock's; a package whose target is no plugin is held.

    The cycle's member with an Android side is an Android plugin of the lock at its own version,
    as the pin (from `.flutter-plugins-dependencies`) has it, so the Android pin check does not call
    it gone. A plugin package whose overlay is a plain Dart library is not one of them, but the
    lock holds it at its version, so the check says what fixes the difference instead of asking for
    a pin that cannot.
    """
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[FlutterPubPackagesInfo]
    asserts.equals(env, ["scc_a 1.0.0"], info.android_plugins)
    asserts.equals(env, ["overlaid 4.0.0", "scc_a 1.0.0", "scc_b 2.0.0"], info.packages)
    return analysistest.end(env)

_cycle_and_overlay_plugins_test = analysistest.make(_cycle_and_overlay_plugins_test_impl)

def flutter_plugin_test_suite(name):
    """Defines unit and analysis tests for `flutter_plugin` and Apple plugin library routing.

    Args:
      name: The test_suite target name.
    """

    # Provider-driven platform routing: target names have no "macos"/"ios" or
    # even contain the opposite platform word, yet FlutterApplePluginInfo.platform
    # determines the platform.
    _fake_apple_plugin_lib(
        name = name + "_custom_neutral_lib",
        platform = "macos",
        tags = ["manual"],
    )
    _fake_apple_plugin_lib(
        name = name + "_ios_word_in_name_but_macos_provider",
        platform = "macos",
        tags = ["manual"],
    )
    _fake_apple_plugin_lib(
        name = name + "_macos_word_in_name_but_ios_provider",
        platform = "ios",
        tags = ["manual"],
    )
    flutter_plugin(
        name = name + "_provider_routed_plugin",
        package_name = "provider_routed_plugin",
        platforms = ["macos", "ios"],
        plugin_class = "SamplePlugin",
        apple_libs = [
            ":" + name + "_custom_neutral_lib",
            ":" + name + "_ios_word_in_name_but_macos_provider",
            ":" + name + "_macos_word_in_name_but_ios_provider",
        ],
        tags = ["manual"],
    )
    _apple_plugin_routing_test(
        name = name + "_provider_routing",
        target_under_test = ":" + name + "_provider_routed_plugin",
        expected_platforms = {
            name + "_custom_neutral_lib": "macos",
            name + "_ios_word_in_name_but_macos_provider": "macos",
            name + "_macos_word_in_name_but_ios_provider": "ios",
        },
    )

    # Explicit attribute routing via macos_libs / ios_libs without FlutterApplePluginInfo
    # or platform words in target names.
    _fake_bare_cc_lib(
        name = name + "_desktop_native_target",
        tags = ["manual"],
    )
    _fake_bare_cc_lib(
        name = name + "_handheld_native_target",
        tags = ["manual"],
    )
    flutter_plugin(
        name = name + "_attr_routed_plugin",
        package_name = "attr_routed_plugin",
        platforms = ["macos", "ios"],
        plugin_class = "SamplePlugin",
        macos_libs = [":" + name + "_desktop_native_target"],
        ios_libs = [":" + name + "_handheld_native_target"],
        tags = ["manual"],
    )
    _apple_plugin_routing_test(
        name = name + "_explicit_attr_routing",
        target_under_test = ":" + name + "_attr_routed_plugin",
        expected_platforms = {
            name + "_desktop_native_target": "macos",
            name + "_handheld_native_target": "ios",
        },
    )

    # A bare library in apple_libs fails even when its target name contains "macos".
    _fake_bare_cc_lib(
        name = name + "_bare_macos_named_lib",
        tags = ["manual"],
    )
    flutter_plugin(
        name = name + "_bare_apple_libs_plugin",
        package_name = "bare_apple_libs_plugin",
        platforms = ["macos"],
        plugin_class = "SamplePlugin",
        apple_libs = [":" + name + "_bare_macos_named_lib"],
        tags = ["manual"],
    )
    _apple_libs_missing_provider_fails_test(
        name = name + "_bare_apple_libs_fails",
        target_under_test = ":" + name + "_bare_apple_libs_plugin",
    )

    # The Android plugins of a lock, as the stale check of an Android pin reads them.
    flutter_plugin(
        name = name + "_lock_android_plugin",
        package_name = "lock_android_plugin",
        android_package = "com.example.lock",
        platforms = ["android", "ios"],
        plugin_class = "LockPlugin",
        version = "1.2.3",
        tags = ["manual"],
    )
    flutter_plugin(
        name = name + "_lock_ios_plugin",
        package_name = "lock_ios_plugin",
        platforms = ["ios"],
        plugin_class = "LockIosPlugin",
        version = "2.0.0",
        tags = ["manual"],
    )
    flutter_plugin(
        name = name + "_lock_facing_plugin",
        package_name = "lock_facing_plugin",
        plugin_platforms_json = json.encode({"android": {"default_package": "lock_android_plugin"}}),
        version = "3.0.0",
        deps = [":" + name + "_lock_android_plugin"],
        tags = ["manual"],
    )
    flutter_pub_packages(
        name = name + "_lock_packages",
        deps = [
            ":" + name + "_lock_facing_plugin",
            ":" + name + "_lock_ios_plugin",
            ":" + name + "_lock_android_plugin",
        ],
        left_out = ["dev_only_plugin"],
        tags = ["manual"],
    )
    _lock_android_plugins_test(
        name = name + "_lock_android_plugins",
        target_under_test = ":" + name + "_lock_packages",
    )
    _cycle_and_overlay_plugins_test(
        name = name + "_cycle_and_overlay_plugins",
        target_under_test = "//flutter/tests/lock_plugins_fixture:packages",
    )

    shape_tests = _plugin_shape_tests(name)

    small_unittest_suite(name + "_unit", *_UNIT_TESTS)

    native.test_suite(
        name = name,
        tests = [
            ":" + name + "_unit",
            ":" + name + "_provider_routing",
            ":" + name + "_explicit_attr_routing",
            ":" + name + "_bare_apple_libs_fails",
            ":" + name + "_lock_android_plugins",
            ":" + name + "_cycle_and_overlay_plugins",
        ] + shape_tests,
    )

# The per-platform metadata of one plugin, as a pubspec's `flutter.plugin.platforms` holds it.
_SHAPE_PLATFORMS = {
    "android": {
        "dartPluginClass": "ShapeAndroid",
        "package": "com.example.shape",
        "pluginClass": "ShapePlugin",
    },
    "ios": {"pluginClass": "ShapePlugin"},
    "web": {"fileName": "shape_web.dart", "pluginClass": "ShapeWeb"},
}

def _plugin_shape_tests(name):
    """`plugin_platforms_json`: both accepted shapes give one plugin; anything else fails analysis.

    Args:
      name: The suite name, prefixed to every target.

    Returns:
      The test labels.
    """
    tests = []

    # Accepted: the flat shape (either implements key) and the pubspec's own shape.
    accepted = {
        "flat": _SHAPE_PLATFORMS | {"__implements__": "shape"},
        "flat_implements": _SHAPE_PLATFORMS | {"implements": "shape"},
        "pubspec": {"implements": "shape", "platforms": _SHAPE_PLATFORMS},
    }
    for shape, value in accepted.items():
        plugin = name + "_shape_" + shape + "_plugin"
        flutter_plugin(
            name = plugin,
            package_name = "shape_plugin",
            plugin_platforms_json = json.encode(value),
            tags = ["manual"],
        )
        _plugin_shape_test(
            name = name + "_shape_" + shape,
            target_under_test = ":" + plugin,
            package_name = "shape_plugin",
            expected_platforms_json = json.encode(_SHAPE_PLATFORMS),
            expected_implements = "shape",
            expected_android_dart_class = "ShapeAndroid",
        )
        tests.append(":" + name + "_shape_" + shape)

    # The pubspec shape without `implements` is a plugin that implements nothing.
    flutter_plugin(
        name = name + "_shape_pubspec_plain_plugin",
        package_name = "shape_plugin",
        plugin_platforms_json = json.encode({"platforms": _SHAPE_PLATFORMS}),
        tags = ["manual"],
    )
    _plugin_shape_test(
        name = name + "_shape_pubspec_plain",
        target_under_test = ":" + name + "_shape_pubspec_plain_plugin",
        package_name = "shape_plugin",
        expected_platforms_json = json.encode(_SHAPE_PLATFORMS),
        expected_implements = "",
        expected_android_dart_class = "ShapeAndroid",
    )
    tests.append(":" + name + "_shape_pubspec_plain")

    # Rejected, each naming the plugin, what is wrong, and both shapes.
    shapes = [
        "{\"android\": {...}, \"ios\": {...}, \"__implements__\": \"<package>\"}",
        "{\"platforms\": {\"android\": {...}, \"ios\": {...}}, \"implements\": \"<package>\"}",
    ]
    rejected = {
        # A misnamed platform would otherwise be dropped as silently as the wrapper was.
        "unknown_key": (
            _SHAPE_PLATFORMS | {"mac": {"pluginClass": "ShapePlugin"}},
            ["unknown key \"mac\""],
        ),
        "unknown_pubspec_key": (
            {"platforms": _SHAPE_PLATFORMS, "pluginClass": "ShapePlugin"},
            ["unknown key \"pluginClass\""],
        ),
        "unknown_platform": (
            {"platforms": _SHAPE_PLATFORMS | {"ohos": {"pluginClass": "ShapePlugin"}}},
            ["unknown platform \"ohos\""],
        ),
        "mixed": (
            {"android": _SHAPE_PLATFORMS["android"], "platforms": {"ios": _SHAPE_PLATFORMS["ios"]}},
            ["mixes the two shapes", "\"platforms\" beside \"android\""],
        ),
        "mixed_implements": (
            {"__implements__": "shape", "platforms": _SHAPE_PLATFORMS},
            ["mixes the two shapes", "\"platforms\" beside \"__implements__\""],
        ),
        "non_dict_platform": (
            {"android": "ShapePlugin"},
            ["platform \"android\" is a string, not an object"],
        ),
    }
    for case, (value, messages) in rejected.items():
        plugin = name + "_shape_" + case + "_plugin"
        flutter_plugin(
            name = plugin,
            package_name = "shape_plugin",
            plugin_platforms_json = json.encode(value),
            tags = ["manual"],
        )
        _plugin_shape_error_test(
            name = name + "_shape_" + case + "_fails",
            target_under_test = ":" + plugin,
            messages = ["plugin \"shape_plugin\""] + messages + shapes,
        )
        tests.append(":" + name + "_shape_" + case + "_fails")
    return tests
