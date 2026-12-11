"""This module implements the Dart SDK toolchain rule."""

load("//dart:providers.bzl", "DartCompileInfo")
load("//dart/private:build_settings.bzl", "tool_reset")
load(
    "//dart/private:module_compiler.bzl",
    _dart_module_compiler = "dart_module_compiler",
    _module_compiler_sources = "module_compiler_sources",
)
load("//dart/private:module_compiler_versions.bzl", "module_compiler_sources_label")
load("//dart/private:prebuilt_tools.bzl", "prebuilt_tool_labels")

visibility("public")

# Loaded by the repository that holds a pinned source closure (see
# `//dart/private:module_compiler_repo.bzl`).
module_compiler_sources = _module_compiler_sources

DartSdkInfo = provider(
    doc = "Information about the Dart SDK provided by the toolchain.",
    fields = {
        "dart": "File: The `dart` executable.",
        "sdk_root": "Target: The root directory of the SDK, containing `lib/` and `bin/`.",
        "version": "str: The SDK version string (e.g. `3.14.1`).",
        "tool_files": "depset[File]: All files needed to run the SDK. Pass as a `transitive` entry to action inputs / `ctx.runfiles(transitive_files = ...)`; flatten only to inspect paths.",
        "compile_files": "depset[File]: The SDK files `dart compile`, `gen_kernel` and `dart format` read. A subset of `tool_files`; equal to it when the toolchain names none.",
        "runtime_files": "depset[File]: The SDK files a test needs at run time to run a compiled kernel. A subset of `tool_files`; equal to it when the toolchain names none.",
        "analyze_files": "depset[File]: The SDK files `dart analyze`, `dart fix` and the analyzer-summary tool read: the launcher, the analysis snapshots and the SDK's `lib/` sources. A subset of `tool_files`; equal to it when the toolchain names none.",
        "target_os": "str: Cross-compilation target OS (`macos`, `linux`, `windows`), or empty for native.",
        "target_arch": "str: Cross-compilation target architecture (`x64`, `arm64`, `riscv64`, `arm`), or empty for native.",
        "cross_gen_snapshot": "File or None: Pinned host-to-target `gen_snapshot` binary for cross-compilation (`target_os`/`target_arch`), or `None` for native.",
        "cross_dartaotruntime": "File or None: Pinned target `dartaotruntime` binary for cross-compilation (`target_os`/`target_arch`), or `None` for native.",
        "patched_gen_kernel": "File or None: The `gen_kernel` AOT snapshot with comma-splitting disabled, or `None` when the SDK names no `gen_kernel` snapshot. One action per SDK, like `patched_kernel_worker`.",
        "kernel_module_files": "struct or None: The `compile_files` a modular kernel compile and link run from, found once per toolchain: `dartvm`, `dartaotruntime` and `platform_dill` (`vm_platform_strong.dill`). The last two are `None` when the SDK lacks either. Optional: a `DartSdkInfo` without it has the files searched for in `compile_files` instead.",
        "module_compiler": "File or None: the module compiler of this SDK (`//dart/private/tools:module_compiler.dart`), an AOT snapshot built from the SDK tag's own front end and run by this SDK's `dartaotruntime`. `None` when the toolchain names no `module_compiler`: the SDK version has no pinned source closure, and no kernel module can be compiled with it.",
        "prebuilt_tools": "dict[str, Target]: A release's prebuilt AOT snapshots of rules_dart's tools, built by this SDK, by tool name (see `//dart/private:prebuilt_tools.bzl`). Empty when the release has none for this SDK's version and host. Optional: a `DartSdkInfo` without it builds every tool from source.",
    },
)

_SUPPORTED_CROSS_TARGET_PAIRS = {
    ("linux", "x64"): True,
    ("linux", "arm64"): True,
    ("linux", "riscv64"): True,
    ("linux", "arm"): True,
}

def _sdk_dartvm_file(tool_files):
    """Returns the SDK's `dartvm` File in the full SDK set, or None.

    Args:
      tool_files: Depset of every file in the SDK (`sdk_root`).

    Returns:
      The `dartvm` (or `dartvm.exe`) File, or None for an SDK layout without
      one, where `bin/dart` is the VM itself.
    """
    for f in tool_files.to_list():
        if f.basename in ("dartvm", "dartvm.exe"):
            return f
    return None

