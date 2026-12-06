"""Modular Flutter kernel compilation for `flutter_test` dependencies and entrypoints.

Compiles each `DartInfo` dependency target in a `flutter_test` closure once into
a `<name>.flutter.kmod` directory against Flutter's patched `platform_strong.dill`
(`--target flutter`), then links the entry module and reachable dependency
modules with `DartKernelLink`.

Uses a distinct provider (`FlutterKernelModuleInfo`) and directory suffix
(`.flutter.kmod`) so the aspect can run over `dart_library` targets alongside
`dart_library`'s own VM `DartKernelInfo` (`<name>.kmod`) without provider or
output-path collisions.
"""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@rules_dart//dart:providers.bzl", "DartInfo", "DartKernelInfo")
load(
    "@rules_dart//dart:utils.bzl",
    "EXECUTABLE_DEFINES_ATTRS",
    "KERNEL_MODULE_ATTRS",
    "MODULAR_KERNEL_TOOLCHAINS",
    "add_library_digest_args",
    "add_module_source_args",
    "add_package_records",
    "collect_native_assets",
    "collect_packages",
    "declare_library_digests",
    "dep_library_digests",
    "derive_lib_root",
    "duplicated_source_message",
    "duplicated_source_owners",
    "entry_point_library",
    "entry_sources_from_library",
    "kernel_keep_args",
    "kernel_link_action",
    "kernel_mnemonic",
    "kernel_package_config",
    "kernel_packages_consistent",
    "library_module_source",
    "no_kernel_module",
    "owned_package_records",
    "package_of_source",
    "shared_source_scan_needed",
    _DART_MODULAR_KERNEL_ATTRS = "MODULAR_KERNEL_ATTRS",
)
load(
    "//flutter/private:app_entrypoint.bzl",
    "AGENT_DIR",
    "APP_SCHEME",
    "app_main_location",
    "app_scheme_location",
    "app_scheme_rel_path",
    "package_lib_prefix",
    "synthesize_app_package",
)
load(
    "//flutter/private:flutter_defines_files.bzl",
    "defines_transition",
    "entry_dart_env",
    "module_dart_env",
)
load(
    "//flutter/private:flutter_kernel_tools.bzl",
    "flutter_kernel_tools_for",
    "no_flutter_module_compiler_error",
    "required_flutter_kernel_tools",
)
load(
    "//flutter/private:flutter_test_common.bzl",
    "flutter_test_bootstrap_action",
)

visibility(["//flutter/..."])

FlutterKernelModuleInfo = provider(
    doc = "Modular Flutter kernel info for a DartInfo target.",
    fields = {
        "kernel_info": "DartKernelInfo compiled for the Flutter target and patched SDK.",
        "registrant_twins": "Depset of `struct(plain, kmod, koutline)` registrant twins in the closure, or None.",
        "recipes": "An application's debug modules only: a postorder depset of the closure's module recipes, " +
                   "from which the application fixes each module up for its flavour (`flavour_module_kernels`).",
        "recipe_id": "The id of this target's recipe in `recipes`, or None.",
    },
)

def module_deps_of(ctx):
    """The dependency Targets a program's debug modules come from.

    `flutter_application` compiles its modules on `module_deps`, `deps` on the
    edge of `app_modules_transition`; every other program on `deps`.

    Args:
      ctx: The rule context.

    Returns:
      The list of Targets.
    """
    return getattr(ctx.attr, "module_deps", None) or ctx.attr.deps

# The one define the twin adds: the debug build's constant registrant URI.
_TWIN_DEFINE = "flutter.dart_plugin_registrant=%s:///%s/plugin_registrant.dart" % (APP_SCHEME, AGENT_DIR)

MODULAR_KERNEL_ATTRS = _DART_MODULAR_KERNEL_ATTRS | {
    "_extra_dart_defines": attr.label(
        doc = "The //flutter:extra_dart_defines build setting, appended after the target's own `defines`.",
        default = Label("//flutter:extra_dart_defines"),
        providers = [BuildSettingInfo],
    ),
}

# The application's `track_widget_creation` value, as an aspect parameter: with True every module of the closure
# compiles with `--track-widget-creation`. Only the application's aspect takes it; the `flutter_test` aspect does not.
TRACK_WIDGET_CREATION_FLAG = "--track-widget-creation"
_TRACK_ATTR = {"track_widget_creation": attr.bool(doc = "Whether the app tracks widget creation.", default = False)}

def _no_flutter_kernel_module(reason = None):
    """The provider of a target that compiles no module, saying why (`DartKernelInfo.not_modular`)."""
    empty = no_kernel_module(reason)
    return [FlutterKernelModuleInfo(kernel_info = empty)]

def _own_package_record(info):
    """Returns the `DartPackageInfo` for the package a `DartInfo` itself owns.

    Reads the records the target itself contributes (`owned_package_records`),
    which `transitive_packages` carries first, so the answer is the one a walk
    of the closure finds, without the walk.
    """
    if not info.package_name:
        return None
    for pkg in owned_package_records(info):
        if pkg.package_name == info.package_name and pkg.lib_root == info.lib_root:
            return pkg
    return None

def _root_name(lib_root):
    """How a message names a package root: its directory, or the workspace root."""
    return "`%s`" % lib_root if lib_root else "the workspace root"

def _brought_by(lib_root, owner, find_owner):
    """Names the target that brings a root in, asking `find_owner` when the record came without one."""
    if owner == None and find_owner != None:
        owner = find_owner(lib_root)
    return ("from %s" % owner) if owner != None else "from no target that lists a source under it"

def _two_roots_reason(pairs, find_owner = None):
    """Why package records cannot share one package config, naming who brings each root in; None when they can.

    A package config names one root per package and at most one package at the
    workspace root, so the answer is the one `kernel_packages_consistent` gives.
    This is the message for when it says no: the package, its roots, and for
    each root the label of a target that brings it in, so the conflict can be
    fixed without bisecting the closure. Only a failing check asks for it.

    Args:
      pairs: `(DartPackageInfo, owner)` pairs: a record and the label of a
        target that brings it in, or None when the caller does not know it.
      find_owner: Optional function from a `lib_root` to the label of a target
        owning a source under it, or None; asked for a root with no owner.

    Returns:
      The reason string, or None when the records fit one package config.
    """
    roots = {}
    at_root = {}
    for pkg, owner in pairs:
        by_root = roots.setdefault(pkg.package_name, {})
        if by_root.get(pkg.lib_root) == None:
            by_root[pkg.lib_root] = owner
        if not pkg.lib_root and at_root.get(pkg.package_name) == None:
            at_root[pkg.package_name] = owner

    for name, by_root in roots.items():
        if len(by_root) > 1:
            return "package `%s` has %d roots: %s. A package config names one root per package: put every library of `%s` under one root" % (
                name,
                len(by_root),
                "; ".join(["%s, %s" % (_root_name(root), _brought_by(root, owner, find_owner)) for root, owner in by_root.items()]),
                name,
            )
    if len(at_root) > 1:
        return "%d packages sit at the workspace root: %s. A package config names one package there: give all but one a directory of its own" % (
            len(at_root),
            "; ".join(["`%s`, %s" % (name, _brought_by("", owner, find_owner)) for name, owner in at_root.items()]),
        )
    return None

def _root_owner(owned, lib_root):
    """The label of the first `owned` entry with a library source under `lib_root`, or None."""
    prefix = lib_root + "/lib/" if lib_root else "lib/"
    for label, path in owned:
        if path.startswith(prefix):
            return label
    return None

def _direct_records_reason(label, own_records, rule_deps):
    """Why the target's own record does not join its direct dependencies' records, or None.

    A package config names one root per package and at most one root package.
    This checks the target's own record and each direct dependency's own
    records against each other, which is constant work in the direct edge;
    a conflict deeper down is reported by the dependency that meets it, and a
    conflict between two branches by the program, which checks its whole
    closure once (`flutter_module_tools`). rules_dart's library modules do the
    same (`lib_owns_compatible`).
    """
    pairs = [(pkg, str(label)) for pkg in own_records]
    for dep in rule_deps:
        if type(dep) == "Target" and DartInfo in dep:
            pairs.extend([(pkg, str(dep.label)) for pkg in owned_package_records(dep[DartInfo])])
    if kernel_packages_consistent([pkg for pkg, _ in pairs]):
        return None
    return _two_roots_reason(pairs) or "one package has two roots, or two packages sit at the workspace root"

def _is_manual(ctx):
    if ctx.label.package.startswith("flutter/tests"):
        return True
    tags = getattr(ctx.attr, "tags", None)
    if tags == None and hasattr(ctx, "rule"):
        tags = getattr(ctx.rule.attr, "tags", None)
    return tags != None and "manual" in tags

def _dedup_module_sources(sources):
    """Deduplicates `struct(uri, file)` entries by `uri`, preferring generated files over source files, as `_module_roots` orders the roots."""
    by_uri = {}
    order = []
    for s in sources:
        prev = by_uri.get(s.uri)
        if prev == None:
            by_uri[s.uri] = s
            order.append(s.uri)
        elif prev.file != None and s.file != None and prev.file.is_source and not s.file.is_source:
            by_uri[s.uri] = s
    return [by_uri[u] for u in order]

def _note_module_input(ctx, seen, f):
    """Records `f` under its `APP_SCHEME` path; a generated file wins over a source there.

    Two generated files at one path fail: no root order can serve both.
    """
    rel = app_scheme_rel_path(f)
    prev = seen.get(rel)
    if prev == None or prev == f:
        seen[rel] = f
        return
    if not prev.is_source and not f.is_source:
        fail("%s: conflicting generated inputs at %s: %s and %s" % (ctx.label, rel, prev.path, f.path))
    if prev.is_source and not f.is_source:
        seen[rel] = f

def _module_roots(ctx, files):
    """The `--multi-root` directories the compile reads `files` in place from.

    Each file sits under `APP_SCHEME` at its workspace-relative path
    (`app_scheme_location`); its root is the exec root for a source file and
    its output directory for a generated one. Generated roots come first, so a
    generated file shadows a source at the same path, and the exec root comes
    last. The module compiler serves only the files the request declares
    (`--input-source`), so mounting a root exposes no undeclared file.

    Args:
        ctx: The rule or aspect context, for messages.
        files: The Files the compile reads, the target's own (bounded).

    Returns:
        The list of exec-root-relative root directories, `.` for the exec root;
        empty when there is no file (the compiler then uses its working
        directory, the exec root).
    """
    seen = {}
    for f in files:
        if f == None or f.is_directory:
            continue
        _note_module_input(ctx, seen, f)
    generated = {}
    source = False
    for f in seen.values():
        if f.is_source:
            source = True
        else:
            generated[app_scheme_location(f).root] = True
    return generated.keys() + (["."] if source else [])

