"""The `link_modules` attribute of `dart_binary`: its attributes and its validation.

`exe` and `aot-snapshot` binaries take the linked per-library kernel path
(see `binary_compile.bzl`) unless `link_modules` is false (on the target, or
`--@rules_dart//dart:link_modules=false`) and compile from sources then. Per-library modules compile against the JIT platform,
and a module compile has no AOT target at SDK 3.13.5, so the two paths agree
only for a closure that never asks the one `dart.library.*` key that differs
(`dart.library.mirrors`: true on the JIT VM, false in AOT).

This validation refuses such a closure: one action reads every `.dart` file of
the dependency closure, other repositories' packages included, and fails the
build when one imports `dart:mirrors`, names `dart.library.mirrors` as an
`if` configuration key, or passes it to `bool.fromEnvironment`. It sits in the
`_validation` output group and is no input of any compile action.
"""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//dart/private:build_settings.bzl", "binary_link_modules")
load("//dart/private:common.bzl", "collect_transitive_srcs")
load("//dart/private:dart_kernel.bzl", "kernel_tools_for")

visibility(["//dart/..."])

LINK_CHECK_TOOL = Label("//dart/private/tools:link_check")

_LINKED_MODES = ("exe", "aot-snapshot")

def _links_for_binary(compile_mode, link_modules, modular_kernel):
    """Whether a binary may link modules, as far as its attributes tell.

    A binary with `modular_kernel = False` (the rule set's own tools) never
    links, so the check tool, itself such a binary, does not depend on itself.

    Args:
      compile_mode: The `dart_binary`'s `compile_mode`.
      link_modules: The `dart_binary`'s `link_modules`.
      modular_kernel: The `dart_binary`'s `modular_kernel`.

    Returns:
      True when the binary reads the linking settings and tools.
    """
    return link_modules and modular_kernel and (compile_mode in _LINKED_MODES or compile_mode == "auto")

def _link_check_for_binary(compile_mode, link_modules, modular_kernel):
    """The computed default of `_link_check`: the tool, only for a binary that may link.

    Args:
      compile_mode: The `dart_binary`'s `compile_mode`.
      link_modules: The `dart_binary`'s `link_modules`.
      modular_kernel: The `dart_binary`'s `modular_kernel`.

    Returns:
      The tool's label, or `None`.
    """
    return LINK_CHECK_TOOL if _links_for_binary(compile_mode, link_modules, modular_kernel) else None

def _link_modules_setting_for_binary(compile_mode, link_modules, modular_kernel):
    """The computed default of `_link_modules_setting`: the build setting, only for a binary that may link.

    A label attribute on every binary would change the repo-mapping manifest
    action key of each one.

    Args:
      compile_mode: The `dart_binary`'s `compile_mode`.
      link_modules: The `dart_binary`'s `link_modules`.
      modular_kernel: The `dart_binary`'s `modular_kernel`.

    Returns:
      The setting's label, or `None`.
    """
    return Label("//dart:link_modules") if _links_for_binary(compile_mode, link_modules, modular_kernel) else None

def _vm_product_for_binary(compile_mode, link_modules, modular_kernel):
    """The computed default of `_vm_product`: the build setting, only for a binary that may link.

    Args:
      compile_mode: The `dart_binary`'s `compile_mode`.
      link_modules: The `dart_binary`'s `link_modules`.
      modular_kernel: The `dart_binary`'s `modular_kernel`.

    Returns:
      The setting's label, or `None`.
    """
    return Label("//dart/private:vm_product") if _links_for_binary(compile_mode, link_modules, modular_kernel) else None

