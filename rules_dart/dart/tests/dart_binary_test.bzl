"""Unit tests for dart_binary.bzl helpers and rule kinds."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//dart:defs.bzl", "dart_binary")
load("//dart:providers.bzl", "DartCompileInfo", "DartTestRunnerSnapshotInfo")
load("//dart/private:dart_binary.bzl", "binary_output_basename", "is_tool_bin_path")
load("//dart/private:dart_compile.bzl", "compile_quiet_flags", "get_compilation_mode_flags")
load("//dart/private:dart_test.bzl", "dart_test_kernel")
load("//dart/private:dart_test_runner.bzl", "dart_test_runner_snapshot")

visibility(["//dart/..."])

_RuleKindInfo = provider(
    doc = "Records `ctx.rule.kind` for `target_under_test`.",
    fields = {"kind": "str: The Bazel rule kind name (`ctx.rule.kind`)."},
)

def _rule_kind_aspect_impl(_target, ctx):
    return [_RuleKindInfo(kind = ctx.rule.kind)]

_rule_kind_aspect = aspect(
    implementation = _rule_kind_aspect_impl,
)

def _rule_kind_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    asserts.equals(env, ctx.attr.expected_kind, target[_RuleKindInfo].kind)
    if DartCompileInfo in target:
        asserts.true(
            env,
            bool(target[DartCompileInfo].sdk_version),
            "DartCompileInfo.sdk_version must be populated",
        )
    return analysistest.end(env)

_rule_kind_test = analysistest.make(
    _rule_kind_test_impl,
    attrs = {
        "expected_kind": attr.string(mandatory = True),
    },
    extra_target_under_test_aspects = [_rule_kind_aspect],
)

def _exe_gets_dot_exe_on_windows_test_impl(ctx):
    # Regression: a dart_binary's native executable must be named `<name>.exe`
    # on Windows. Otherwise the output is a bare `app`, and a consumer's
    # runfiles lookup for `app.exe` (the conventional Windows name) misses and
    # falls through to a non-existent path — so the exe can't be located/run.
    env = unittest.begin(ctx)
    asserts.equals(env, "app.exe", binary_output_basename("app", "exe", True))
    return unittest.end(env)

def _exe_bare_off_windows_test_impl(ctx):
    # Off Windows, a native executable has no extension.
    env = unittest.begin(ctx)
    asserts.equals(env, "app", binary_output_basename("app", "exe", False))
    return unittest.end(env)

def _snapshot_modes_fixed_extensions_test_impl(ctx):
    # Snapshot modes aren't native executables; their extensions don't vary by
    # platform (no `.exe` even on Windows).
    env = unittest.begin(ctx)
    asserts.equals(env, "app.aot", binary_output_basename("app", "aot-snapshot", True))
    asserts.equals(env, "app.dill", binary_output_basename("app", "kernel", True))
    asserts.equals(env, "app.jit", binary_output_basename("app", "jit-snapshot", True))
    asserts.equals(env, "app.aot", binary_output_basename("app", "aot-snapshot", False))
    return unittest.end(env)

def _exec_bin_path_test_impl(ctx):
    """Regression: exec output roots are tool configurations, ordinary roots are not.

    The rule once asked Bazel for its private tool-configuration check, which
    Bazel 9.0.0 rejects at analysis. The exec decision now reads the output root
    name. Each failure message names the path that was misclassified, and the
    paths are plain strings, so no host OS matters.
    """
    env = unittest.begin(ctx)
    for path in [
        "bazel-out/k8-opt-exec-2B5C4A8F/bin",
        "bazel-out/darwin-fastbuild-exec-0123456789/bin",
    ]:
        asserts.true(env, is_tool_bin_path(path), "exec output path not classified as a tool configuration: %s" % path)
    for path in [
        "bazel-out/k8-opt/bin",
        "bazel-out/darwin-fastbuild/bin",
    ]:
        asserts.false(env, is_tool_bin_path(path), "ordinary output path classified as a tool configuration: %s" % path)
    return unittest.end(env)

def _aot_modes_compile_quietly_test_impl(ctx):
    # Regression: `dart compile exe|aot-snapshot` prints `Generated: <path>` on
    # stdout, and Bazel echoes any action output, so every build that compiled
    # a dart_binary showed a sandbox path. The other modes have no flag that
    # silences them.
    env = unittest.begin(ctx)
    asserts.equals(env, ["--verbosity=error"], compile_quiet_flags("exe"))
    asserts.equals(env, ["--verbosity=error"], compile_quiet_flags("aot-snapshot"))
    asserts.equals(env, [], compile_quiet_flags("kernel"))
    asserts.equals(env, [], compile_quiet_flags("jit-snapshot"))
    return unittest.end(env)

def _kernel_launcher_binary_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    default_exe = target[DefaultInfo].files_to_run.executable
    compile_info = target[DartCompileInfo]
    asserts.false(
        env,
        default_exe.basename.endswith(".dill"),
        "DefaultInfo.executable is the native launcher, not the .dill kernel",
    )
    asserts.equals(
        env,
        target.label.name + ".dill",
        compile_info.executable.basename,
        "DartCompileInfo.executable remains the .dill kernel for worker actions",
    )
    asserts.equals(env, "kernel", compile_info.compile_mode)
    asserts.true(
        env,
        RunEnvironmentInfo in target and
        target[RunEnvironmentInfo].environment.get("RULES_DART_KERNEL_CONFIG", "").endswith("/%s.kernel_launcher.json" % target.label.name),
        "RunEnvironmentInfo sets RULES_DART_KERNEL_CONFIG",
    )
    return analysistest.end(env)

_kernel_launcher_binary_test = analysistest.make(_kernel_launcher_binary_test_impl)

def _snapshot_launcher_binary_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    default_exe = target[DefaultInfo].files_to_run.executable
    default_names = [f.basename for f in target[DefaultInfo].files.to_list()]
    snapshot_names = [f.basename for f in target[OutputGroupInfo].snapshot.to_list()]
    asserts.true(
        env,
        default_exe.basename.endswith(".sh") or default_exe.basename.endswith(".bat"),
        "DefaultInfo.executable is the .sh or .bat snapshot launcher, got %s" % default_exe.basename,
    )
    asserts.true(
        env,
        ctx.attr.expected_snapshot in default_names,
        "DefaultInfo.files keeps the raw snapshot %s, got %s" % (ctx.attr.expected_snapshot, default_names),
    )
    asserts.equals(
        env,
        [ctx.attr.expected_snapshot],
        snapshot_names,
        "the snapshot output group exposes the raw snapshot",
    )
    asserts.equals(env, ctx.attr.expected_mode, target[DartCompileInfo].compile_mode)
    return analysistest.end(env)

_snapshot_launcher_binary_test = analysistest.make(
    _snapshot_launcher_binary_test_impl,
    attrs = {
        "expected_snapshot": attr.string(mandatory = True),
        "expected_mode": attr.string(mandatory = True),
    },
)

def _split_debug_info_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    groups = target[OutputGroupInfo]
    asserts.true(env, hasattr(groups, "debug_info"), "split_debug_info declares a debug_info group")
    debug = groups.debug_info.to_list()
    asserts.equals(env, 1, len(debug), "the debug_info group holds one symbols file")
    asserts.true(env, debug[0].basename.endswith(".debug"), "the symbols file is named <name>.debug")
    asserts.true(
        env,
        debug[0] in target[DefaultInfo].files.to_list(),
        "DefaultInfo.files carries the split symbols file",
    )
    return analysistest.end(env)

_split_debug_info_test = analysistest.make(_split_debug_info_test_impl)

def _split_debug_info_failure_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "compile_mode")
    return analysistest.end(env)

_split_debug_info_failure_test = analysistest.make(
    _split_debug_info_failure_test_impl,
    expect_failure = True,
)

def _script_action_packages_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    actions = analysistest.target_actions(env)
    if DartTestRunnerSnapshotInfo in target and target[DartTestRunnerSnapshotInfo].snapshot == None:
        asserts.equals(env, 0, len(actions), "unbuilt dart_test_runner_snapshot must register no actions")
        return analysistest.end(env)
    matching = [
        a
        for a in actions
        if a.mnemonic != "DartImportCheck" and a.argv and any([arg.endswith(".dart") for arg in a.argv[1:]])
    ]
    asserts.true(
        env,
        len(matching) >= 1,
        "expected at least one SDK .dart script action, got %s" % [a.mnemonic for a in actions],
    )
    for action in matching:
        asserts.true(
            env,
            "HOME" in action.env or "USERPROFILE" in action.env,
            "%s action must set writable_home_env, got env=%s" % (action.mnemonic, action.env),
        )
        pkg_indices = [i for i, a in enumerate(action.argv) if a.startswith("--packages=")]
        script_indices = [i for i, a in enumerate(action.argv) if i > 0 and a.endswith(".dart")]
        asserts.true(
            env,
            len(pkg_indices) >= 1 and len(script_indices) >= 1 and pkg_indices[0] < script_indices[0],
            "%s action must pass --packages=<file> before .dart script in argv=%s" % (action.mnemonic, action.argv),
        )
        pkg_path = action.argv[pkg_indices[0]][len("--packages="):]
        input_paths = [f.path for f in action.inputs.to_list()]
        asserts.true(
            env,
            pkg_path in input_paths,
            "--packages file %s must be a declared input of %s" % (pkg_path, action.mnemonic),
        )
    return analysistest.end(env)

_script_action_packages_test = analysistest.make(_script_action_packages_test_impl)

_exe_windows_test = unittest.make(_exe_gets_dot_exe_on_windows_test_impl)
_exe_other_test = unittest.make(_exe_bare_off_windows_test_impl)
_snapshot_test = unittest.make(_snapshot_modes_fixed_extensions_test_impl)
_quiet_test = unittest.make(_aot_modes_compile_quietly_test_impl)
_exec_bin_path_test = unittest.make(_exec_bin_path_test_impl)

def _auto_mode_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    info = target[DartCompileInfo]
    asserts.equals(env, ctx.attr.expected_mode, info.compile_mode)

    # A native `exe` takes the platform's `.exe` suffix on Windows.
    names = [ctx.attr.expected_basename] + ([ctx.attr.expected_basename + ".exe"] if ctx.attr.expected_mode == "exe" else [])
    asserts.true(env, info.executable.basename in names, "output %s, want one of %s" % (info.executable.basename, names))

    # What `bazel run` starts must be runnable: a kernel-resolved `auto` binary
    # carries the native launcher without `launcher = True`, never the `.dill`.
    run_name = target[DefaultInfo].files_to_run.executable.basename
    asserts.true(env, run_name in (target.label.name, target.label.name + ".exe"), "DefaultInfo.executable is %s, want the target's own name" % run_name)
    return analysistest.end(env)

_AUTO_MODE_ATTRS = {
    "expected_basename": attr.string(mandatory = True),
    "expected_mode": attr.string(mandatory = True),
}

def _auto_mode_rule(setting, compilation_mode):
    return analysistest.make(
        _auto_mode_test_impl,
        attrs = _AUTO_MODE_ATTRS,
        config_settings = {
            "//command_line_option:compilation_mode": compilation_mode,
            str(Label("//dart:auto_binary_mode")): setting,
        },
    )

def _auto_default_rule(compilation_mode):
    # No `auto_binary_mode` entry: the setting holds its default.
    return analysistest.make(
        _auto_mode_test_impl,
        attrs = _AUTO_MODE_ATTRS,
        config_settings = {"//command_line_option:compilation_mode": compilation_mode},
    )

_auto_default_fastbuild_test = _auto_default_rule("fastbuild")
_auto_default_dbg_test = _auto_default_rule("dbg")
_auto_default_opt_test = _auto_default_rule("opt")
_auto_exe_fastbuild_test = _auto_mode_rule("exe", "fastbuild")
_auto_exe_opt_test = _auto_mode_rule("exe", "opt")
_auto_kernel_fastbuild_test = _auto_mode_rule("kernel", "fastbuild")
_auto_kernel_opt_test = _auto_mode_rule("kernel", "opt")

_AUTO_MODE_RULES = {
    ("exe", "fastbuild"): _auto_exe_fastbuild_test,
    ("exe", "opt"): _auto_exe_opt_test,
    ("kernel", "fastbuild"): _auto_kernel_fastbuild_test,
    ("kernel", "opt"): _auto_kernel_opt_test,
}

def _auto_mode_failure_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "`dart_compile_flags` entry `--obfuscate` cannot be given to a kernel module compile")
    return analysistest.end(env)

_auto_mode_failure_test = analysistest.make(
    _auto_mode_failure_test_impl,
    expect_failure = True,
    config_settings = {str(Label("//dart:auto_binary_mode")): "kernel"},
)

def _auto_mode_tests():
    dart_binary(
        name = "auto_mode_fixture",
        compile_mode = "auto",
        main = "//dart/private/tools:noop.dart",
        tags = ["manual"],
    )

    # `launcher = False` is the attribute's default and is not an error: an
    # `auto` binary that resolves to `kernel` carries the launcher whatever it
    # says, because without it `bazel run` would execute the `.dill`.
    dart_binary(
        name = "auto_mode_no_launcher_fixture",
        compile_mode = "auto",
        launcher = False,
        main = "//dart/private/tools:noop.dart",
        tags = ["manual"],
    )
    dart_binary(
        name = "auto_mode_flags_fixture",
        compile_mode = "auto",
        dart_compile_flags = ["--obfuscate"],
        main = "//dart/private/tools:noop.dart",
        tags = ["manual"],
    )

    # `auto` is `kernel` only when the setting is `kernel` and the compilation mode is not `opt`.
    for setting, compilation_mode, mode, suffix in [
        ("exe", "fastbuild", "exe", ""),
        ("exe", "opt", "exe", ""),
        ("kernel", "fastbuild", "kernel", ".dill"),
        ("kernel", "opt", "exe", ""),
    ]:
        _AUTO_MODE_RULES[(setting, compilation_mode)](
            name = "dart_binary_auto_%s_%s_test" % (setting, compilation_mode),
            size = "small",
            expected_basename = "auto_mode_fixture" + suffix,
            expected_mode = mode,
            target_under_test = ":auto_mode_fixture",
        )

    # The setting's default is `kernel`: an `auto` binary is a kernel outside `opt`.
    for compilation_mode, rule, mode, suffix in [
        ("fastbuild", _auto_default_fastbuild_test, "kernel", ".dill"),
        ("dbg", _auto_default_dbg_test, "kernel", ".dill"),
        ("opt", _auto_default_opt_test, "exe", ""),
    ]:
        rule(
            name = "dart_binary_auto_default_%s_test" % compilation_mode,
            size = "small",
            expected_basename = "auto_mode_fixture" + suffix,
            expected_mode = mode,
            target_under_test = ":auto_mode_fixture",
        )
    _auto_default_fastbuild_test(
        name = "dart_binary_auto_launcher_false_test",
        size = "small",
        expected_basename = "auto_mode_no_launcher_fixture.dill",
        expected_mode = "kernel",
        target_under_test = ":auto_mode_no_launcher_fixture",
    )
    _auto_mode_failure_test(
        name = "dart_binary_auto_kernel_refusal_test",
        size = "small",
        target_under_test = ":auto_mode_flags_fixture",
    )

def _aot_mode_flags_test_impl(ctx):
    # Only `fastbuild` skips `gen_snapshot`'s inlining (DEV-12); `-c opt` keeps
    # its action keys, and the modes that run no `gen_snapshot` get nothing.
    env = unittest.begin(ctx)
    skip = ["--extra-gen-snapshot-options=--inlining_depth_threshold=0"]
    opt = ["--extra-gen-snapshot-options=--optimization_level=2"]

    def flags(bazel_mode, compile_mode):
        return get_compilation_mode_flags(struct(var = {"COMPILATION_MODE": bazel_mode}), compile_mode)

    for mode in ("exe", "aot-snapshot"):
        asserts.equals(env, skip, flags("fastbuild", mode))
        asserts.equals(env, opt, flags("opt", mode))
        asserts.equals(env, ["--enable-asserts"], flags("dbg", mode))
    for mode in ("kernel", "jit-snapshot"):
        asserts.equals(env, [], flags("fastbuild", mode))
        asserts.equals(env, [], flags("opt", mode))
    return unittest.end(env)

_aot_mode_flags_test = unittest.make(_aot_mode_flags_test_impl)

def dart_binary_test_suite(name):
    """Registers the dart_binary.bzl helper unit tests.

    Args:
      name: Aggregating `test_suite` target name.
    """
    _auto_mode_tests()
    _exe_windows_test(name = "dart_binary_exe_windows_test", size = "small")
    _exe_other_test(name = "dart_binary_exe_other_test", size = "small")
    _snapshot_test(name = "dart_binary_snapshot_test", size = "small")
    _quiet_test(name = "dart_binary_quiet_test", size = "small")
    _aot_mode_flags_test(name = "dart_binary_aot_mode_flags_test", size = "small")
    _exec_bin_path_test(name = "dart_binary_exec_bin_path_test", size = "small")
    _rule_kind_test(
        name = "dart_binary_exe_rule_kind_test",
        size = "small",
        expected_kind = "dart_binary",
        target_under_test = "//dart/private/tools:noop",
    )
    _rule_kind_test(
        name = "dart_binary_modular_kernel_rule_kind_test",
        size = "small",
        expected_kind = "dart_binary",
        target_under_test = "//dart/tests/legacy_mixin_fixture:app_modular",
    )
    _rule_kind_test(
        name = "dart_binary_whole_kernel_rule_kind_test",
        size = "small",
        expected_kind = "dart_binary",
        target_under_test = "//dart/tests/legacy_mixin_fixture:app_whole",
    )
    _rule_kind_test(
        name = "dart_test_rule_kind_test",
        size = "small",
        expected_kind = "dart_test",
        target_under_test = "//dart/tests/legacy_mixin_fixture:legacy_mixin_test",
    )
    dart_binary(
        name = "kernel_launcher_fixture",
        compile_mode = "kernel",
        launcher = True,
        main = "//dart/private/tools:noop.dart",
        tags = ["manual"],
    )
    _kernel_launcher_binary_test(
        name = "dart_binary_kernel_launcher_test",
        size = "small",
        target_under_test = ":kernel_launcher_fixture",
    )
    dart_binary(
        name = "jit_snapshot_fixture",
        compile_mode = "jit-snapshot",
        main = "//dart/private/tools:noop.dart",
        tags = ["manual"],
    )
    dart_binary(
        name = "split_debug_aot_fixture",
        compile_mode = "aot-snapshot",
        main = "//dart/private/tools:noop.dart",
        tags = ["manual"],
    )
    dart_binary(
        name = "split_debug_exe_fixture",
        main = "//dart/private/tools:noop.dart",
        split_debug_info = True,
        tags = ["manual"],
    )
    dart_binary(
        name = "split_debug_kernel_fixture",
        compile_mode = "kernel",
        main = "//dart/private/tools:noop.dart",
        split_debug_info = True,
        tags = ["manual"],
    )
    dart_binary(
        name = "split_debug_jit_fixture",
        compile_mode = "jit-snapshot",
        main = "//dart/private/tools:noop.dart",
        split_debug_info = True,
        tags = ["manual"],
    )
    _snapshot_launcher_binary_test(
        name = "dart_binary_aot_launcher_test",
        size = "small",
        expected_mode = "aot-snapshot",
        expected_snapshot = "split_debug_aot_fixture.aot",
        target_under_test = ":split_debug_aot_fixture",
    )
    _snapshot_launcher_binary_test(
        name = "dart_binary_jit_launcher_test",
        size = "small",
        expected_mode = "jit-snapshot",
        expected_snapshot = "jit_snapshot_fixture.jit",
        target_under_test = ":jit_snapshot_fixture",
    )
    _split_debug_info_test(
        name = "dart_binary_split_debug_info_test",
        size = "small",
        target_under_test = ":split_debug_exe_fixture",
    )
    _split_debug_info_failure_test(
        name = "dart_binary_split_debug_kernel_failure_test",
        size = "small",
        target_under_test = ":split_debug_kernel_fixture",
    )
    _split_debug_info_failure_test(
        name = "dart_binary_split_debug_jit_failure_test",
        size = "small",
        target_under_test = ":split_debug_jit_fixture",
    )
    _script_action_packages_test(
        name = "dart_jit_snapshot_packages_test",
        size = "small",
        target_under_test = ":jit_snapshot_fixture",
    )
    dart_binary(
        name = "kernel_wrapper_source_fixture",
        compile_mode = "jit-snapshot",
        main = "//dart/private/tools:noop.dart",
        tags = ["manual"],
    )
    _script_action_packages_test(
        name = "dart_kernel_wrapper_packages_test",
        size = "small",
        # The wrapper's `gen_kernel` step runs from source in `jit-snapshot`
        # mode only: `exe` and `aot-snapshot` run its AOT snapshot.
        target_under_test = ":kernel_wrapper_source_fixture",
    )
    dart_test_kernel(
        name = "test_runner_training_fixture",
        main = "//dart/private/tools:noop.dart",
        tags = ["manual"],
    )
    dart_test_runner_snapshot(
        name = "test_runner_snapshot_fixture",
        runner = "//dart/private/tools:analyze_runner",
        tags = ["manual"],
        training = ":test_runner_training_fixture",
    )
    _script_action_packages_test(
        name = "dart_test_runner_snapshot_packages_test",
        size = "small",
        target_under_test = ":test_runner_snapshot_fixture",
    )
    native.test_suite(
        name = name,
        tests = [
            ":dart_binary_auto_default_dbg_test",
            ":dart_binary_auto_default_fastbuild_test",
            ":dart_binary_auto_default_opt_test",
            ":dart_binary_auto_exe_fastbuild_test",
            ":dart_binary_auto_launcher_false_test",
            ":dart_binary_auto_exe_opt_test",
            ":dart_binary_auto_kernel_fastbuild_test",
            ":dart_binary_auto_kernel_opt_test",
            ":dart_binary_auto_kernel_refusal_test",
            ":dart_binary_exe_windows_test",
            ":dart_binary_exe_other_test",
            ":dart_binary_snapshot_test",
            ":dart_binary_quiet_test",
            ":dart_binary_aot_mode_flags_test",
            ":dart_binary_exec_bin_path_test",
            ":dart_binary_exe_rule_kind_test",
            ":dart_binary_modular_kernel_rule_kind_test",
            ":dart_binary_whole_kernel_rule_kind_test",
            ":dart_test_rule_kind_test",
            ":dart_binary_kernel_launcher_test",
            ":dart_binary_aot_launcher_test",
            ":dart_binary_jit_launcher_test",
            ":dart_binary_split_debug_info_test",
            ":dart_binary_split_debug_kernel_failure_test",
            ":dart_binary_split_debug_jit_failure_test",
            ":dart_jit_snapshot_packages_test",
            ":dart_kernel_wrapper_packages_test",
            ":dart_test_runner_snapshot_packages_test",
        ],
    )