def _kernel_module_inputs(ctx, sources, output, extra_inputs, packages, scheme):
    """Dedups sources and names what the compile reads; returns `(sources, package_config, roots, records)`.

    The sources are read in place, through the roots `_module_roots` gives,
    so no action stages them. `packages` is either a record list (an entry
    module: its program flattened the closure once and the config is written
    here) or an `(own_records, transitive)` pair (a library module: the module
    compiler writes the config from `--record` arguments, expanded from the
    depset when the action runs). `records` is that pair, or None.
    """
    sources = _dedup_module_sources(sources)
    package_config = ctx.actions.declare_file(output.basename + ".package_config.json", sibling = output)
    records = packages if type(packages) == "tuple" else None
    if records == None:
        ctx.actions.write(
            output = package_config,
            content = kernel_package_config(packages, scheme = scheme),
        )

    # An entry point a dependency module defines has no file here.
    read = [s.file for s in sources if s.file != None]
    if extra_inputs != None:
        # lint-allow: depset-flatten terminal: an entry's cross-package sources (empty unless a package is split), once per program
        read = read + extra_inputs.to_list()
    return sources, package_config, _module_roots(ctx, read), records

def _kernel_module_base_args(ctx, package_config, roots, records, platform, options):
    """The module compiler flags naming the target, the platform and the defines.

    Args:
        ctx: The rule or aspect context.
        package_config: The `--packages-file` package config File.
        roots: The `--multi-root` directories from `_module_roots`.
        records: An `(own_records, transitive)` pair the compiler writes the
            package config from, or None when it is written at analysis.
        platform: The platform `.dill` File the module compiles against.
        options: struct with the compile options: `target`, `scheme`,
            `defines`, `define_file` and `extra_frontend_flags`.
    """
    args = ctx.actions.args()
    args.use_param_file("@%s", use_always = True)
    args.set_param_file_format("multiline")

    args.add("--target", options.target)
    args.add("--dart-sdk-summary", platform)
    args.add("--packages-file", package_config)
    if records != None:
        add_package_records(args, records)
    args.add_all(roots, before_each = "--multi-root")
    args.add("--multi-root-scheme", options.scheme)

    # The defines file first: a `-D` of the same key (the target's own defines, the global flag) wins, as in the
    # whole-program compile. The module compiler takes the defines as a map, so a value keeps its commas.
    define_file = getattr(options, "define_file", None)
    if define_file != None:
        args.add("--define-file", define_file)
    args.add_all(options.defines, format_each = "-D%s")
    args.add_all(options.extra_frontend_flags)
    return args

def _kernel_module_source_args(args, module, excluded, unused_inputs_list, options):
    """Append the per-source and output flags to the module compiler args.

    Args:
        args: The module compiler args object to append to.
        module: struct with the per-module data: `sources`, `dep_kmods`,
            `output`, `koutline`, `extra_inputs` and, optionally,
            `dep_library_digests` and `library_digests`.
        excluded: The sidecar File listing the sources left out (`--excluded-output`).
        unused_inputs_list: The unused-inputs list File, or None.
        options: struct with the compile options (`droppable`).
    """
    args.add_all(module.dep_kmods, before_each = "--input-kmod", expand_directories = False)
    add_module_source_args(args, module.sources, unused_inputs_list != None)
    args.add("--output", module.output.path)
    if module.koutline != None:
        args.add("--output-outline", module.koutline.path)
        if getattr(module, "closed_outline", False) == "static":
            args.add("--static-outline")
        elif getattr(module, "closed_outline", False):
            args.add("--write-closure")

    args.add("--excluded-output", excluded)
    if unused_inputs_list != None:
        args.add("--unused-inputs-list", unused_inputs_list)
    add_library_digest_args(
        args,
        _dep_digests(module, unused_inputs_list),
        getattr(module, "library_digests", None),
    )
    if not options.droppable:
        args.add("--no-drop")
    if getattr(options, "native_assets", None) != None:
        args.add("--native-assets", options.native_assets)
    if module.extra_inputs:
        args.add_all(module.extra_inputs, before_each = "--input-source")

def _dep_digests(module, unused_inputs_list):
    """The dependency library digests the compile reads: only one that writes an unused-inputs list names them."""
    return getattr(module, "dep_library_digests", ()) if unused_inputs_list != None else ()

def _optional_kernel_outputs(module, unused_inputs_list):
    """The unused-inputs list, the outline and the library digests, for those the module declares."""
    outputs = [unused_inputs_list] if unused_inputs_list != None else []
    library_digests = getattr(module, "library_digests", None)
    return outputs + ([module.koutline] if module.koutline != None else []) + (library_digests.files if library_digests != None else [])

def _publish_outline(ctx, raw, published):
    """Registers the action that copies a module's outline to the directory dependants declare.

    A body edit rewrites the outline with the bytes it had, and Bazel treats a
    rewritten directory as changed, so every module above would be evaluated
    again. The copy is an action-cache hit when the raw outline's bytes are
    equal, so the published directory keeps its value and nothing above it is
    evaluated. The same copy rules_dart registers for a library
    (`publish_outline` in `dart/private/dart_kernel.bzl`, which a private
    visibility keeps from being loaded here).

    Args:
        ctx: The rule context.
        raw: The directory File the module compile writes its outline to.
        published: The directory File to copy it to: what dependants name as `--input-kmod`.
    """
    ctx.actions.run_shell(
        inputs = [raw],
        outputs = [published],
        command = 'cp -R "$1"/. "$2"/',
        arguments = [raw.path, published.path],
        mnemonic = "DartOutlineStable",
        toolchain = None,
        progress_message = "Publishing Flutter outline %s" % published.short_path,
        # A spawn per module: no sandbox to set up, no remote execution, and the remote cache still serves the result.
        execution_requirements = {"no-sandbox": "1", "no-remote-exec": "1"},
    )

def _closed_outlines(ctx):
    """Whether library modules write and read closed outlines (`//dart:closed_outlines`, rules_dart 0.43.0 or newer).

    A rules_dart without the flag has no `_closed_outlines` attribute on the module aspects, so this is False there.

    Args:
        ctx: The aspect context.

    Returns:
        The flag's value.
    """
    flag = getattr(ctx.attr, "_closed_outlines", None)
    return flag != None and flag[BuildSettingInfo].value

def _field_or(k, name, fallback):
    """`k.<name>` when the provider carries the field (even an empty depset), else `fallback`.

    A missing field (a module written without closed outlines, or by a rules_dart without the flag) means "declare the whole closure"; an empty depset is a real value. Depset truthiness would conflate them, so the test is `!= None`.

    Args:
        k: A `DartKernelInfo`.
        name: The field name.
        fallback: What a missing field stands for.

    Returns:
        The field or `fallback`.
    """
    value = getattr(k, name, None)
    return fallback if value == None else value

def closed_dep_outline_inputs(dep_kernels, static = False):
    """What a module declares as `--input-kmod` with closed outlines.

    A closed module declares each dependency's `outline_inputs` (a dependency without them, written without closed outlines, contributes its whole outline closure) and the external modules its dependencies reach in full (`static_outlines`). A `static` module, which is external and carried by no outline, declares every outline of its closure as without the flag.

    Args:
        dep_kernels: The `DartKernelInfo` of the direct dependencies.
        static: Whether the module being compiled is an external one.

    Returns:
        A postorder depset of outline directories.
    """
    if static:
        return depset(order = "postorder", transitive = [k.transitive_koutlines for k in dep_kernels])
    return depset(
        order = "postorder",
        transitive = [_field_or(k, "outline_inputs", k.transitive_koutlines) for k in dep_kernels] +
                     [_field_or(k, "static_outlines", depset()) for k in dep_kernels],
    )

def closed_dep_static_outlines(dep_kernels):
    """The external modules the dependencies reach, which every dependant declares in full.

    Args:
        dep_kernels: The `DartKernelInfo` of the direct dependencies.

    Returns:
        A postorder depset of outline directories.
    """
    return depset(
        order = "postorder",
        transitive = [_field_or(k, "static_outlines", depset()) for k in dep_kernels],
    )

def _closed_outline_fields(outline_inputs, static_outlines = None):
    """The `DartKernelInfo` fields for closed outlines: only a closed module sets them, as rules_dart older than 0.43.0 has none."""
    fields = {}
    if outline_inputs != None:
        fields["outline_inputs"] = outline_inputs
    if static_outlines != None:
        fields["static_outlines"] = static_outlines
    return fields

def _fixup_dep_args(dep):
    return ["--fixup-dep", dep.outline.path, dep.marker.path, dep.shared_outline.path]

def _add_fixup_args(args, fixup):
    """Appends a per-flavour fix-up's flags (`flavour_module_kernels`) to `args`.

    The module's shared outputs, its marker, each dependency module's flavour outline, marker and shared outline,
    and the shared digests of each whose digests are inputs.
    """
    shared = fixup.shared
    args.add("--fixup-of")
    args.add_all([shared.kmod, shared.koutline, shared.excluded, shared.unused, shared.env_record], expand_directories = False)
    args.add(shared.library_digests.root if shared.library_digests != None else "")
    args.add("--fixup-marker", fixup.marker)
    args.add_all(fixup.deps, map_each = _fixup_dep_args)
    for outline, root in fixup.dep_digests:
        args.add("--fixup-dep-digests")
        args.add(outline.path)
        args.add(root)