def _subset_with_dartvm(subset, dartvm):
    """Returns `subset` carrying `dartvm`, for an action that runs the launcher.

    The `dart` launcher finds its sibling `dartvm` by following its own path,
    so an action that runs the launcher reads `dartvm` whether or not the
    subset it declares names it. Carrying the file keeps that read declared.

    Args:
      subset: A depset of SDK files (one of the toolchain's subsets).
      dartvm: The SDK's `dartvm` File, from `_sdk_dartvm_file`.

    Returns:
      `subset` unchanged when it already holds the file, else the union.
    """
    for f in subset.to_list():
        if f == dartvm:
            return subset
    return depset(direct = [dartvm], transitive = [subset])

def _kernel_module_files(dart, compile_files):
    """Finds the SDK files a modular kernel compile runs from, once per toolchain.

    The same search `find_kernel_module_tools` makes when a `DartSdkInfo`
    carries no `kernel_module_files`: each file by its exact path under the
    SDK root, within the compile subset, so every file found is already an
    input of the action that runs it.

    Args:
      dart: The SDK's `dart` File.
      compile_files: The toolchain's final `compile_files` depset.

    Returns:
      `struct(dartvm, dartaotruntime, platform_dill)`. When either of the
      last two is missing, both are `None`.
    """
    sdk_root = dart.path
    for suffix in ("/bin/dart", "/bin/dart.exe"):
        if sdk_root.endswith(suffix):
            sdk_root = sdk_root[:-len(suffix)]
            break
    dartvm_paths = [
        sdk_root + "/bin/dartvm",
        sdk_root + "/bin/dartvm.exe",
    ]
    wanted = {
        "dartaotruntime": [sdk_root + "/bin/dartaotruntime", sdk_root + "/bin/dartaotruntime.exe"],
        "platform_dill": [sdk_root + "/lib/_internal/vm_platform_strong.dill"],
    }
    dartvm = None
    found = {}
    for f in compile_files.to_list():
        if f.path in dartvm_paths:
            dartvm = f
        for key, paths in wanted.items():
            if f.path in paths:
                found[key] = f
    if len(found) != len(wanted):
        found = {}
    return struct(
        dartvm = dartvm,
        dartaotruntime = found.get("dartaotruntime"),
        platform_dill = found.get("platform_dill"),
    )

def _patched_snapshot(ctx, sdk_files, dart, snapshot_suffix, out_name, kind):
    """Declares the comma-patch action for one SDK AOT snapshot, or None.

    The patched snapshot is a declared action output (the SDK snapshot in,
    the patched copy out), so every compile of this SDK that passes a
    comma-containing `-D` value takes the same file as a tool input, and the
    patch runs once per SDK instead of once per compile process. The action
    executes only when a compile needs its output: builds without comma
    defines never run it and never fail for it. When the snapshot matches no
    known pattern, the action fails loudly, so a comma-containing compile of
    this SDK fails with the patch tool's error instead of silently splitting
    the value.

    Args:
      ctx: The `dart_toolchain` rule context.
      sdk_files: Depset of the full SDK file set (`sdk_root`) to search for
          the snapshot and the `dartvm` runner. The snapshot is found wherever
          the SDK carries it, and the runner wherever the launcher's sibling
          lookup would find it, so a subset that omits either still yields a
          declared action.
      dart: The SDK's `dart` File, which runs the patch tool from source when
          the SDK names no `dartvm`.
      snapshot_suffix: The `bin/snapshots/...` suffix naming the snapshot.
      out_name: The basename of the declared patched output.
      kind: The snapshot kind for the patch tool's diagnostics.

    Returns:
      The declared patched File, or None when the SDK names no such snapshot.
    """
    snapshot = None
    for f in sdk_files.to_list():
        if snapshot == None and f.path.endswith("/" + snapshot_suffix):
            snapshot = f
    if snapshot == None:
        return None

    # The patch tool is Dart source, and both `dart` and `dartvm` run it. The
    # `dart` launcher finds its sibling `dartvm` by following its own path,
    # which works only when the sandbox lays the SDK out as siblings: under
    # remote execution (and the referee's twin) the launcher cannot find it,
    # so the action runs the `dartvm` from the full SDK set directly, declared
    # as an input like every other file it reads. An SDK layout without
    # `dartvm` keeps the launcher.
    runner = _sdk_dartvm_file(sdk_files)
    if runner == None:
        runner = dart
    patched = ctx.actions.declare_file(out_name)
    patch_tool = ctx.file._comma_patch
    args = ctx.actions.args()
    args.add(patch_tool)
    args.add(snapshot, format = "--input=%s")
    args.add(patched, format = "--output=%s")
    args.add("--sdk-version=" + ctx.attr.version)
    args.add("--kind=" + kind)
    ctx.actions.run(
        executable = runner,
        arguments = [args],
        inputs = depset(direct = [patch_tool, snapshot, runner]),
        outputs = [patched],
        mnemonic = "DartPatchSnapshot",
        progress_message = "Patching Dart SDK %s %s snapshot" % (ctx.attr.version, kind),
        # The runner is a file of this rule's own `sdk_root`, not a toolchain's.
        toolchain = None,
    )
    return patched

