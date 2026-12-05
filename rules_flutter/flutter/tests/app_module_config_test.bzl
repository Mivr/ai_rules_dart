"""Analysis tests for the two dependency edges of `flutter_application`.

An application reaches its closure twice: `deps` (native code, plugins, assets,
the layering check) with no Dart environment, and `module_deps`, where its
debug modules compile, with the app's environment and, for an Apple platform,
the host platform in place of the app's (so does an Android ABI's platform). Bazel keys an action by its outputs,
and a module's outputs live in its configuration's output directory, so equal
module output paths are one set of module actions. The tests pin, in a debug
build:

- the iOS simulator, iOS device and macOS builds of one flavour compile the
  same modules;
- the three ABIs of an Android app compile the same modules (a debug kernel names no ABI), while native code
  keeps each ABI's platform;
- every flavour configures `deps` once (one plugin and one native target),
  while native code keeps each app's own platform;
- two flavours compile the same modules, without their environment (each
  app fixes them up for its own, see `flavour_module_kernels`), and, with
  `//flutter:share_flavour_modules` false, their own: the environment is then
  the modules' configuration;

and in an optimized build, where no module compiles, that `module_deps` is
configured as `deps` is, so the app's closure is configured once.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@rules_dart//dart:utils.bzl", "DartDefinesInfo")
load("//flutter/private:flutter_defines_files.bzl", "app_deps_transition", "app_modules_transition")
load("//flutter/private:flutter_kernel_module.bzl", "FlutterKernelModuleInfo", "flutter_kernel_module_aspect")

visibility(["//flutter/tests/..."])

_BinDirInfo = provider(doc = "The output directory of each target below.", fields = ["dirs"])

def _bin_dir_aspect_impl(target, ctx):
    transitive = [
        dep[_BinDirInfo].dirs
        for name in ("deps", "native_deps")
        for dep in getattr(ctx.rule.attr, name, [])
        if _BinDirInfo in dep
    ]
    return [_BinDirInfo(dirs = depset([(str(target.label), ctx.bin_dir.path)], transitive = transitive))]

_bin_dir_aspect = aspect(
    implementation = _bin_dir_aspect_impl,
    attr_aspects = ["deps", "native_deps"],
)

_ProbeInfo = provider(
    doc = "What one probe's closure compiled, and where each edge configured its targets.",
    fields = ["kmods", "deps_dirs", "module_dirs"],
)

def _dirs(targets):
    return dict(depset(transitive = [t[_BinDirInfo].dirs for t in targets]).to_list())

def _app_probe_impl(ctx):
    kmods = depset(transitive = [
        dep[FlutterKernelModuleInfo].kernel_info.transitive_kmods
        for dep in ctx.attr.module_deps
    ]).to_list()
    return [_ProbeInfo(
        kmods = sorted([f.path for f in kmods]),
        deps_dirs = _dirs(ctx.attr.deps),
        module_dirs = _dirs(ctx.attr.module_deps),
    )]

# An application reduced to what the tests read: its two edges, with the transitions and aspects
# `flutter_application` gives them.
_app_probe = rule(
    implementation = _app_probe_impl,
    attrs = {
        "deps": attr.label_list(cfg = app_deps_transition, aspects = [_bin_dir_aspect]),
        "module_deps": attr.label_list(
            cfg = app_modules_transition,
            aspects = [flutter_kernel_module_aspect, _bin_dir_aspect],
        ),
        "defines": attr.string_list(),
        "flavor": attr.string(),
        "dart_defines": attr.label(cfg = app_modules_transition, providers = [DartDefinesInfo]),
    },
)

# What rules_apple's rule transitions set for one platform, which differ between the iOS and macOS builds
# of one app (`bazel config` of a library below each).
def _apple_platform_impl(_settings, attr):
    ios = attr.platform_type == "ios"
    return {
        "//command_line_option:platforms": [attr.platform],
        "//command_line_option:cpu": attr.cpu,
        "//command_line_option:apple_platform_type": attr.platform_type,
        "//command_line_option:apple_split_cpu": attr.split_cpu,
        "//command_line_option:ios_minimum_os": attr.min_os if ios else None,
        "//command_line_option:macos_minimum_os": None if ios else attr.min_os,
        "//command_line_option:minimum_os_version": attr.min_os,
    }

_apple_platform = transition(
    implementation = _apple_platform_impl,
    inputs = [],
    outputs = [
        "//command_line_option:platforms",
        "//command_line_option:cpu",
        "//command_line_option:apple_platform_type",
        "//command_line_option:apple_split_cpu",
        "//command_line_option:ios_minimum_os",
        "//command_line_option:macos_minimum_os",
        "//command_line_option:minimum_os_version",
    ],
)

def _on_platform_impl(ctx):
    return [ctx.attr.probe[0][_ProbeInfo]]

# An application built for one Apple platform: the probe, below rules_apple's transition.
_on_platform = rule(
    implementation = _on_platform_impl,
    attrs = {
        "probe": attr.label(cfg = _apple_platform, providers = [_ProbeInfo]),
        "platform": attr.label(),
        "cpu": attr.string(),
        "platform_type": attr.string(),
        "split_cpu": attr.string(),
        "min_os": attr.string(),
    },
)

_CompareInfo = provider(doc = "The builds, by name.", fields = ["builds"])

def _compare_impl(ctx):
    return [_CompareInfo(builds = {b.label.name: b[_ProbeInfo] for b in ctx.attr.builds})]

_compare = rule(
    implementation = _compare_impl,
    attrs = {"builds": attr.label_list(providers = [_ProbeInfo])},
)

_PLUGIN = "//flutter/tests/defines_config_fixture:plugin"
_NATIVE = "//flutter/tests/defines_config_fixture:native"

def _debug_test_impl(ctx):
    env = analysistest.begin(ctx)
    b = analysistest.target_under_test(env)[_CompareInfo].builds
    plugin = str(Label(_PLUGIN))
    native = str(Label(_NATIVE))

    mac = b["_app_module_config_dev_macos"]
    asserts.true(env, len(mac.kmods) > 0, "the probe's closure must compile modules")
    for other in ["_app_module_config_dev_ios_sim", "_app_module_config_dev_ios"]:
        asserts.equals(env, mac.kmods, b[other].kmods, "%s must compile the modules of the macOS build" % other)
        asserts.false(
            env,
            mac.deps_dirs[native] == b[other].deps_dirs[native],
            "%s: native code must keep the app's own platform" % other,
        )

    prod = b["_app_module_config_prod_macos"]
    asserts.equals(env, len(mac.kmods), len(prod.kmods), "another flavour compiles the closure's modules once")
    if ctx.attr.shared:
        asserts.equals(env, mac.kmods, prod.kmods, "every flavour shares the modules")
    else:
        asserts.equals(env, [], [k for k in prod.kmods if k in mac.kmods], "another flavour's environment is another module configuration")
    for label in [plugin, native]:
        asserts.equals(env, mac.deps_dirs[label], prod.deps_dirs[label], "every flavour must configure %s on `deps` once" % label)
    asserts.equals(
        env,
        b["_app_module_config_dev_ios_sim"].deps_dirs[plugin],
        b["_app_module_config_prod_ios_sim"].deps_dirs[plugin],
        "every flavour of the iOS app must configure `deps` once",
    )
    asserts.false(env, mac.module_dirs[plugin] == mac.deps_dirs[plugin], "a debug build compiles its modules on their own edge")
    return analysistest.end(env)

_debug_test = analysistest.make(
    _debug_test_impl,
    attrs = {"shared": attr.bool(default = True)},
    config_settings = {"//command_line_option:compilation_mode": "dbg"},
)

_unshared_debug_test = analysistest.make(
    _debug_test_impl,
    attrs = {"shared": attr.bool(default = False)},
    config_settings = {
        "//command_line_option:compilation_mode": "dbg",
        str(Label("//flutter:share_flavour_modules")): False,
    },
)

def _opt_test_impl(ctx):
    env = analysistest.begin(ctx)
    b = analysistest.target_under_test(env)[_CompareInfo].builds
    for name in ["_app_module_config_dev_macos", "_app_module_config_dev_ios_sim"]:
        asserts.equals(env, b[name].deps_dirs, b[name].module_dirs, "%s: with no module to compile, `module_deps` must be configured as `deps`" % name)
    return analysistest.end(env)

_opt_test = analysistest.make(
    _opt_test_impl,
    config_settings = {"//command_line_option:compilation_mode": "opt"},
)

# What `flutter_android_bundle`'s transition sets for one ABI: the platform (the rest is the caller's).
def _android_platform_impl(_settings, attr):
    return {"//command_line_option:platforms": [attr.platform]}

_android_platform = transition(
    implementation = _android_platform_impl,
    inputs = [],
    outputs = ["//command_line_option:platforms"],
)

_on_android = rule(
    implementation = _on_platform_impl,
    attrs = {
        "probe": attr.label(cfg = _android_platform, providers = [_ProbeInfo]),
        "platform": attr.label(),
    },
)

_ANDROID_PLATFORMS = {
    "arm": "//flutter/platforms:android_arm",
    "arm64": "//flutter/platforms:android_arm64",
    "x64": "//flutter/platforms:android_x64",
}

def _android_debug_test_impl(ctx):
    env = analysistest.begin(ctx)
    b = analysistest.target_under_test(env)[_CompareInfo].builds
    native = str(Label(_NATIVE))
    arm64 = b["_app_module_config_dev_android_arm64"]
    asserts.true(env, len(arm64.kmods) > 0, "the probe's closure must compile modules")
    for abi in ["arm", "x64"]:
        other = b["_app_module_config_dev_android_" + abi]
        asserts.equals(env, arm64.kmods, other.kmods, "the %s build must compile the modules of the arm64 build" % abi)
        asserts.false(env, arm64.deps_dirs[native] == other.deps_dirs[native], "%s: native code must keep the ABI's own platform" % abi)
    return analysistest.end(env)

_android_debug_test = analysistest.make(
    _android_debug_test_impl,
    config_settings = {"//command_line_option:compilation_mode": "dbg"},
)

def _android_opt_test_impl(ctx):
    env = analysistest.begin(ctx)
    b = analysistest.target_under_test(env)[_CompareInfo].builds
    for name, build in b.items():
        asserts.equals(env, build.deps_dirs, build.module_dirs, "%s: with no module to compile, `module_deps` must be configured as `deps`" % name)
    return analysistest.end(env)

_android_opt_test = analysistest.make(
    _android_opt_test_impl,
    config_settings = {"//command_line_option:compilation_mode": "opt"},
)

_APPLE_PLATFORMS = {
    "ios": struct(platform = "@apple_support//platforms:ios_arm64", cpu = "ios_arm64", platform_type = "ios", split_cpu = "arm64", min_os = "15.0"),
    "ios_sim": struct(platform = "@apple_support//platforms:ios_sim_arm64", cpu = "ios_sim_arm64", platform_type = "ios", split_cpu = "sim_arm64", min_os = "15.0"),
    "macos": struct(platform = "@apple_support//platforms:macos_arm64", cpu = "darwin_arm64", platform_type = "macos", split_cpu = "arm64", min_os = "12.0"),
}

def app_module_config_test_suite(name):
    """Fixtures and tests for the two dependency edges of an application.

    Args:
        name: The test suite name.
    """
    flavours = {
        "dev": {"defines": ["A=1"], "flavor": "dev"},
        "prod": {"defines": ["A=2"], "flavor": "prod"},
    }
    builds = []
    for flavour, kwargs in flavours.items():
        probe = "_app_module_config_%s" % flavour
        _app_probe(name = probe, deps = [_PLUGIN], module_deps = [_PLUGIN], tags = ["manual"], **kwargs)
        for platform, p in _APPLE_PLATFORMS.items():
            build = "%s_%s" % (probe, platform)
            _on_platform(
                name = build,
                probe = ":" + probe,
                platform = p.platform,
                cpu = p.cpu,
                platform_type = p.platform_type,
                split_cpu = p.split_cpu,
                min_os = p.min_os,
                tags = ["manual"],
            )
            builds.append(":" + build)
    android = []
    for abi, platform in _ANDROID_PLATFORMS.items():
        build = "_app_module_config_dev_android_" + abi
        _on_android(name = build, probe = ":_app_module_config_dev", platform = platform, tags = ["manual"])
        android.append(":" + build)
    _compare(name = "_app_module_config_android_compare", builds = android, tags = ["manual"])
    _android_debug_test(name = name + "_android_debug_shares_modules", target_under_test = ":_app_module_config_android_compare")
    _android_opt_test(name = name + "_android_opt_one_closure", target_under_test = ":_app_module_config_android_compare")
    _compare(name = "_app_module_config_compare", builds = builds, tags = ["manual"])
    _debug_test(name = name + "_debug_shares_modules", target_under_test = ":_app_module_config_compare")
    _unshared_debug_test(name = name + "_debug_unshared", target_under_test = ":_app_module_config_compare")
    _opt_test(name = name + "_opt_one_closure", target_under_test = ":_app_module_config_compare")
    native.test_suite(name = name, tests = [
        ":" + name + "_debug_shares_modules",
        ":" + name + "_debug_unshared",
        ":" + name + "_opt_one_closure",
        ":" + name + "_android_debug_shares_modules",
        ":" + name + "_android_opt_one_closure",
    ])