def flutter_kernel_module_action(ctx, tools, module, options):
    """Compiles one Flutter kernel module, reading its sources in place.

    Args:
      ctx: The rule or aspect context, used to declare outputs and register the action.
      tools: Kernel tool files (the SDK's module compiler, `dartaotruntime` and platform dill).
      module: struct with the per-module data: `sources` (structs with `uri`
        and `file` for the module's own Dart sources), `packages` (the
        `--packages-file` package config's records: a list written at
        analysis, or an `(own_records, transitive)` pair the compiler writes
        it from),
        `dep_kmods` (the outline directories of the modules it compiles
        against (`--input-kmod`)), `output` (the module output: a `.kmod`
        directory for libraries, entries otherwise), `koutline` (optional
        outline output receiving `--output-outline`), `extra_inputs`
        (optional additional input files, e.g. entry sources),
        `library_digests` (optional `declare_library_digests` struct: the
        digest of each of its libraries, written beside `koutline`) and
        `dep_library_digests` (optional `dep_library_digests` of its direct
        dependencies: with an unused-inputs list, the compile reads them and
        the list names the digest of each library of theirs it did not use).
      options: struct with the compile options: `defines` (the `-D`
        declarations of the compile), `define_file` (optional File of `-D`
        lines read before `defines`), `droppable` (whether the module may
        leave out the libraries that do not compile for the target; an entry
        may not), `target` (the front end's target, `"flutter"` by default),
        `platform_dill` (platform kernel override; defaults to the
        toolchain's), `scheme` (package-config URI scheme for the module's
        sources), `extra_frontend_flags` (additional flags for the module
        compiler), `native_assets` (optional native-assets mapping an entry
        embeds) and `unused_inputs` (whether the compile writes its
        unused-inputs list — the declared inputs no compile of this action
        read — and takes it as the action's `unused_inputs_list`, so Bazel
        skips the action when only an unread input changed. True at every
        call site: each registers its action once (the aspect's evaluations
        of one target compute identical actions, which Bazel merges), as
        `dart_library`'s own module does in rules_dart. False registers the
        action with no list).

    Returns:
      The declared sidecar file listing the sources the module left out.
    """
    sources, package_config, roots, records = _kernel_module_inputs(
        ctx,
        module.sources,
        module.output,
        module.extra_inputs,
        module.packages,
        options.scheme,
    )
    platform = options.platform_dill if options.platform_dill != None else tools.platform_dill
    excluded = ctx.actions.declare_file(module.output.basename + ".vm_excluded.txt", sibling = module.output)
    if getattr(module, "unused_inputs_list", None) != None:
        # Declared by the caller, which hands it to the module's per-flavour fix-up.
        unused_inputs_list = module.unused_inputs_list
    elif options.unused_inputs:
        # Written by the module compiler alongside the module. Declared here, where
        # the one registering action is, so the declaration and the action
        # that generates the file can never part ways.
        unused_inputs_list = ctx.actions.declare_file(module.output.basename + ".unused_inputs", sibling = module.output)
    else:
        unused_inputs_list = None

    args = _kernel_module_base_args(
        ctx = ctx,
        package_config = package_config,
        roots = roots,
        records = records,
        platform = platform,
        options = options,
    )
    _kernel_module_source_args(
        args = args,
        module = module,
        excluded = excluded,
        unused_inputs_list = unused_inputs_list,
        options = options,
    )
    env_record = getattr(module, "env_record", None)
    if env_record != None:
        args.add("--output-env-record", env_record)
    fixup = getattr(module, "fixup", None)
    if fixup != None:
        _add_fixup_args(args, fixup)

    # The compile reads each source where it is, and the module compiler reads
    # only the files the request declares (`--input-source`).
    direct_inputs = [platform] + [s.file for s in sources if s.file != None] + [
        f
        for f in [getattr(options, "define_file", None), getattr(options, "native_assets", None)]
        if f != None
    ]

    # A config written at analysis is an input; one the compiler writes from `--record` is an output.
    if records == None:
        direct_inputs = [package_config] + direct_inputs
    config_outputs = [package_config] if records != None else []

    mnemonic = kernel_mnemonic(module.sources)
    ctx.actions.run(
        # The module compiler of the Dart SDK inside Flutter, run by that SDK's `dartaotruntime`.
        executable = tools.dartaotruntime,
        # As rules_dart's module action: above 2048 MB a worker drops the state
        # of other flavours and keeps the one in use. A user's
        # `--worker_extra_flag=DartKernel=--evict-others-above-mb=N` comes later
        # and wins; `--max-rss-mb=N` drops the state in use too.
        arguments = [tools.module_compiler.path, "--evict-others-above-mb=2048"] + kernel_keep_args(mnemonic) + [args],
        inputs = depset(
            direct = direct_inputs,
            transitive = [module.dep_kmods] + ([module.extra_inputs] if module.extra_inputs else []) +
                         [digests.inputs for digests in _dep_digests(module, unused_inputs_list)] +
                         ([fixup.inputs] if fixup != None else []),
        ),
        tools = [tools.dartaotruntime, tools.module_compiler],
        outputs = [module.output, excluded] + config_outputs + _optional_kernel_outputs(module, unused_inputs_list) +
                  ([env_record] if env_record != None else []) + ([fixup.marker] if fixup != None else []),
        unused_inputs_list = unused_inputs_list,
        mnemonic = mnemonic,
        progress_message = "Compiling Dart kernel module %s" % module.output.short_path,
        execution_requirements = {} if _is_manual(ctx) else {
            "supports-workers": "1",
            "requires-worker-protocol": "proto",
        },
        toolchain = None,
    )
    return excluded

def _modular_gate_inputs(ctx, target):
    """The target's Dart metadata, its own records and sources, and its dependency list behind the modular-kernel gate.

    A `dart_library` merged over a pub dependency cycle (`members`) is one
    compilation unit: it owns every member's package record and every member's
    `.dart` files, as rules_dart's module of the same library does
    (`library_module_inputs`), and its `deps` are the edges leaving the cycle.
    """
    dart_info = target[DartInfo]
    rule_deps = getattr(ctx.rule.attr, "deps", [])
    if type(rule_deps) != "list":
        rule_deps = [rule_deps]
    own_record = _own_package_record(dart_info)
    members = getattr(ctx.rule.attr, "members", None) or []
    if members:
        own_records = list(owned_package_records(dart_info))
        own_srcs = [
            f
            for member in members
            # lint-allow: depset-flatten one cycle member's own files, once, as rules_dart's module of the library reads them
            for f in member[DefaultInfo].files.to_list()
            if f.extension == "dart"
        ]
    else:
        own_records = [own_record] if own_record != None else []
        own_srcs = getattr(ctx.rule.files, "srcs_dir", []) if getattr(ctx.rule.attr, "srcs_dir", None) else getattr(ctx.rule.files, "srcs", [])
    return (
        dart_info,
        dart_info.package_name,
        dart_info.lib_root,
        own_records,
        own_srcs,
        rule_deps,
    )

def _opaque_reason(ctx, dart_info, package_name, lib_root, own_records, own_srcs, rule_deps):
    """Why the target compiles no module because its sources cannot be named, or None."""
    srcs_dir = getattr(ctx.rule.attr, "srcs_dir", None)
    if srcs_dir:
        if not (len(own_srcs) == 1 and own_srcs[0].is_directory):
            return "its `srcs_dir` is not one directory (a `dart_source_set`)"
        if not package_name or not own_records:
            return "it names no Dart package (`package_name`), so its sources have no `package:` URI"
        return None
    if getattr(ctx.rule.attr, "members", None):
        # A merged library names each source by the member package whose `lib/` holds it.
        for f in own_srcs:
            if package_of_source(f.short_path, own_records) == None:
                return "its source %s is in none of its members' `lib/`" % f.short_path
        return None

    # A depset is true when it is not empty; asking does not flatten it.
    if not hasattr(ctx.rule.attr, "srcs") and dart_info.transitive_srcs and len(rule_deps) == 0:
        return "its rule has no `srcs`, so its files are not known at analysis"
    if not own_srcs:
        return None
    if not package_name or not own_records:
        return "it names no Dart package (`package_name`), so its sources have no `package:` URI"
    prefix = package_lib_prefix(lib_root)
    for f in own_srcs:
        if not f.short_path.startswith(prefix):
            return "its source %s is outside its package's `lib/`; move it there, or into the executable's own `srcs`" % f.short_path
    return None

def _collect_dep_mod_infos(rule_deps):
    """The dep `FlutterKernelModuleInfo` values, or the labels of the deps that carry none."""
    dep_mod_infos = [
        dep[FlutterKernelModuleInfo]
        for dep in rule_deps
        if type(dep) == "Target" and FlutterKernelModuleInfo in dep
    ]
    if len(dep_mod_infos) != len(rule_deps):
        return [str(dep.label) for dep in rule_deps if type(dep) != "Target" or FlutterKernelModuleInfo not in dep]
    return dep_mod_infos

def _modular_consistency(label, own_records, rule_deps):
    """The package records, and why the direct edge cannot share one package config (None when it can).

    Returns `(records, reason)`: `records` is the
    `(own_records, transitive)` pair the module's package config is written
    from when the compile runs, with this target's record first (the config
    keeps the first record of a name, as `first_per_package` did over the
    flattened closure).
    """
    transitive = depset(
        transitive = [
            dep[DartInfo].transitive_packages
            for dep in rule_deps
            if type(dep) == "Target" and DartInfo in dep
        ],
    )
    records = (own_records, transitive)
    return records, _direct_records_reason(label, own_records, rule_deps)

def _modular_dep_closures(target, dep_kernels, rule_deps, own_srcs):
    """The postorder dep closures and ownership graphs propagated by the aspect."""
    dep_closure = depset(order = "postorder", transitive = [k.transitive_kmods for k in dep_kernels])
    dep_outline_closure = depset(order = "postorder", transitive = [k.transitive_koutlines for k in dep_kernels])
    upstream_excluded = depset(transitive = [k.closure_excluded for k in dep_kernels])
    cross_pkg_srcs = depset(transitive = [k.cross_pkg_srcs for k in dep_kernels])
    owned = depset(
        [(str(target.label), f.short_path) for f in own_srcs],
        transitive = [k.owned for k in dep_kernels],
    )
    edges = depset(
        [(str(target.label), str(dep.label)) for dep in rule_deps],
        transitive = [k.edges for k in dep_kernels],
    )
    return dep_closure, dep_outline_closure, upstream_excluded, cross_pkg_srcs, owned, edges

def _find_dep_base_dill(dep_kernels):
    """The first dep-seeded base dill triple, or empty defaults when no dep seeds one."""
    base_dill = None
    base_keys = None
    base_kmods = depset()
    for k in dep_kernels:
        kd = getattr(k, "base_dill", None)
        kk = getattr(k, "base_keys", None)
        if kd != None and kk != None:
            base_dill = kd
            base_keys = kk
            base_kmods = getattr(k, "base_kmods", depset())
            break
    return base_dill, base_keys, base_kmods