def _dart_toolchain_impl(ctx):
    if bool(ctx.attr.target_os) != bool(ctx.attr.target_arch):
        fail("dart_toolchain requires both target_os and target_arch to be set together or both omitted (got target_os=%r, target_arch=%r)" % (
            ctx.attr.target_os,
            ctx.attr.target_arch,
        ))
    if ctx.attr.target_os and (ctx.attr.target_os, ctx.attr.target_arch) not in _SUPPORTED_CROSS_TARGET_PAIRS:
        fail("Unsupported cross-compilation target (%s, %s); supported targets are linux/{x64,arm64,riscv64,arm}" % (
            ctx.attr.target_os,
            ctx.attr.target_arch,
        ))

    sdk_root = ctx.attr.sdk_root
    tool_files = ctx.attr.sdk_root[DefaultInfo].files

    # A toolchain that names no `compile_files` or `runtime_files` keeps the
    # whole SDK for those uses. That is always correct, if slower: a toolchain a
    # rule set declares itself may not know which SDK files the compiler reads.
    if ctx.attr.compile_files != None:
        compile_files = ctx.attr.compile_files[DefaultInfo].files
    else:
        compile_files = tool_files
    if ctx.attr.runtime_files != None:
        runtime_files = ctx.attr.runtime_files[DefaultInfo].files
    else:
        runtime_files = tool_files
    if ctx.attr.analyze_files != None:
        analyze_files = ctx.attr.analyze_files[DefaultInfo].files
    else:
        analyze_files = tool_files

    # The `dart` launcher finds its sibling `dartvm` by following its own
    # path, reading a file no subset names when a custom toolchain omits it.
    # The compile and runtime subsets carry the file, so every action that
    # runs the launcher declares what it reads, on every strategy. The
    # analyze subset keeps its shape: no launcher action declares it alone —
    # each one pairs it with the runtime subset (see the analyze aspect, the
    # summary rules and the codegen script branches) — so the file stays
    # declared there without listing it twice. An SDK layout without `dartvm`
    # keeps its subsets as they are and keeps running the launcher.
    dartvm = _sdk_dartvm_file(tool_files)
    if dartvm != None:
        compile_files = _subset_with_dartvm(compile_files, dartvm)
        runtime_files = _subset_with_dartvm(runtime_files, dartvm)

    kernel_module_files = _kernel_module_files(ctx.file.dart, compile_files)
    dart_sdk_info = DartSdkInfo(
        dart = ctx.file.dart,
        sdk_root = sdk_root,
        version = ctx.attr.version,
        tool_files = tool_files,
        compile_files = compile_files,
        runtime_files = runtime_files,
        analyze_files = analyze_files,
        target_os = ctx.attr.target_os,
        target_arch = ctx.attr.target_arch,
        cross_gen_snapshot = ctx.file.cross_gen_snapshot,
        cross_dartaotruntime = ctx.file.cross_dartaotruntime,
        patched_gen_kernel = _patched_snapshot(
            ctx,
            tool_files,
            ctx.file.dart,
            "bin/snapshots/gen_kernel_aot.dart.snapshot",
            "gen_kernel_nocomma.snapshot",
            "gen_kernel",
        ),
        kernel_module_files = kernel_module_files,
        module_compiler = ctx.file.module_compiler,
        prebuilt_tools = dict(ctx.attr.prebuilt_tools),
    )

    template_variables = platform_common.TemplateVariableInfo({
        "DART_BIN": ctx.file.dart.path,
    })
    default = DefaultInfo(
        files = tool_files,
        runfiles = ctx.runfiles(transitive_files = tool_files),
    )

    toolchain_info = platform_common.ToolchainInfo(
        dart_sdk_info = dart_sdk_info,
        template_variables = template_variables,
        default = default,
    )
    return [
        default,
        toolchain_info,
        template_variables,
        # So the tool can be built by itself: `--output_groups=module_compiler`.
        OutputGroupInfo(
            module_compiler = depset([dart_sdk_info.module_compiler] if dart_sdk_info.module_compiler != None else []),
        ),
    ]

