"""Unit tests for the flags a pod of the pinned CocoaPods model is compiled with."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private/apple_model:flags.bzl", "by_configuration", "cc_word", "pod_flags", "swift_language_mode")

visibility(["//flutter/private/apple_model/..."])

def _root(label):
    return "external/" + label.removeprefix("@").partition("//")[0]

def _pod(**overrides):
    pod = {
        "build": {"module_name": "Lib", "swift_version": None},
        "compiler_flags_by_file": {},
        "flags": {"pod": {}, "target": {}, "user": {}},
        "sources": ["Sources/a.m", "Sources/b.c"],
    }
    pod.update(overrides)
    return pod

def _model(**deps):
    own = {"Lib": {"framework": True, "label": "@pin__lib//:Lib", "root": "r"}}
    own.update(deps)
    return {
        "deps": own,
        "project": {
            "*": {"CLANG_CXX_LANGUAGE_STANDARD": "gnu++14", "GCC_C_LANGUAGE_STANDARD": "gnu11"},
            "Debug": {"GCC_PREPROCESSOR_DEFINITIONS": ["POD_CONFIGURATION_DEBUG=1", "DEBUG=1", "$(inherited)"]},
            "Profile": {"GCC_PREPROCESSOR_DEFINITIONS": ["POD_CONFIGURATION_PROFILE=1", "$(inherited)"]},
            "Release": {"GCC_PREPROCESSOR_DEFINITIONS": ["POD_CONFIGURATION_RELEASE=1", "$(inherited)"]},
        },
    }

def _swift_language_mode_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "5", swift_language_mode("5.0"))
    asserts.equals(env, "5", swift_language_mode("5"))
    asserts.equals(env, "5", swift_language_mode("5.9"))
    asserts.equals(env, "4.2", swift_language_mode("4.2"))
    asserts.equals(env, "4", swift_language_mode("4.1"))
    asserts.equals(env, "6", swift_language_mode("6.0.0"))
    asserts.equals(env, None, swift_language_mode("3.2"))
    asserts.equals(env, None, swift_language_mode("five"))
    return unittest.end(env)

_swift_language_mode_test = unittest.make(_swift_language_mode_test_impl)

def _cc_word_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "-DCOCOAPODS=1", cc_word("-DCOCOAPODS=1"))

    # A quoted definition stays one argument with its quotes, past objc_library's tokenizer.
    asserts.equals(env, "'-DLIBRARY_VERSION=\"17.1.0\"'", cc_word("-DLIBRARY_VERSION=\"17.1.0\""))
    asserts.equals(env, "'a b'", cc_word("a b"))
    asserts.equals(env, "'it'\\''s'", cc_word("it's"))
    asserts.equals(env, "''", cc_word(""))

    # `$` stands for itself where Bazel expands Make variables.
    asserts.equals(env, "'-I$$(SRCROOT)/x'", cc_word("-I$(SRCROOT)/x"))
    return unittest.end(env)

_cc_word_test = unittest.make(_cc_word_test_impl)

def _by_configuration_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, ["a"], by_configuration({"Debug": ["a"], "Profile": ["a"], "Release": ["a"]}))
    asserts.equals(env, "select", type(by_configuration({"Debug": ["a"], "Profile": ["a"], "Release": []})))
    return unittest.end(env)

_by_configuration_test = unittest.make(_by_configuration_test_impl)

def _xcode_and_cocoapods_flags_test_impl(ctx):
    env = unittest.begin(ctx)
    flags = pod_flags("Lib", _pod(), _model(), workspace_root = _root)

    # Xcode's own for every file of a pod, then CocoaPods'.
    asserts.equals(env, [
        "-fautolink",
        "-fmodule-name=Lib",
        "-DCOCOAPODS=1",
        "-Iexternal/pin__lib/hdr/Lib/private",
        "-Iexternal/pin__lib/hdr/Lib/private/Lib",
    ], flags.clang)
    asserts.equals(env, ["-DCOCOAPODS", "-Xcc", "-DCOCOAPODS=1"], flags.swift)

    # The Pods project's standards and its definitions per configuration. Without C++ the C
    # standard goes where it reaches the Objective-C files too.
    asserts.equals(env, ["-std=gnu11"], flags.objc_std)
    asserts.equals(env, [], flags.c_std)
    asserts.equals(env, ["-std=gnu++14"], flags.cxx)
    asserts.equals(env, ["POD_CONFIGURATION_DEBUG=1", "DEBUG=1"], flags.configurations["Debug"])
    asserts.equals(env, ["POD_CONFIGURATION_PROFILE=1"], flags.configurations["Profile"])
    asserts.equals(env, ["POD_CONFIGURATION_RELEASE=1"], flags.configurations["Release"])
    asserts.equals(env, ["hdr/Lib/public", "hdr/Lib/public/Lib"], flags.includes)
    asserts.equals(env, [], flags.cannot)
    asserts.equals(env, [], flags.differs)
    return unittest.end(env)

_xcode_and_cocoapods_flags_test = unittest.make(_xcode_and_cocoapods_flags_test_impl)

def _author_settings_test_impl(ctx):
    env = unittest.begin(ctx)
    pod = _pod(
        build = {"module_name": "Lib", "swift_version": "5.9"},
        compiler_flags_by_file = {"-Wno-shorten-64-to-32 -fno-objc-arc": ["Sources/a.m", "Sources/b.c"]},
        flags = {
            "pod": {
                "DEFINES_MODULE": ["YES"],
                "GCC_C_LANGUAGE_STANDARD": ["c99"],
                "GCC_PREPROCESSOR_DEFINITIONS": ["LIBRARY_NAME=\"lib\""],
                "HEADER_SEARCH_PATHS": ["${PODS_TARGET_SRCROOT}/include", "${PODS_ROOT}/Other/inc", "${OBJECT_FILE_DIR_normal}/${NATIVE_ARCH_ACTUAL}"],
                "OTHER_CFLAGS": ["-fno-autolink"],
                "USER_HEADER_SEARCH_PATHS": ["$(PODS_TARGET_SRCROOT)"],
            },
            "target": {"GCC_PREPROCESSOR_DEFINITIONS": ["PERMISSION_CAMERA=1"]},
            "user": {"GCC_PREPROCESSOR_DEFINITIONS": ["USER=1"], "HEADER_SEARCH_PATHS": ["${PODS_ROOT}/Lib/CoreOnly/Sources"]},
        },
        sources = ["Sources/a.m", "Sources/b.c", "Sources/c.swift"],
    )
    flags = pod_flags("Lib", pod, _model(Other = {"framework": True, "label": "@pin__other//:Other", "root": "r/sub"}), workspace_root = _root)
    asserts.equals(env, [
        "-DLIBRARY_NAME=\"lib\"",
        "-Iexternal/pin__lib/r/include",
        "-Iexternal/pin__other/r/sub/inc",
        "-fno-autolink",
        "-iquoteexternal/pin__lib/r",
        "-DPERMISSION_CAMERA=1",
        "-Wno-shorten-64-to-32",
        "-fno-objc-arc",
    ], flags.clang[5:])

    # The pod's own word comes after Xcode's: FirebaseCore turns linker directives off again.
    asserts.true(env, flags.clang.index("-fautolink") < flags.clang.index("-fno-autolink"))
    asserts.equals(env, ["-std=c99"], flags.objc_std)
    asserts.equals(env, [
        "-DCOCOAPODS",
        "-Xcc",
        "-DCOCOAPODS=1",
        "-Xcc",
        "-DLIBRARY_NAME=\"lib\"",
        "-Xcc",
        "-DPERMISSION_CAMERA=1",
        "-swift-version",
        "5",
    ], flags.swift)

    # What the pod tells its users: a search path into itself; its definitions go to the aggregate.
    asserts.equals(env, ["hdr/Lib/public", "hdr/Lib/public/Lib", "r/CoreOnly/Sources"], flags.includes)
    asserts.equals(env, [], flags.cannot)
    return unittest.end(env)

_author_settings_test = unittest.make(_author_settings_test_impl)

def _cannot_and_differs_test_impl(ctx):
    env = unittest.begin(ctx)
    pod = _pod(
        build = {"module_name": "Lib", "swift_version": "3.0"},
        compiler_flags_by_file = {"-fno-objc-arc": ["Sources/a.m"]},
        flags = {
            "pod": {
                "HEADER_SEARCH_PATHS": ["${PODS_ROOT}/Stranger/inc", "$(SRCROOT)/x"],
                "OTHER_LDFLAGS": ["-ObjC"],
            },
            "target": {},
            "user": {"OTHER_LDFLAGS": ["-lz"]},
        },
        sources = ["Sources/a.m", "Sources/b.mm", "Sources/c.swift"],
    )
    flags = pod_flags("Lib", pod, _model(), workspace_root = _root)
    asserts.equals(env, [
        "the search path ${PODS_ROOT}/Stranger/inc names a pod that is not one of its dependencies in the model",
        "the search path $(SRCROOT)/x has a variable these rules do not know",
        "the setting OTHER_LDFLAGS of its podspec (pod_target_xcconfig) is not one these rules map",
        "the setting OTHER_LDFLAGS it gives its users (user_target_xcconfig) is not one these rules map",
        "its podspec gives compiler flags to some files and not to others (compiler_flags per subspec)",
        "its Swift version 3.0 is no language mode of the compiler",
    ], flags.cannot)

    # With C++ in the pod the C standard stays on the C files, and that is said.
    asserts.equals(env, [], flags.objc_std)
    asserts.equals(env, ["-std=gnu11"], flags.c_std)
    asserts.equals(env, ["the C standard -std=gnu11 does not reach the Objective-C files of a pod with C++"], flags.differs)
    return unittest.end(env)

_cannot_and_differs_test = unittest.make(_cannot_and_differs_test_impl)

def flags_test_suite(name):
    """Declares the suite: one `small` test target per test.

    Args:
        name: The suite's name.
    """
    unittest.suite(
        name,
        *[partial.make(test, size = "small") for test in [
            _swift_language_mode_test,
            _cc_word_test,
            _by_configuration_test,
            _xcode_and_cocoapods_flags_test,
            _author_settings_test,
            _cannot_and_differs_test,
        ]]
    )