LINK_MODULES_ATTRS = {
    "link_modules": attr.bool(
        default = True,
        doc = """Whether `compile_mode` `exe` and `aot-snapshot` link per-library kernel modules instead of compiling from sources. On by default; `--@rules_dart//dart:link_modules=false` turns it off for every binary.

On, an eligible target (the rules of `modular_kernel`: no `dart_compile_flags` or \
`code_assets`, no package split, not the `dbg` compilation mode, `dart.vm.product` true) \
compiles each library to a module, links them, and runs the whole-program steps over the \
linked kernel with no `.dart` source as an input: a body edit recompiles one module. An \
ineligible target silently takes the source path, as `kernel` mode does.

Modules compile against the JIT platform and a module compile has no AOT target at SDK \
3.13.5. Of every `dart.library.*` key, only `dart.library.mirrors` differs (true on the JIT \
VM, false in AOT), so a linked binary would answer it wrongly. Building a linking `exe` or \
`aot-snapshot` target therefore runs one validation action over every `.dart` file of the \
dependency closure, other repositories' packages included. It fails with one \
`<path>:<line>: <what>` line per `import` or `export` of `dart:mirrors`, per \
`dart.library.mirrors` key of an `if (...)` configuration, and per `bool.fromEnvironment` call \
naming it; comments are skipped. A name built at run time is out of reach. Set \
`link_modules = False` on the target to compile such a closure from sources.""",
    ),
    "_link_check": attr.label(
        doc = "The tool that refuses a `dart:mirrors` use in an opted-in binary's closure. See `link_check.dart`. Resolved only when `link_modules` is set.",
        default = _link_check_for_binary,
        executable = True,
        cfg = "exec",
    ),
    "_link_modules_setting": attr.label(
        doc = "The `//dart:link_modules` build setting, which turns the linked path off for every binary. Resolved only for a binary that may link.",
        default = _link_modules_setting_for_binary,
        providers = [BuildSettingInfo],
    ),
    "_vm_product": attr.label(
        doc = "The `//dart/private:vm_product` build setting: an opted-in binary links modules only while it is `True`, the `dart.vm.product` value the modules compiled with. Resolved only when `link_modules` is set.",
        default = _vm_product_for_binary,
        providers = [BuildSettingInfo],
    ),
}

def link_check_args(ctx, label, srcs, stamp):
    """The command line of the check tool over [srcs].

    Args:
      ctx: The rule context.
      label: The target's label, as the check names it.
      srcs: A depset of the closure's source Files.
      stamp: The stamp File the tool writes when the closure is clean.

    Returns:
      An `Args` with a multiline param file, used always: the closure's
      sources overflow a command line.
    """
    args = ctx.actions.args()
    args.use_param_file("@%s", use_always = True)
    args.set_param_file_format("multiline")
    args.add("--label", label)
    args.add_all(srcs, before_each = "--src", map_each = _dart_source)
    args.add("--output", stamp)
    return args

def link_modules_check(ctx, compile_mode):
    """Declares the `link_modules` validation of a binary, when it has one.

    Args:
      ctx: The `dart_binary` rule context, with the exec tools toolchain.
      compile_mode: The mode the binary resolved to, never `auto`.

    Returns:
      A depset of the stamp for the `_validation` output group; empty unless
      the binary links modules and `compile_mode` is `exe` or `aot-snapshot`.
    """
    if not ctx.attr.modular_kernel or not binary_link_modules(ctx) or compile_mode not in _LINKED_MODES:
        return depset()
    tools = kernel_tools_for(ctx)
    if tools == None:
        fail("%s: `link_modules` needs the exec tools toolchain (%s) to run its dart:mirrors check." % (
            ctx.label,
            Label("//dart:exec_tools_toolchain_type"),
        ))
    tool = ctx.executable._link_check
    srcs = depset(
        direct = [ctx.file.main] + ctx.files.srcs,
        transitive = [collect_transitive_srcs(ctx.attr.deps)],
    )
    label = "//%s:%s" % (ctx.label.package, ctx.label.name)
    stamp = ctx.actions.declare_file(ctx.label.name + ".link_check")
    ctx.actions.run(
        executable = tools.dartaotruntime,
        arguments = [tool.path, link_check_args(ctx, label, srcs, stamp)],
        inputs = depset(direct = [tool], transitive = [srcs]),
        outputs = [stamp],
        mnemonic = "DartLinkCheck",
        progress_message = "Checking %s for dart:mirrors before linking its modules" % label,
        use_default_shell_env = False,
        toolchain = "//dart:exec_tools_toolchain_type",
    )
    return depset([stamp])

def _dart_source(f):
    """The path of a Dart source file or source directory, else nothing.

    Args:
      f: A `File` from the closure's sources: a Dart file or a source directory.

    Returns:
      The path, or `None` for a file that is not Dart source.
    """
    if f.extension == "dart" or f.is_directory:
        return f.path
    return None