def _without_base_kmods(dep_closure, base_dill, base_keys, base_kmods):
    """`dep_closure` minus the modules a seeded base dill already holds (unchanged without one).

    A set difference, which a depset cannot express: the test (a terminal
    rule) expands both once. The difference is a `set`'s, which keeps the
    closure's order and runs no Starlark loop over it.
    """
    if base_dill == None or base_keys == None:
        return dep_closure

    # lint-allow: depset-flatten terminal: the base dill's modules, subtracted once per test
    base = base_kmods.to_list()
    if not base:
        return dep_closure

    # lint-allow: depset-flatten terminal: the test links its closure minus the base, once
    return depset(list(set(dep_closure.to_list()).difference(base)), order = "postorder")

def _recipe_id(ctx):
    return str(ctx.label)

def _recipes(ctx, dep_recipes, compiled):
    """The closure's recipes with this target's (`flavour_module_kernels`), or None outside an application's modules.

    Args:
        ctx: The aspect context.
        dep_recipes: `struct(ids, closure)` of the direct dependencies (`_modular_dep_state`), or None.
        compiled: `struct(tools, plain, twin, twin_tracked)` of the target's module, or None for a target with no
            sources of its own.
    """
    if dep_recipes == None:
        return None
    node = struct(
        id = _recipe_id(ctx),
        label = ctx.label,
        dep_ids = tuple(dep_recipes.ids),
        tools = compiled.tools if compiled else None,
        plain = compiled.plain if compiled else None,
        twin = compiled.twin if compiled else None,
        twin_tracked = compiled.twin_tracked if compiled else False,
    )
    return depset(order = "postorder", direct = [node], transitive = dep_recipes.closure)

def _header_only_module_info(closures, base):
    """The provider list for a target with no own sources: dep closures only.

    Args:
        closures: struct with the dep closures: `dep_closure`,
            `dep_outline_closure`, `upstream_excluded`, `cross_pkg_srcs`,
            `owned`, `edges` and `twins`.
        base: struct with the base dill triple seeded by deps: `base_dill`,
            `base_keys` and `base_kmods`.
    """
    return [
        FlutterKernelModuleInfo(
            kernel_info = DartKernelInfo(
                kmod = None,
                koutline = None,
                transitive_kmods = closures.dep_closure,
                transitive_koutlines = closures.dep_outline_closure,
                modular = True,
                closure_excluded = closures.upstream_excluded,
                cross_pkg_srcs = closures.cross_pkg_srcs,
                owned = closures.owned,
                edges = closures.edges,
                base_dill = base.base_dill,
                base_keys = base.base_keys,
                base_kmods = base.base_kmods,
                unseeded_base_kmods = depset(),
                **_closed_outline_fields(closures.dep_outline_inputs, closures.dep_static_outlines)
            ),
            registrant_twins = closures.twins,
            recipes = _recipes(closures.ctx, closures.recipes, None),
            recipe_id = _recipe_id(closures.ctx) if closures.recipes != None else None,
        ),
    ]

def _flutter_module_options(env, platform_dill, droppable, frontend_flags, extra_defines = [], native_assets = None):
    """The `flutter_kernel_module_action` options of a Flutter-target module compile.

    Args:
        env: struct(defines, flagfile): the environment of the compile (`module_dart_env` or `entry_dart_env`).
        platform_dill: The platform `.dill` the module compiles against.
        droppable: Whether the module is a dependency module the link may drop.
        frontend_flags: Extra frontend flags (`--track-widget-creation` for a tracking application).
        extra_defines: Defines after the environment's (the registrant twin's).
        native_assets: The native-assets mapping an entry embeds, or None.

    Returns:
        The `options` struct for `flutter_kernel_module_action`.
    """
    return struct(
        defines = env.defines + extra_defines,
        define_file = env.flagfile,
        exclude_non_sources = True,
        droppable = droppable,
        target = "flutter",
        platform_dill = platform_dill,
        libraries_json = None,
        libraries_platform = None,
        extra_libraries = ["ui", "nativewrappers"],
        scheme = APP_SCHEME,
        extra_frontend_flags = frontend_flags,
        native_assets = native_assets,
        unused_inputs = True,
    )

def _compile_main_kmod(ctx, tools, flutter_sdk_info, spec, twin = False):
    """Compile the target's own sources into the debug `.flutter.kmod` directory.

    Args:
        ctx: The aspect context.
        tools: The kernel tools struct matching `flutter_sdk_info`.
        flutter_sdk_info: `FlutterSdkInfo` from the active Flutter toolchain.
        spec: struct with the target's module inputs: `target_name`,
            `sources` (the target's own `struct(uri, file)` sources),
            `records` (the package records), `dep_outline_closure`
            `upstream_excluded`, `frontend_flags` and `dep_library_digests`.
        twin: Whether to compile the registrant twin: same inputs, distinct outputs, one more define.

    Returns:
        `(kmod, koutline, excluded, library_digests, part)`. The twin, which no
        dependant compiles against, writes no library digests. `part` is the
        compile's recipe for the application's per-flavour fix-up when
        `spec.record_env`, else None.
    """
    stem = spec.target_name + (".flutter_registrant" if twin else ".flutter")
    kmod = ctx.actions.declare_directory(stem + ".kmod")
    koutline = ctx.actions.declare_directory(stem + ".koutline")
    koutline_raw = ctx.actions.declare_directory(stem + ".koutline.raw")
    digest_srcs = [s.file for s in spec.sources]
    library_digests = None if twin else declare_library_digests(ctx, stem, koutline, digest_srcs)
    env = module_dart_env(ctx)
    extra_defines = [_TWIN_DEFINE] if twin else []

    # An application's module records what it reads of the environment: each flavour copies it, or compiles it again.
    env_record = ctx.actions.declare_file(stem + ".env", sibling = kmod) if spec.record_env else None
    unused = ctx.actions.declare_file(kmod.basename + ".unused_inputs", sibling = kmod) if spec.record_env else None
    excluded = flutter_kernel_module_action(
        ctx = ctx,
        tools = tools,
        module = struct(
            sources = spec.sources,
            packages = spec.records,
            dep_kmods = spec.dep_outline_closure,
            output = kmod,
            koutline = koutline_raw,
            closed_outline = spec.closed_outline,
            extra_inputs = None,
            closure_excluded = spec.upstream_excluded,
            library_digests = library_digests,
            dep_library_digests = spec.dep_library_digests,
            env_record = env_record,
            unused_inputs_list = unused,
        ),
        options = _flutter_module_options(
            env,
            flutter_sdk_info.platform_kernel_dill,
            True,
            spec.frontend_flags,
            extra_defines,
        ),
    )
    _publish_outline(ctx, koutline_raw, koutline)
    part = None
    if spec.record_env:
        part = struct(
            stem = stem,
            # A depset holds the recipe: its values are immutable.
            sources = tuple(spec.sources),
            records = (tuple(spec.records[0]), spec.records[1]),
            digest_srcs = tuple(digest_srcs),
            platform_dill = flutter_sdk_info.platform_kernel_dill,
            frontend_flags = tuple(spec.frontend_flags),
            extra_defines = tuple(extra_defines),
            shared = struct(
                kmod = kmod,
                koutline = koutline,
                excluded = excluded,
                unused = unused,
                env_record = env_record,
                library_digests = None if library_digests == None else struct(
                    koutline = library_digests.koutline,
                    root = library_digests.root,
                    keys = tuple(library_digests.keys),
                    shards = library_digests.shards,
                    files = tuple(library_digests.files),
                    inputs = library_digests.inputs,
                ),
            ),
        )
    return kmod, koutline, excluded, library_digests, part

def _link_flutter_test_base(ctx, target_name, package_name, kmod, dep_closure, base_dill, base_keys, base_kmods):
    """Seed the `flutter_test` base dill from the debug modules; returns the base triple."""
    if package_name == "flutter_test" and hasattr(ctx.executable, "_kernel_link"):
        base_dill = ctx.actions.declare_file(target_name + ".flutter_base.dill")
        base_keys = ctx.actions.declare_file(target_name + ".flutter_base.keys")

        # lint-allow: depset-flatten only the `flutter_test` package's own library seeds the base dill, once per configuration
        seed_modules = [kmod] + dep_closure.to_list()
        kernel_link_action(
            ctx,
            dep_closure,
            entry = None,
            output = base_dill,
            seed_modules = seed_modules,
            write_keys = base_keys,
        )
        base_kmods = depset(direct = [kmod], transitive = [dep_closure])
    return base_dill, base_keys, base_kmods

def _modular_dep_state(label, rule_deps, own_records, record_env = False):
    """The validated dependency kernel state, or why the target compiles no module.

    Collects the deps' `FlutterKernelModuleInfo` values and checks the closure
    agrees on one modular world. A debug program that reaches a target that
    fails them fails, with the reason this returns.

    Args:
        label: The target's label, for the reason.
        rule_deps: The target's dependency Targets.
        own_records: The `DartPackageInfo` records of the target's own packages: one, or one per member of a merged cycle.
        record_env: Whether the module is an application's, which collects its closure's recipes.

    Returns:
        struct(dep_kernels, records, twins, recipes), or
        a reason string when a dep compiles no module or the closure disagrees.
    """
    dep_mod_infos = _collect_dep_mod_infos(rule_deps)
    if dep_mod_infos and type(dep_mod_infos[0]) == "string":
        return "%s compiles no module: its dependencies %s carry no Flutter kernel module" % (label, ", ".join(dep_mod_infos))
    dep_kernels = [m.kernel_info for m in dep_mod_infos]

    for k in dep_kernels:
        if not k.modular:
            return getattr(k, "not_modular", None) or "%s compiles no module: a dependency compiles none" % label
    records, reason = _modular_consistency(label, own_records, rule_deps)
    if reason != None:
        return "%s compiles no module: %s" % (label, reason)
    return struct(
        dep_kernels = dep_kernels,
        records = records,
        twins = depset(transitive = [m.registrant_twins for m in dep_mod_infos if m.registrant_twins != None]),
        recipes = _dep_recipes(dep_mod_infos) if record_env else None,
    )

