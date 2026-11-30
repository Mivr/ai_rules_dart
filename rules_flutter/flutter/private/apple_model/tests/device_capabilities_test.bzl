"""Analysis tests for `UIRequiredDeviceCapabilities` in the Info.plist of a `flutter_ios_app`: a device build's base plist gets the key where the app does not declare it, a simulator build's does not."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//flutter/private:ios_app.bzl", "flutter_ios_app")

visibility(["//flutter/private/apple_model/..."])

_RUNNER = "@rules_flutter//flutter/private/runners/ios:"

def _on(platform, compilation_mode):
    return {
        "//command_line_option:compilation_mode": compilation_mode,
        "//command_line_option:platforms": [str(Label(platform))],
    }

def _plist_impl(ctx):
    return [DefaultInfo(files = depset([ctx.file.plist]))]

_plist = rule(
    doc = "Stands for `ios_application`'s `infoplists`: the plist a label resolves to, a source file included.",
    implementation = _plist_impl,
    attrs = {"plist": attr.label(allow_single_file = True, mandatory = True, doc = "The plist.")},
)

_DEVICE = _on("@apple_support//platforms:ios_arm64", "opt")
_SIMULATOR = _on("@apple_support//platforms:ios_sim_arm64", "dbg")
_DEVICE_DEBUG = _on("@apple_support//platforms:ios_arm64", "dbg")

def _base_test(device):
    def _impl(ctx):
        env = analysistest.begin(ctx)
        files = analysistest.target_under_test(env)[DefaultInfo].files.to_list()
        asserts.equals(env, 1, len(files))
        if device:
            asserts.true(env, files[0].path.endswith("_info_plist_device/Info.plist"), "the device base is the merged plist, got " + files[0].path)
        else:
            asserts.true(env, files[0].path.endswith("flutter/private/runners/ios/Info.plist"), "the simulator base is the app's plist, got " + files[0].path)
        return analysistest.end(env)

    return _impl

def _merge_args(env):
    actions = [a for a in analysistest.target_actions(env) if a.mnemonic == "FlutterPlistMerge"]
    asserts.equals(env, 1, len(actions))
    return actions[0].argv

def _device_merge_impl(ctx):
    env = analysistest.begin(ctx)
    argv = _merge_args(env)
    mode = argv[argv.index("--mode") + 1]
    asserts.equals(env, "add-absent", mode)
    addition = argv[argv.index("--addition") + 1]
    asserts.true(env, addition.endswith("_DeviceCapabilities.plist"), "the addition is the one-key plist, got " + addition)
    asserts.true(env, argv[argv.index("--base") + 1].endswith("flutter/private/runners/ios/Info.plist"), "the base is the app's plist")
    return analysistest.end(env)

def _dev_merge_test(device):
    def _impl(ctx):
        env = analysistest.begin(ctx)
        argv = _merge_args(env)
        base = argv[argv.index("--base") + 1]
        if device:
            asserts.true(env, base.endswith("_info_plist_device/Info.plist"), "a debug device build merges the VM service keys into the device base, got " + base)
        else:
            asserts.true(env, base.endswith("flutter/private/runners/ios/Info.plist"), "a simulator build merges them into the app's plist, got " + base)
        asserts.equals(env, "supplement", argv[argv.index("--mode") + 1])
        return analysistest.end(env)

    return _impl

def _capabilities_file_impl(ctx):
    env = analysistest.begin(ctx)
    actions = [a for a in analysistest.target_actions(env) if a.mnemonic == "FileWrite"]
    asserts.equals(env, 1, len(actions))
    for part in ["<key>UIRequiredDeviceCapabilities</key>", "<array><string>arm64</string></array>"]:
        asserts.true(env, part in actions[0].content, "the one-key plist holds " + part)
    return analysistest.end(env)

_base_device_test = analysistest.make(_base_test(True), config_settings = _DEVICE)
_base_simulator_test = analysistest.make(_base_test(False), config_settings = _SIMULATOR)
_device_merge_test = analysistest.make(_device_merge_impl, config_settings = _DEVICE)
_dev_device_test = analysistest.make(_dev_merge_test(True), config_settings = _DEVICE_DEBUG)
_dev_simulator_test = analysistest.make(_dev_merge_test(False), config_settings = _SIMULATOR)
_capabilities_file_test = analysistest.make(_capabilities_file_impl, config_settings = _DEVICE)

def device_capabilities_test_suite(name):
    """The tests over one `flutter_ios_app` fixture, on a device and on the simulator.

    Args:
      name: The suite's name; the fixture and every test derive from it.
    """
    app = name + "_app"
    flutter_ios_app(
        name = app,
        application = ":unused",
        bundle_id = "dev.rdf.capabilities",
        srcs = [_RUNNER + "AppDelegate.swift", _RUNNER + "SceneDelegate.swift"],
        info_plist = _RUNNER + "Info.plist",
        launch_storyboard = _RUNNER + "Base.lproj/LaunchScreen.storyboard",
        app_icons = [],
        entitlements = False,
        tags = ["manual"],
    )
    base = name + "_base_plist"
    _plist(name = base, plist = ":__%s_info_plist_base" % app, tags = ["manual"])
    base = ":" + base
    tests = {
        "_release_device_base": (_base_device_test, base),
        "_simulator_base": (_base_simulator_test, base),
        "_device_merge": (_device_merge_test, ":__%s_info_plist_device" % app),
        "_debug_device_dev_plist": (_dev_device_test, ":__%s_info_plist_dev" % app),
        "_simulator_dev_plist": (_dev_simulator_test, ":__%s_info_plist_dev" % app),
        "_capabilities_file": (_capabilities_file_test, ":__%s_device_capabilities" % app),
    }
    for suffix, (rule, target) in tests.items():
        rule(name = name + suffix, target_under_test = target)
    native.test_suite(name = name, tests = [":" + name + suffix for suffix in tests])