dart_toolchain = rule(
    implementation = _dart_toolchain_impl,
    # The toolchain is configured where it is used, so every executable's
    # `defines`, and a test's `dart.vm.product`, would patch the SDK's
    # snapshots once more: it reads none of the settings, so it resets them.
    cfg = tool_reset,
    attrs = {
        "dart": attr.label(
            doc = "The `dart` executable from the SDK's `bin/` directory.",
            mandatory = True,
            allow_single_file = True,
        ),
        "sdk_root": attr.label(
            doc = "A filegroup containing all SDK files. Used for runfiles and for actions that need the whole SDK; compile and format actions use `compile_files`.",
            mandatory = True,
        ),
        "compile_files": attr.label(
            doc = "A filegroup of the SDK files `dart compile`, `gen_kernel` and `dart format` read; a subset of `sdk_root`. Leave unset to use all of `sdk_root` for those actions too.",
        ),
        "runtime_files": attr.label(
            doc = "A filegroup of the SDK files a test needs at run time to run a compiled kernel; a subset of `sdk_root`. Leave unset to use all of `sdk_root` for test runfiles too.",
        ),
        "analyze_files": attr.label(
            doc = "A filegroup of the SDK files `dart analyze`, `dart fix` and the analyzer-summary tool read; a subset of `sdk_root`. Leave unset to use all of `sdk_root` for those actions too.",
        ),
        "version": attr.string(
            doc = "The SDK version string (e.g. `3.14.1`).",
            mandatory = True,
        ),
        "target_os": attr.string(
            doc = "Cross-compilation target OS (`macos`, `linux`, `windows`). Leave empty for native compilation.",
        ),
        "target_arch": attr.string(
            doc = "Cross-compilation target architecture (`x64`, `arm64`, `riscv64`, `arm`). Leave empty for native compilation.",
        ),
        "cross_gen_snapshot": attr.label(
            doc = "Pinned host-to-target `gen_snapshot` binary for cross-compilation (`target_os`/`target_arch`).",
            allow_single_file = True,
        ),
        "cross_dartaotruntime": attr.label(
            doc = "Pinned target `dartaotruntime` binary for cross-compilation (`target_os`/`target_arch`).",
            allow_single_file = True,
        ),
        "module_compiler": attr.label(
            doc = "The module compiler of this SDK (a `dart_module_compiler` target, built from the pinned sources of the SDK's version). Leave unset for an SDK version without pinned sources: no kernel module can then be compiled with this SDK.",
            allow_single_file = True,
            # One per SDK, whatever configuration the modules are compiled in.
            cfg = "exec",
        ),
        "prebuilt_tools": attr.string_keyed_label_dict(
            doc = "A release's prebuilt AOT snapshots of rules_dart's tools, built by this SDK, by tool name (see `//dart/private:prebuilt_tools.bzl`).",
            providers = [DartCompileInfo],
            cfg = "exec",
        ),
        "_comma_patch": attr.label(
            doc = "The `comma_patch.dart` tool that disables comma-splitting in the SDK snapshots.",
            default = Label("//dart/private/tools:comma_patch.dart"),
            allow_single_file = True,
        ),
    },
    doc = "Defines a Dart SDK toolchain. Typically generated by the `dart_repositories` repository rule.",
)