def _dep_recipes(dep_mod_infos):
    """The direct dependencies' recipe ids and closures, for `_recipes`."""
    for m in dep_mod_infos:
        if getattr(m, "recipe_id", None) == None:
            fail("an application's debug module depends on a module with no recipe: %s" % m.kernel_info.kmod)
    return struct(
        ids = [m.recipe_id for m in dep_mod_infos],
        closure = [m.recipes for m in dep_mod_infos],
    )

def _compile_target_kernels(ctx, tools, flutter_sdk_info, target_name, package_name, job):
    """Compiles a target's own module (and the SDK `flutter` package's registrant twin) and returns the provider list.

    Args:
        ctx: The aspect context.
        tools: The kernel tools struct matching `flutter_sdk_info`.
        flutter_sdk_info: `FlutterSdkInfo` from the active Flutter toolchain.
        target_name: The target's short name, for output paths.
        package_name: The target's `package:` name.
        job: struct with the target's module inputs: `lib_root`, `own_srcs`, `own_records`, `records`,
            `dep_closure`, `dep_outline_closure`, `upstream_excluded`,
            `cross_pkg_srcs`, `owned`, `edges`, `base_dill`, `base_keys`,
            `base_kmods`, `twins`, `frontend_flags`, `dep_library_digests` and
            `recipes` (the dependencies' recipes of an application's module, else None).
    """
    if not package_name:
        # A merged cycle names no one package: each source is named by the member package whose `lib/` holds it.
        root_of = {pkg.package_name: pkg.lib_root for pkg in job.own_records}
        sources = []
        for f in job.own_srcs:
            name = package_of_source(f.short_path, job.own_records)
            sources.append(library_module_source(name, root_of[name], f))
    else:
        sources = [library_module_source(package_name, job.lib_root, f) for f in job.own_srcs]
    spec = struct(
        target_name = target_name,
        sources = sources,
        records = job.records,
        dep_outline_closure = job.dep_outline_inputs if job.dep_outline_inputs != None else job.dep_outline_closure,
        closed_outline = ("static" if job.static_outline else True) if job.dep_outline_inputs != None else False,
        upstream_excluded = job.upstream_excluded,
        frontend_flags = job.frontend_flags,
        dep_library_digests = job.dep_library_digests,
        record_env = job.recipes != None,
    )
    kmod, koutline, excluded, library_digests, part = _compile_main_kmod(
        ctx = ctx,
        tools = tools,
        flutter_sdk_info = flutter_sdk_info,
        spec = spec,
    )
    twin = None
    twin_part = None
    if package_name == "flutter":
        twin_kmod, twin_koutline, twin_excluded, _, twin_part = _compile_main_kmod(ctx, tools, flutter_sdk_info, spec, True)
        twin = struct(
            plain = kmod,
            kmod = twin_kmod,
            koutline = twin_koutline,
            excluded = twin_excluded,
            tracked = bool(job.frontend_flags),
        )
    base_dill, base_keys, base_kmods = _link_flutter_test_base(
        ctx,
        target_name,
        package_name,
        kmod,
        job.dep_closure,
        job.base_dill,
        job.base_keys,
        job.base_kmods,
    )

    return [
        FlutterKernelModuleInfo(
            kernel_info = DartKernelInfo(
                kmod = kmod,
                koutline = koutline,
                library_digests = library_digests,
                transitive_kmods = depset(order = "postorder", direct = [kmod], transitive = [job.dep_closure]),
                transitive_koutlines = depset(order = "postorder", direct = [koutline], transitive = [job.dep_outline_closure]),
                modular = True,
                closure_excluded = depset(direct = [excluded], transitive = [job.upstream_excluded]),
                cross_pkg_srcs = job.cross_pkg_srcs,
                owned = job.owned,
                edges = job.edges,
                base_dill = base_dill,
                base_keys = base_keys,
                base_kmods = base_kmods,
                unseeded_base_kmods = depset(),
                **_closed_outline_fields(
                    depset([koutline]) if job.dep_outline_inputs != None and not job.static_outline else None,
                    depset(order = "postorder", direct = [koutline], transitive = [job.dep_outline_closure]) if job.static_outline else job.dep_static_outlines,
                )
            ),
            registrant_twins = depset(direct = [twin] if twin else [], transitive = [job.twins]),
            recipes = _recipes(ctx, job.recipes, struct(
                tools = tools,
                plain = part,
                twin = twin_part,
                twin_tracked = bool(job.frontend_flags),
            )),
            recipe_id = _recipe_id(ctx) if job.recipes != None else None,
        ),
    ] + ([OutputGroupInfo(flutter_registrant_twin = depset([twin.kmod, twin.koutline, twin.excluded]))] if twin else [])

def swap_flutter_registrant_twin(closure, twins):
    """Returns `closure` with the plain SDK `flutter` module replaced by its registrant twin.

    Args:
        closure: A depset of module `.kmod` Files (a `DartKernelInfo.transitive_kmods`).
        twins: The `FlutterKernelModuleInfo.registrant_twins` depset of the closure's root, or None.

    Returns:
        `closure` itself when there is no twin; otherwise a postorder depset in the same order.
    """

    # A depset is true when it is not empty; asking does not flatten it.
    if twins == None or not twins:
        return closure

    # lint-allow: depset-flatten the twins: one per SDK `flutter` module of the closure
    swap = {t.plain: t.kmod for t in twins.to_list()}

    # lint-allow: depset-flatten terminal: a debug application links its closure with the twin swapped in, once
    return depset([swap.get(f, f) for f in closure.to_list()], order = "postorder")

def _flutter_kernel_module_aspect_impl(target, ctx):
    # The application's aspect (it takes `track_widget_creation`) compiles modules only in a debug build: a profile
    # or release app compiles whole-program AOT. Its outputs carry an `.app_debug` stem so they never collide with
    # the `flutter_test` aspect's outputs for a library both reach in one configuration.
    app = hasattr(ctx.attr, "track_widget_creation")
    tracked = getattr(ctx.attr, "track_widget_creation", False)
    if DartInfo not in target or (app and ctx.var["COMPILATION_MODE"] != "dbg"):
        return _no_flutter_kernel_module()

    # A target that stands for a library (a merged pub cycle's member, a pub `test` package) is that library's
    # module, as in rules_dart's aspect: the library compiles once and every target naming it links the same module.
    library = getattr(ctx.rule.attr, "library", None)
    if type(library) == "Target" and FlutterKernelModuleInfo in library:
        return [library[FlutterKernelModuleInfo]]

    flutter_toolchain = ctx.toolchains["@rules_flutter//flutter:toolchain_type"]
    flutter_sdk_info = flutter_toolchain.flutter_sdk_info if flutter_toolchain else None
    if flutter_sdk_info == None or flutter_sdk_info.platform_kernel_dill == None:
        return _no_flutter_kernel_module("%s compiles no module: the Flutter toolchain has no debug platform kernel" % ctx.label)
    tools = flutter_kernel_tools_for(ctx, flutter_sdk_info)
    if tools == None:
        return _no_flutter_kernel_module(no_flutter_module_compiler_error(ctx.label, flutter_sdk_info))

    dart_info, package_name, lib_root, own_records, own_srcs, rule_deps = _modular_gate_inputs(ctx, target)
    opaque = _opaque_reason(ctx, dart_info, package_name, lib_root, own_records, own_srcs, rule_deps)
    if opaque != None:
        return _no_flutter_kernel_module("%s compiles no module: %s" % (ctx.label, opaque))

    dep = _modular_dep_state(ctx.label, rule_deps = rule_deps, own_records = own_records, record_env = app)
    if type(dep) == "string":
        return _no_flutter_kernel_module(dep)

    dep_closure, dep_outline_closure, upstream_excluded, cross_pkg_srcs, owned, edges = _modular_dep_closures(
        target,
        dep.dep_kernels,
        rule_deps,
        own_srcs,
    )
    base_dill, base_keys, base_kmods = _find_dep_base_dill(dep.dep_kernels)
    closed = _closed_outlines(ctx)

    # An external module is declared in full by every dependant and carried by no outline.
    static = closed and bool(own_srcs) and bool(target.label.workspace_name)
    dep_outline_inputs = closed_dep_outline_inputs(dep.dep_kernels, static) if closed else None
    dep_static_outlines = closed_dep_static_outlines(dep.dep_kernels) if closed else None

    if not own_srcs:
        return _header_only_module_info(
            closures = struct(
                ctx = ctx,
                recipes = dep.recipes,
                twins = dep.twins,
                dep_closure = dep_closure,
                dep_outline_closure = dep_outline_closure,
                dep_outline_inputs = dep_outline_inputs,
                dep_static_outlines = dep_static_outlines,
                upstream_excluded = upstream_excluded,
                cross_pkg_srcs = cross_pkg_srcs,
                owned = owned,
                edges = edges,
            ),
            base = struct(
                base_dill = base_dill,
                base_keys = base_keys,
                base_kmods = base_kmods,
            ),
        )

    return _compile_target_kernels(
        ctx = ctx,
        tools = tools,
        flutter_sdk_info = flutter_sdk_info,
        target_name = target.label.name + (".app_debug" if app else "") + (".tracked" if tracked else ""),
        package_name = package_name,
        job = struct(
            lib_root = lib_root,
            own_srcs = own_srcs,
            own_records = own_records,
            records = dep.records,
            dep_closure = dep_closure,
            dep_outline_closure = dep_outline_closure,
            dep_outline_inputs = dep_outline_inputs,
            dep_static_outlines = dep_static_outlines,
            static_outline = static,
            upstream_excluded = upstream_excluded,
            cross_pkg_srcs = cross_pkg_srcs,
            owned = owned,
            edges = edges,
            base_dill = base_dill,
            base_keys = base_keys,
            base_kmods = base_kmods,
            twins = dep.twins,
            frontend_flags = [TRACK_WIDGET_CREATION_FLAG] if tracked else [],
            dep_library_digests = dep_library_digests(dep.dep_kernels),
            recipes = dep.recipes,
        ),
    )