# The SDK files `dart compile`, `gen_kernel` and `dart format` read. Those
# actions take this set as inputs instead of all of `sdk_root`: every input is
# symlinked into the sandbox and, remotely, hashed and uploaded, so about 15
# files beat 1,049. The patterns are generous so older SDK layouts and
# macOS/Windows names match; `allow_empty` lets a pattern that names nothing on
# this SDK pass.
_COMPILE_FILE_PATTERNS = [
    "bin/dart",
    "bin/dart.exe",
    "bin/dart.sym",
    "bin/dartvm*",
    "bin/dartaotruntime*",
    "bin/*.dll",
    "bin/utils/**",
    "bin/snapshots/dartdev*",
    "bin/snapshots/gen_kernel*",
    "bin/snapshots/frontend_server*",
    "bin/snapshots/kernel-service*",
    "lib/_internal/vm_platform*.dill",
    "lib/_internal/allowed_experiments.json",
    "lib/libraries.json",
    "version",
    "revision",
]

# The SDK files a test needs to run a compiled kernel: the launcher and the VM
# that runs it. A test's runfiles take this set instead of all of `sdk_root`.
# The kernel-service snapshot and platform dill keep `Isolate.spawnUri` working
# on `.dart` sources.
_RUNTIME_FILE_PATTERNS = [
    "bin/dart",
    "bin/dart.exe",
    "bin/dart.sym",
    "bin/dartvm*",
    "bin/*.dll",
    "bin/snapshots/dartdev*",
    "bin/snapshots/kernel-service*",
    "lib/_internal/vm_platform*.dill",
    "lib/_internal/allowed_experiments.json",
    "lib/libraries.json",
    "version",
    "revision",
]

# The SDK files `dart analyze`, `dart fix` and the analyzer-summary tool read:
# the launcher and the analysis snapshots, the `lib/` sources the analyzer
# parses, the metadata it reads from `lib/_internal`, and `version`. That is
# about 470 `.dart` files of `lib/` and the two snapshots, against the whole
# SDK's 1,049 files and 642 MB: the dart2js, dartdevc and dart2wasm snapshots
# are never opened. The patterns are generous so older layouts and macOS and
# Windows names match, and `allow_empty` lets a pattern that names nothing on
# this SDK pass.
_ANALYZE_FILE_PATTERNS = [
    "bin/dart",
    "bin/dart.exe",
    "bin/dart.sym",
    "bin/dartaotruntime",
    "bin/dartaotruntime.exe",
    "bin/dartaotruntime.sym",
    "bin/*.dll",
    "bin/snapshots/analysis_server*",
    "bin/snapshots/dartdev.*",
    "bin/snapshots/dartdev_*",
    "lib/**/*.dart",
    "lib/_internal/*.json",
    "lib/_internal/*.yaml",
    "lib/_internal/sdk_library_metadata/**",
    "lib/libraries.json",
    "version",
    "revision",
]

def _normalize_cross_items(cross_targets):
    """Normalises `cross_targets` to `(platform, os, arch, gen_snapshot, dartaotruntime)` tuples."""
    if type(cross_targets) == "dict":
        return [
            (
                target_platform,
                entry[0],
                entry[1],
                entry[2] if len(entry) > 2 else None,
                entry[3] if len(entry) > 3 else None,
            )
            for target_platform, entry in cross_targets.items()
        ]
    return [
        (
            entry[0],
            entry[1],
            entry[2],
            entry[3] if len(entry) > 3 else None,
            entry[4] if len(entry) > 4 else None,
        )
        for entry in cross_targets
    ]

def _declare_cross_toolchains(cross_items, dart, sdk_root_label, version):
    """Declares one `dart_toolchain_cross_<platform>` target per normalized item."""
    for target_platform, target_os, target_arch, cross_gen_snapshot, cross_dartaotruntime in cross_items:
        dart_toolchain(
            name = "dart_toolchain_cross_" + target_platform,
            analyze_files = ":analyze_files",
            compile_files = ":compile_files",
            cross_dartaotruntime = cross_dartaotruntime,
            cross_gen_snapshot = cross_gen_snapshot,
            dart = dart,
            runtime_files = ":runtime_files",
            sdk_root = sdk_root_label,
            target_arch = target_arch,
            target_os = target_os,
            version = version,
            visibility = ["//visibility:public"],
        )

def _declare_sdk_filegroups(prefix, sdk_root_name):
    """Declares the `sdk_root`, `compile_files`, `runtime_files` and `analyze_files` filegroups."""
    native.filegroup(
        name = sdk_root_name,
        srcs = native.glob([prefix + "**"]),
        visibility = ["//visibility:public"],
    )
    if sdk_root_name != "sdk_root":
        native.alias(
            name = "sdk_root",
            actual = ":" + sdk_root_name,
            visibility = ["//visibility:public"],
        )

    native.filegroup(
        name = "compile_files",
        srcs = native.glob(
            [prefix + p for p in _COMPILE_FILE_PATTERNS],
            allow_empty = True,
        ),
        visibility = ["//visibility:public"],
    )

    native.filegroup(
        name = "runtime_files",
        srcs = native.glob(
            [prefix + p for p in _RUNTIME_FILE_PATTERNS],
            allow_empty = True,
        ),
        visibility = ["//visibility:public"],
    )

    native.filegroup(
        name = "analyze_files",
        srcs = native.glob(
            [prefix + p for p in _ANALYZE_FILE_PATTERNS],
            allow_empty = True,
        ),
        visibility = ["//visibility:public"],
    )

# Public macro exported by `//dart:toolchain.bzl` and `//dart:repositories.bzl`
# that declares the fixed suite of SDK filegroups (`sdk_root`, `compile_files`,
# `runtime_files`, `analyze_files`) and `dart_toolchain` targets; its positional
# `(version, dart, ...)` signature is public API and cannot add a leading `name`
# parameter without an API break.
# buildifier: disable=unnamed-macro
def declare_dart_sdk_toolchains(
        version,
        dart,
        prefix = "",
        sdk_root_name = "sdk_root",
        cross_targets = (),
        prebuilt_tools = None):
    """Declares SDK filegroups and `dart_toolchain` targets over an extracted Dart SDK.

    Args:
        version: The Dart SDK version string (e.g. `3.14.1`).
        dart: Label or repo-relative path of the `dart` executable (e.g. `bin/dart`
            or `dart-sdk/bin/dart`).
        prefix: Path prefix inside the package where the Dart SDK lives (e.g. `""`
            when the SDK is at the root, or `"dart-sdk/"` when nested). A non-empty
            prefix without a trailing `"/"` has one appended.
        sdk_root_name: Name of the full SDK filegroup (default `"sdk_root"`). When
            set to another name (e.g. `"dart_sdk_files"`), a public `"sdk_root"`
            alias pointing to `":" + sdk_root_name` is also declared.
        cross_targets: Cross-compilation targets to declare `dart_toolchain_cross_<platform>`
            rules for. Accepts either a sequence of `(target_platform, target_os, target_arch[, cross_gen_snapshot, cross_dartaotruntime])`
            tuples or a dict mapping `target_platform` to `(target_os, target_arch[, cross_gen_snapshot, cross_dartaotruntime])`.
        prebuilt_tools: Label (`@<repo>`) of the repository holding a
            release's prebuilt tools for this SDK's version and host platform
            (see `//dart/private:prebuilt_tools.bzl`). The toolchain then
            uses its module compiler instead of building `:module_compiler`,
            whose sources are not fetched, and carries its AOT snapshot
            tools. None builds them from source.
    """
    if prefix and not prefix.endswith("/"):
        prefix = prefix + "/"

    _declare_sdk_filegroups(prefix, sdk_root_name)

    sdk_root_label = ":" + sdk_root_name

    # The module compiler of this SDK, when its version has a pinned source
    # closure. Without one the SDK compiles no kernel module, and a rule that
    # needs one says so.
    prebuilt = prebuilt_tool_labels(prebuilt_tools) if prebuilt_tools else None
    module_compiler = None
    sources = module_compiler_sources_label(version)
    if sources != None:
        module_compiler = prebuilt.module_compiler if prebuilt else ":module_compiler"
        _dart_module_compiler(
            name = "module_compiler",
            compile_files = ":compile_files",
            dart = dart,
            macho = select({
                "@platforms//os:macos": True,
                "//conditions:default": False,
            }),
            sources = sources,
            version = version,
            visibility = ["//visibility:public"],
        )
    dart_toolchain(
        name = "dart_toolchain",
        analyze_files = ":analyze_files",
        compile_files = ":compile_files",
        dart = dart,
        module_compiler = module_compiler,
        prebuilt_tools = prebuilt.tools if prebuilt else {},
        runtime_files = ":runtime_files",
        sdk_root = sdk_root_label,
        version = version,
        visibility = ["//visibility:public"],
    )

    _declare_cross_toolchains(_normalize_cross_items(cross_targets), dart, sdk_root_label, version)