def _module_aspect(extra_attrs):
    """Builds a module aspect over `deps`.

    Args:
        extra_attrs: Attrs added to the aspect's own: the `track_widget_creation` parameter makes it a
            `flutter_application` aspect, which registers nothing outside a debug build.

    Returns:
        The aspect compiling each `DartInfo` library into a modular `.flutter.kmod` directory.
    """
    return aspect(
        implementation = _flutter_kernel_module_aspect_impl,
        attr_aspects = ["deps", "library"],
        attrs = KERNEL_MODULE_ATTRS | EXECUTABLE_DEFINES_ATTRS | extra_attrs | {
            "_extra_dart_defines": attr.label(
                doc = "The //flutter:extra_dart_defines build setting, read for the aspect's module compiles.",
                default = Label("//flutter:extra_dart_defines"),
                providers = [BuildSettingInfo],
            ),
        },
        toolchains = [
            "@rules_flutter//flutter:toolchain_type",
        ] + MODULAR_KERNEL_TOOLCHAINS,
        doc = "Compiles each DartInfo library in a dependency closure into a modular .flutter.kmod directory.",
    )

flutter_kernel_module_aspect = _module_aspect({})
flutter_app_kernel_module_aspect = _module_aspect(_TRACK_ATTR)

def _compile_flutter_entry_module(
        ctx,
        tools,
        sources,
        packages,
        dep_kernels,
        entry_name,
        platform_dill,
        frontend_flags = [],
        native_assets = None):
    """Compiles one Flutter entry module against dependency outlines.

    Shared by the built-in test/app compiles below and the public custom-kernel
    functions: the entry module sees only the dependency outlines (never their
    sources), so a body-only edit to a library recompiles that library's module
    plus the entry/link actions — never the whole program. `frontend_flags` are the entry's extra
    frontend flags (`--track-widget-creation` for a tracking application).

    The entry compiles with the environment its `deps` were configured with (`entry_dart_env`), so it and every
    dependency module see the same defines. A value may hold a comma. `native_assets` is the program's
    native-assets mapping, which the entry embeds as `frontend_server --native-assets` embeds it in a whole program.
    """
    env = entry_dart_env(ctx)
    dep_outline_closure = depset(
        order = "postorder",
        transitive = [k.transitive_koutlines for k in dep_kernels],
    )
    cross_pkg_srcs = depset(
        transitive = [k.cross_pkg_srcs for k in dep_kernels],
    )
    entry = ctx.actions.declare_directory(entry_name)
    flutter_kernel_module_action(
        ctx = ctx,
        tools = tools,
        module = struct(
            sources = sources,
            # The compiler writes the config from `--record`s, keeping the first record of each name as
            # `first_per_package` does, so no JSON is formatted here. It writes nothing for no record.
            packages = (packages, depset()) if packages else [],
            dep_kmods = dep_outline_closure,
            output = entry,
            koutline = None,
            extra_inputs = cross_pkg_srcs,
            closure_excluded = depset(
                transitive = [k.closure_excluded for k in dep_kernels],
            ),
        ),
        options = _flutter_module_options(env, platform_dill, False, frontend_flags, native_assets = native_assets),
    )
    return entry

def _link_flutter_test_entry_module(ctx, dep_kernels, entry, output):
    """Links a test entry module, delta-linking against the flutter_test base dill.

    Returns the base dill linked against, or `None` when no base dill applies.
    Shared by the built-in test compile below and the public custom test kernel.
    """
    dep_closure = depset(
        order = "postorder",
        transitive = [k.transitive_kmods for k in dep_kernels],
    )
    base_dill, base_keys, base_kmods = _find_dep_base_dill(dep_kernels)
    kernel_link_action(
        ctx,
        _without_base_kmods(dep_closure, base_dill, base_keys, base_kmods),
        entry,
        output,
        base_keys = base_keys,
    )
    return base_dill

def flutter_closure_packages(deps):
    """The package records of a program's closure, read once.

    A program (a terminal rule) needs its closure's records for its package
    config, its agreement check and its modular-consistency check. This
    expands them once. When every name appears once, which is the common
    case, the records already are one per name and agree, so
    `collect_packages`' merge is the identity and is skipped; otherwise it
    runs as before.

    Args:
      deps: The program's dependency Targets, each providing `DartInfo`.

    Returns:
      `struct(raw, packages, names)`: `raw` the records in closure order with
      duplicates, `packages` the merged records (`collect_packages`), and
      `names` a dict of every package name in the closure.
    """

    # lint-allow: depset-flatten terminal: a program reads its closure's package records once
    raw = depset(transitive = [dep[DartInfo].transitive_packages for dep in deps]).to_list()
    names = {pkg.package_name: True for pkg in raw}
    packages = raw if len(names) == len(raw) else collect_packages(deps)
    return struct(raw = raw, packages = packages, names = names)

def _no_shared_source(own_paths, owned):
    """Whether no own source is listed by a library and no source by two: `duplicated_source_owners` is None then.

    `owned` holds distinct `(label, short_path)` pairs, so each path having
    one owner is each path appearing once. One pass, instead of the per-path
    owner sets the precise check builds.
    """
    paths = {path: True for _, path in owned}
    if len(paths) != len(owned):
        return False
    for path in own_paths:
        if path in paths:
            return False
    return True

def flutter_module_tools(ctx, flutter_sdk_info, own_files, packages, what = None, closure = None):
    """The kernel tools a debug Flutter program compiles its entry module with, failing when it cannot.

    A debug `flutter_test`, `flutter_application` and `flutter_kernel_target`
    compile their entry module against the closure's outlines and link the
    modules; there is no other way to build their kernel. Every shape that
    cannot fails here at analysis, naming the target and each reason.

    Args:
      ctx: The rule context.
      flutter_sdk_info: `FlutterSdkInfo` from the active Flutter toolchain.
      own_files: The target's own `.dart` files (`[ctx.file.main] + ctx.files.srcs`), `main` first.
        A `main` that a library in `deps` lists is that library's, not the target's
        (`entry_point_library`): the entry module takes it from the library's module.
      packages: The synthesized `DartPackageInfo` list for the target.
      what: Optional name of the calling function, for a custom rule's message.
      closure: The `flutter_closure_packages` of `deps`, when the caller has it; read here otherwise.

    Returns:
      The kernel tools struct from `flutter_kernel_tools_for`.
    """
    who = "%s (%s)" % (ctx.label, what) if what else str(ctx.label)
    deps = module_deps_of(ctx)
    if flutter_sdk_info == None or flutter_sdk_info.platform_kernel_dill == None:
        fail("%s compiles Flutter kernel modules, which needs a Flutter toolchain with a debug platform kernel (`platform_kernel_dill`)." % who)
    tools = required_flutter_kernel_tools(ctx, flutter_sdk_info)

    reasons = []
    infos = [dep[FlutterKernelModuleInfo] if FlutterKernelModuleInfo in dep else None for dep in deps]
    missing = [str(dep.label) for dep, info in zip(deps, infos) if info == None]
    if missing:
        reasons.append("%s carry no Flutter kernel module: put them under `deps` with `flutter_kernel_module_aspect` applied" % ", ".join(missing))
    dep_kernels = [info.kernel_info for info in infos if info != None]
    not_modular = [k for k in dep_kernels if not k.modular]
    if not_modular:
        reasons.append(getattr(not_modular[0], "not_modular", None) or "a dependency compiles no module")

    # The merged records name one root per package; the closure's own records may not, when two branches below
    # disagree, which each library's module checks only across its direct edge.
    if closure == None:
        closure = flutter_closure_packages([dep for dep in deps if DartInfo in dep])

    # With every name once, the closure's records can only disagree on the root package, which the merged
    # records (and `synthesize_app_package`'s foreign-root check) already answer.
    split = len(closure.names) != len(closure.raw)

    # Expanded only when a source can have two owners, or a message names who owns a root.
    owned = depset(transitive = [k.owned for k in dep_kernels])

    # A message names who brings each root in: the program for its own sources, else a library owning one under it.
    own_owned = [(str(ctx.label), f.short_path) for f in own_files]

    # lint-allow: depset-flatten a failing program only: the message names a library owning a source under the root
    find_owner = lambda root: _root_owner(own_owned, root) or _root_owner(owned.to_list(), root)

    # A dependency that compiles no module has said why (a two-roots conflict under it among the reasons), and
    # carries no owned sources to name the roots by: its reason stands alone.
    for records in ([] if not_modular else [packages] + ([closure.raw] if split else [])):
        if not kernel_packages_consistent(records):
            reasons.append(
                _two_roots_reason([(pkg, None) for pkg in records], find_owner) or
                "one package of its closure has two roots, or two packages sit at the workspace root: a package config names one root per package",
            )
            break

    # Read only when a source has two owners (`duplicated_source_owners` takes a depset).
    edges = depset(transitive = [k.edges for k in dep_kernels])

    # A `main` that a library in `deps` lists is that library's: the entry takes it from the library's module.
    main = own_files[0] if own_files else None
    entry_point = entry_point_library(main, deps)
    own_paths = [f.short_path for f in own_files if entry_point == None or f != entry_point.file]
    duplicate = None

    # A clean closure answers from its owner keys that no source has two owners; only another closure, or an own
    # source in a closure package's `lib/`, expands every source of the closure.
    if shared_source_scan_needed([dep[DartInfo] if DartInfo in dep else None for dep in deps], own_paths):
        # lint-allow: depset-flatten terminal: a program whose closure is not clean checks once that no source has two owners
        owned_list = owned.to_list()
        if not _no_shared_source(own_paths, owned_list):
            duplicate = duplicated_source_owners(own_paths, owned_list, edges)
    if duplicate != None:
        reasons.append(duplicated_source_message(duplicate, str(ctx.label), main))
    if reasons:
        fail("%s compiles Flutter kernel modules, and cannot:\n%s" % (who, "\n".join(["  - " + r for r in reasons])))
    return tools

def compile_flutter_modular_test_kernel(
        ctx,
        flutter_sdk_info,
        tools,
        bootstrap,
        staged_comparator,
        lib_root,
        packages,
        output,
        native_assets = None):
    """Compiles a `flutter_test`'s entry module and links it with dependency modules.

    Compiles against the debug `platform_kernel_dill` without product defines so
    The module compiler preserves `AssertStatement` and `AssertInitializer` nodes in
    both `.flutter.kmod` / `.flutter.koutline` and `.flutter_entry.kmod` (matching
    `--enable-asserts` in a whole-program `-c dbg` compile), which fire at runtime
    under `flutter_tester --enable-checked-mode`.

    Args:
      ctx: The `flutter_test` rule context.
      flutter_sdk_info: `FlutterSdkInfo` from the active Flutter toolchain.
      tools: The kernel tools struct returned by `flutter_module_tools`.
      bootstrap: The generated `<name>_bootstrap.dart` File (entry point).
      staged_comparator: Optional staged `<name>.golden_comparator.dart` File.
      lib_root: The test package's `lib_root` from `derive_lib_root`.
      packages: The synthesized `DartPackageInfo` list for the test.
      output: The linked `.dill` File to produce.
      native_assets: The test's native-assets mapping (`native_assets.json`), embedded in the entry, or None.

    Returns:
      The `base_dill` File from the transitive SDK packages if present, or `None`.
    """
    sources = [
        struct(uri = app_scheme_location(bootstrap).uri, file = bootstrap),
    ]
    if staged_comparator != None:
        sources.append(struct(uri = app_scheme_location(staged_comparator).uri, file = staged_comparator))
    sources.append(struct(
        uri = app_main_location(ctx.attr.package_name, lib_root, ctx.file.main).uri,
        file = ctx.file.main,
    ))
    for f in ctx.files.srcs:
        if f == ctx.file.main:
            continue
        sources.append(struct(
            uri = app_main_location(ctx.attr.package_name, lib_root, f).uri,
            file = f,
        ))

    # A `main` a library in `deps` lists comes from that library's module; the bootstrap imports it.
    sources = entry_sources_from_library(sources, entry_point_library(ctx.file.main, ctx.attr.deps))

    dep_kernels = [
        dep[FlutterKernelModuleInfo].kernel_info
        for dep in ctx.attr.deps
        if FlutterKernelModuleInfo in dep
    ]
    entry = _compile_flutter_entry_module(
        ctx,
        tools,
        sources,
        packages,
        dep_kernels,
        ctx.label.name + ".flutter_entry.kmod",
        flutter_sdk_info.platform_kernel_dill,
        native_assets = native_assets,
    )
    return _link_flutter_test_entry_module(ctx, dep_kernels, entry, output)

def flutter_closure_twins(ctx):
    """The registrant twins of the closure of `module_deps_of(ctx)`, as a list (empty when it holds no twin)."""
    infos = [d[FlutterKernelModuleInfo] for d in module_deps_of(ctx) if FlutterKernelModuleInfo in d]

    # lint-allow: depset-flatten terminal, and bounded: one twin per SDK `flutter` module of the closure
    return depset(transitive = [getattr(i, "registrant_twins", None) or depset() for i in infos]).to_list()

def _flavour_fixup(ctx, node, part, env, dep_outlines, deps):
    """Registers the per-flavour fix-up of one shared module (`flavour_module_kernels`).

    Args:
        ctx: The application's rule context.
        node: The module's recipe.
        part: `node.plain` or `node.twin`.
        env: The flavour's environment (`entry_dart_env`).
        dep_outlines: The flavour's outline closure of the module's dependencies.
        deps: The flavour's struct of each direct dependency.

    Returns:
        struct(kmod, koutline, excluded, marker, library_digests).
    """
    stem = "%s.flavour/%s/%s/%s" % (ctx.label.name, node.label.repo_name or "_main", node.label.package or "_", part.stem)
    kmod = ctx.actions.declare_directory(stem + ".kmod")
    koutline = ctx.actions.declare_directory(stem + ".koutline")
    koutline_raw = ctx.actions.declare_directory(stem + ".koutline.raw")
    marker = ctx.actions.declare_file(stem + ".fixup")
    library_digests = declare_library_digests(ctx, stem, koutline, part.digest_srcs) if part.shared.library_digests != None else None
    digest_deps = [d for d in deps if d.library_digests != None]
    excluded = flutter_kernel_module_action(
        ctx = ctx,
        tools = node.tools,
        module = struct(
            sources = list(part.sources),
            packages = (list(part.records[0]), part.records[1]),
            dep_kmods = dep_outlines,
            output = kmod,
            koutline = koutline_raw,
            extra_inputs = None,
            library_digests = library_digests,
            dep_library_digests = [d.library_digests for d in digest_deps],
            fixup = struct(
                shared = part.shared,
                marker = marker,
                deps = depset(order = "postorder", transitive = [d.fixup_deps for d in deps]),
                dep_digests = [(d.library_digests.koutline, d.shared_digests.root) for d in digest_deps],
                inputs = depset(
                    [part.shared.kmod, part.shared.koutline, part.shared.excluded, part.shared.unused, part.shared.env_record] +
                    (list(part.shared.library_digests.files) if part.shared.library_digests != None else []),
                    transitive = [d.markers for d in deps] + [d.shared_digests.inputs for d in digest_deps],
                ),
            ),
        ),
        options = _flutter_module_options(env, part.platform_dill, True, list(part.frontend_flags), list(part.extra_defines)),
    )
    _publish_outline(ctx, koutline_raw, koutline)
    return struct(kmod = kmod, koutline = koutline, excluded = excluded, marker = marker, library_digests = library_digests)

def flavour_module_kernels(ctx, infos):
    """An application's debug modules for its flavour, fixed up from the shared ones.

    An application's debug modules compile once, without its environment (its defines, flavor and `dart_defines`),
    on `module_deps`, and every flavour shares them. Each records what its compile read of the environment. Per
    flavour, each module is fixed up, in the closure's order: a module that read no key the flavour sets otherwise,
    and used nothing of a dependency the flavour compiled again that changed, is copied (its bytes are what it
    compiles to in the flavour); any other compiles again with the flavour's environment, exactly as without
    sharing. `package:flutter`, whose `appFlavor` reads `FLUTTER_APP_FLAVOR`, compiles again for every flavor.

    Args:
        ctx: The application's rule context.
        infos: The `FlutterKernelModuleInfo` of each module dependency.

    Returns:
        A struct per entry of `infos`: `transitive_koutlines`, `transitive_kmods` and `twins` of the flavour.
    """
    env = entry_dart_env(ctx)

    # lint-allow: depset-flatten terminal: an application fixes up each module of its closure for its flavour, once
    nodes = depset(order = "postorder", transitive = [i.recipes for i in infos]).to_list()
    done = {}
    for node in nodes:
        deps = [done[d] for d in node.dep_ids]
        dep_outlines = depset(order = "postorder", transitive = [d.transitive_koutlines for d in deps])
        dep_kmods = depset(order = "postorder", transitive = [d.transitive_kmods for d in deps])
        fixup_deps = depset(order = "postorder", transitive = [d.fixup_deps for d in deps])
        markers = depset(transitive = [d.markers for d in deps])
        twins = depset(transitive = [d.twins for d in deps])
        if node.plain == None:
            done[node.id] = struct(
                transitive_koutlines = dep_outlines,
                transitive_kmods = dep_kmods,
                fixup_deps = fixup_deps,
                markers = markers,
                twins = twins,
                library_digests = None,
                shared_digests = None,
            )
            continue
        plain = _flavour_fixup(ctx, node, node.plain, env, dep_outlines, deps)
        twin = None
        if node.twin != None:
            fixed = _flavour_fixup(ctx, node, node.twin, env, dep_outlines, deps)
            twin = struct(plain = plain.kmod, kmod = fixed.kmod, koutline = fixed.koutline, excluded = fixed.excluded, tracked = node.twin_tracked)
        done[node.id] = struct(
            transitive_koutlines = depset(order = "postorder", direct = [plain.koutline], transitive = [dep_outlines]),
            transitive_kmods = depset(order = "postorder", direct = [plain.kmod], transitive = [dep_kmods]),
            fixup_deps = depset(
                order = "postorder",
                direct = [struct(outline = plain.koutline, marker = plain.marker, shared_outline = node.plain.shared.koutline)],
                transitive = [fixup_deps],
            ),
            markers = depset([plain.marker], transitive = [markers]),
            twins = depset([twin] if twin else [], transitive = [twins]),
            library_digests = plain.library_digests,
            shared_digests = node.plain.shared.library_digests,
        )
    return [done[i.recipe_id] for i in infos]

def compile_flutter_modular_app_kernel(
        ctx,
        tools,
        lib_root,
        packages,
        output,
        platform_dill,
        debug = None,
        native_assets = None,
        fixes_up_flavour = False):
    """Compiles a Flutter kernel target's entry module and links it with dependency modules and `platform_dill`.

    Args:
      ctx: The rule context (`flutter_kernel_target`, etc.).
      tools: The kernel tools struct returned by `flutter_module_tools`.
      lib_root: The app package's `lib_root` from `derive_lib_root`.
      packages: The synthesized `DartPackageInfo` list for the app.
      output: The linked `.dill` File to produce (with `platform_dill` prepended).
      platform_dill: The platform `.dill` File to compile and link against.
      debug: None, or `struct(files, twins, flags)`: the staged agent, native agent and registrant
        Files compiled into the entry module under their constant URIs, the closure's
        registrant twins, which the link uses in place of the plain SDK `flutter` module, and the
        entry's extra frontend flags (`--track-widget-creation`, as the closure's modules carry).
      native_assets: The program's native-assets mapping (`native_assets.json`), embedded in the entry, or None.
      fixes_up_flavour: Whether the modules are an application's shared ones, which its flavour fixes up
        (`flavour_module_kernels`) before the entry compiles against them and the link links them.
    """
    own = [ctx.file.main] + [f for f in ctx.files.srcs if f != ctx.file.main]
    sources = [struct(uri = app_main_location(ctx.attr.package_name, lib_root, f).uri, file = f) for f in own]

    # A `main` a library in `deps` lists is that library's: the entry names it by the library's
    # `package:` URI and the module compiler links it from that library's module.
    sources = entry_sources_from_library(sources, entry_point_library(ctx.file.main, module_deps_of(ctx)))
    sources += [struct(uri = app_scheme_location(f).uri, file = f) for f in (debug.files if debug else [])]
    twins = depset(debug.twins) if debug else None

    infos = [dep[FlutterKernelModuleInfo] for dep in module_deps_of(ctx) if FlutterKernelModuleInfo in dep]
    dep_kernels = [info.kernel_info for info in infos]
    if fixes_up_flavour:
        flavour = flavour_module_kernels(ctx, infos)
        dep_kernels = [
            struct(
                transitive_koutlines = f.transitive_koutlines,
                transitive_kmods = f.transitive_kmods,
                cross_pkg_srcs = k.cross_pkg_srcs,
                closure_excluded = k.closure_excluded,
            )
            for f, k in zip(flavour, dep_kernels)
        ]
        if debug:
            twins = depset(transitive = [f.twins for f in flavour])
    entry = _compile_flutter_entry_module(
        ctx,
        tools,
        sources,
        packages,
        dep_kernels,
        ctx.label.name + ".flutter_entry.kmod",
        platform_dill,
        debug.flags if debug else [],
        native_assets = native_assets,
    )
    dep_closure = swap_flutter_registrant_twin(
        depset(order = "postorder", transitive = [k.transitive_kmods for k in dep_kernels]),
        twins,
    )
    kernel_link_action(
        ctx,
        dep_closure,
        entry,
        output,
        platform_dill = platform_dill,
    )

FLUTTER_MODULAR_KERNEL_ATTRS = {
    "deps": attr.label_list(
        doc = "DartInfo dependencies, compiled once each by `flutter_kernel_module_aspect`.",
        providers = [DartInfo],
        aspects = [flutter_kernel_module_aspect],
        # The kernel's own `defines` are the closure's configuration, so every module compiles with them.
        cfg = defines_transition,
    ),
    "defines": attr.string_list(
        doc = "Dart environment defines (`KEY=VALUE`) of the kernel: its dependency modules and its entry compile with them, followed by the global `//flutter:extra_dart_defines`. A value may hold a comma.",
        default = [],
    ),
    "_extra_dart_defines": attr.label(
        doc = "The //flutter:extra_dart_defines build setting, appended after the kernel's own `defines`.",
        default = Label("//flutter:extra_dart_defines"),
        providers = [BuildSettingInfo],
    ),
    "_allowlist_function_transition": attr.label(
        doc = "Function-transition allowlist the `deps` edge's platform transition requires.",
        default = "@bazel_tools//tools/allowlists/function_transition_allowlist",
    ),
} | KERNEL_MODULE_ATTRS

FLUTTER_MODULAR_KERNEL_TOOLCHAINS = [
    "@rules_flutter//flutter:toolchain_type",
] + MODULAR_KERNEL_TOOLCHAINS

def _flutter_modular_custom_tools(ctx, deps, own_files, packages, what):
    """Resolves the debug SDK and kernel tools for a custom modular kernel, or fails.

    Every shape the built-in rules refuse fails here with the same reasons
    (see `flutter_module_tools`). A custom kernel takes no native-assets
    mapping, so a closure with code assets (a build hook's output or a
    `dart_code_asset`) fails too.

    Args:
      ctx: The custom rule context. Must merge `FLUTTER_MODULAR_KERNEL_ATTRS`.
      deps: The custom rule's dependency Targets.
      own_files: The entry's own `.dart` Files.
      packages: The `DartPackageInfo` list for the entry compile.
      what: The calling function name, for error messages.

    Returns:
      `(flutter_sdk_info, tools)` usable with `_compile_flutter_entry_module`.
    """
    flutter_toolchain = ctx.toolchains["@rules_flutter//flutter:toolchain_type"]
    flutter_sdk_info = flutter_toolchain.flutter_sdk_info if flutter_toolchain else None
    if collect_native_assets(deps):
        fail("%s: %s takes no native-assets mapping, and its closure has code assets (a build hook's output or a `dart_code_asset`); build the program with `flutter_test` or `flutter_application`, whose entry module embeds the mapping" % (ctx.label, what))
    return flutter_sdk_info, flutter_module_tools(ctx, flutter_sdk_info, own_files, packages, what = what)

def _custom_dep_kernels(ctx, deps, what):
    """Returns the debug `DartKernelInfo` list for a custom kernel's deps, or fails."""
    dep_kernels = [
        dep[FlutterKernelModuleInfo].kernel_info
        for dep in deps
        if FlutterKernelModuleInfo in dep
    ]
    if len(dep_kernels) != len(deps):
        fail("%s: %s needs every dep to carry FlutterKernelModuleInfo (put them under `deps` with `%s` applied); got %d of %d" % (ctx.label, what, "flutter_kernel_module_aspect", len(dep_kernels), len(deps)))
    return dep_kernels

def flutter_modular_test_kernel(ctx, *, test_uri, deps, output, use_base_dill = False):
    """Compiles a custom modular test kernel runnable by `flutter_prebuilt_test`.

    Writes a `flutter_test`-compatible bootstrap importing `test_uri` (plus the
    golden comparator when one is configured), compiles it as an entry module
    against the dependency outlines, and links it — the same protocol the
    built-in `flutter_test` rule's modular path uses. The test runs under the
    prebuilt `flutter_tester` binary with no SDK source needed at runtime.

    By default (`use_base_dill = False`, as in rules_dart's
    `modular_executable_kernel`) the link is complete: every reachable
    dependency module lands in `output`, which runs under
    `flutter_prebuilt_test(dill = ...)` with no `base_dill`. With
    `use_base_dill = True` the kernel delta-links against the `flutter_test`
    base dill instead — a smaller per-test dill sharing one SDK base across
    many tests — and the returned base dill must reach `flutter_prebuilt_test`'s
    `base_dill`, exactly as a `flutter_test` kernel's `test_base_kernel` must:
    the delta is incomplete without it.

    Args:
      ctx: The custom rule context. Must merge `FLUTTER_MODULAR_KERNEL_ATTRS`
        (and `FLUTTER_TEST_BOOTSTRAP_ATTRS` when the caller wants a configurable
        golden comparator) and resolve `FLUTTER_MODULAR_KERNEL_TOOLCHAINS`.
        Pass `ctx.attr.deps` as `deps` so the eligibility check sees the same
        closure the aspect ran over.
      test_uri: The `package:` URI of the test library the bootstrap imports.
      deps: The custom rule's dependency Targets.
      output: The linked test `.dill` File to produce.
      use_base_dill: When True, delta-link against the shared `flutter_test`
        base dill and return it; otherwise link a complete kernel and return
        None.

    Returns:
      The `base_dill` File linked against when `use_base_dill` is True and a
      dependency provides one (`flutter_prebuilt_test`'s `base_dill`), or
      `None` — always `None` with the default complete link.
    """
    bootstrap = ctx.actions.declare_file(ctx.label.name + "_modular_bootstrap.dart")
    staged_comparator = flutter_test_bootstrap_action(ctx, test_uri, bootstrap)
    sources = [
        struct(uri = app_scheme_location(bootstrap).uri, file = bootstrap),
    ]
    own_files = [bootstrap]
    if staged_comparator != None:
        sources.append(struct(uri = app_scheme_location(staged_comparator).uri, file = staged_comparator))
        own_files.append(staged_comparator)
    packages = collect_packages(deps)
    dep_kernels = _custom_dep_kernels(ctx, deps, "flutter_modular_test_kernel")
    flutter_sdk_info, tools = _flutter_modular_custom_tools(
        ctx,
        deps,
        own_files,
        packages,
        "flutter_modular_test_kernel",
    )
    entry = _compile_flutter_entry_module(
        ctx,
        tools,
        sources,
        packages,
        dep_kernels,
        ctx.label.name + ".flutter_entry.kmod",
        flutter_sdk_info.platform_kernel_dill,
    )
    if use_base_dill:
        return _link_flutter_test_entry_module(ctx, dep_kernels, entry, output)
    dep_closure = depset(
        order = "postorder",
        transitive = [k.transitive_kmods for k in dep_kernels],
    )
    kernel_link_action(ctx, dep_closure, entry, output)
    return None

def flutter_modular_app_kernel(ctx, *, main, package_name, srcs, deps, output, use_base_dill = False):
    """Compiles a custom modular app kernel: the app's own sources plus dependency modules.

    Synthesizes the `package:<package_name>/` mapping for `main`/`srcs` (the same
    mapping the built-in app rules build), compiles them as the entry module
    against the dependency outlines, and links everything with the debug
    `platform_kernel_dill` prepended — the same protocol the built-in
    `flutter_kernel_target` modular path uses.

    By default (`use_base_dill = False`, as in rules_dart's
    `modular_executable_kernel`) the link is complete. With `use_base_dill =
    True` the kernel delta-links against a shared base dill when a dependency
    provides one, and the returned base dill must be kept alongside the kernel
    at run time.

    Args:
      ctx: The custom rule context. Must merge `FLUTTER_MODULAR_KERNEL_ATTRS`
        and resolve `FLUTTER_MODULAR_KERNEL_TOOLCHAINS`. Pass `ctx.attr.deps`
        as `deps` so the eligibility check sees the same closure the aspect ran
        over.
      main: The app's entry-point File.
      package_name: The `package:` name `main`/`srcs` are reachable under.
      srcs: The app's own `.dart` Files (may include `main`).
      deps: The custom rule's dependency Targets.
      output: The linked app `.dill` File to produce.
      use_base_dill: When True, delta-link against the shared base dill and
        return it; otherwise link a complete kernel and return None.

    Returns:
      The shared `base_dill` File if `use_base_dill` is True and a dependency
      provides one, or None.
    """
    lib_root = derive_lib_root(ctx.label.workspace_root, ctx.label.package)
    packages = synthesize_app_package(
        ctx.label,
        collect_packages(deps),
        package_name,
        lib_root,
        "",
    )
    sources = [
        struct(
            uri = app_main_location(package_name, lib_root, main).uri,
            file = main,
        ),
    ]
    own_files = [main]
    for f in srcs:
        if f == main:
            continue
        sources.append(struct(
            uri = app_main_location(package_name, lib_root, f).uri,
            file = f,
        ))
        own_files.append(f)
    sources = entry_sources_from_library(sources, entry_point_library(main, deps))
    dep_kernels = _custom_dep_kernels(ctx, deps, "flutter_modular_app_kernel")
    flutter_sdk_info, tools = _flutter_modular_custom_tools(
        ctx,
        deps,
        own_files,
        packages,
        "flutter_modular_app_kernel",
    )
    entry = _compile_flutter_entry_module(
        ctx,
        tools,
        sources,
        packages,
        dep_kernels,
        ctx.label.name + ".flutter_entry.kmod",
        flutter_sdk_info.platform_kernel_dill,
    )
    dep_closure = depset(
        order = "postorder",
        transitive = [k.transitive_kmods for k in dep_kernels],
    )
    base_dill, base_keys, base_kmods = _find_dep_base_dill(dep_kernels) if use_base_dill else (None, None, depset())
    dep_closure = _without_base_kmods(dep_closure, base_dill, base_keys, base_kmods)
    kernel_link_action(
        ctx,
        dep_closure,
        entry,
        output,
        platform_dill = flutter_sdk_info.platform_kernel_dill,
        base_keys = base_keys,
    )
    return base_dill
