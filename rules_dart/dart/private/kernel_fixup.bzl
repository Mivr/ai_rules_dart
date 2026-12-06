"""A `dart_test`'s modules, fixed up from the modules a binary links.

A binary compiles each library's module once, with `dart.vm.product` true, and records what the compile read of the
environment (`DartKernelInfo.recipes`). A test needs `dart.vm.product` false. A module whose compile read no key and
lowered no `await for` by it is the same bytes either way, so the test compiles it again as a fix-up
(`--fixup-of`): the module compiler copies the shared module when that holds, and compiles it with the test's
environment otherwise (a module that reads the key, one whose dependency compiled again and which used it, or one
whose record is missing, which is no record at all and reads the whole environment).
"""

load("//dart:providers.bzl", "DartKernelInfo")
load("//dart/private:dart_kernel.bzl", "kernel_module_action")
load("//dart/private:kernel_params.bzl", "kernel_compile_settings", "kernel_module_inputs", "kernel_module_outputs")

visibility(["//dart/..."])

def _fix_up(ctx, node, deps, unused, product):
    """Registers the fix-up of one module; returns what its dependants and the link read."""
    stem = "%s.flavour/%s/%s" % (ctx.label.name, node.stem, node.name)
    kmod = ctx.actions.declare_directory(stem + ".kmod")
    koutline = ctx.actions.declare_directory(stem + ".koutline")
    marker = ctx.actions.declare_file(stem + ".fixup")
    outlines = depset(order = "postorder", transitive = [d.transitive_koutlines for d in deps])
    dep_fixups = depset(order = "postorder", transitive = [d.fixup_deps for d in deps])
    shared = node.shared
    c = node.compile
    kernel_module_action(
        ctx,
        node.tools,
        kernel_module_inputs(
            sources = node.sources,
            # A library module takes its records as `(own, transitive)`; one with a cycle, as a list.
            packages = node.packages if node.packages != None else list(node.flat_packages),
            dep_kmods = outlines,
            extra_inputs = node.extra_inputs,
            bin_dir = node.bin_dir,
            fixup = struct(
                shared = struct(kmod = shared.kmod, koutline = shared.koutline, excluded = shared.excluded, unused = unused, env_record = shared.env_record, library_digests = None),
                marker = marker,
                deps = dep_fixups,
                dep_digests = [],
                inputs = depset([shared.kmod, shared.koutline, shared.excluded, unused, shared.env_record], transitive = [d.markers for d in deps]),
            ),
        ),
        kernel_module_outputs(output = kmod, koutline = koutline),
        node.options,
        kernel_compile_settings(target = c.target, platform_dill = c.platform_dill, scheme = c.scheme, extra_frontend_flags = c.extra_frontend_flags, product = product),
    )
    return struct(
        kmod = kmod,
        koutline = koutline,
        transitive_koutlines = depset(order = "postorder", direct = [koutline], transitive = [outlines]),
        transitive_kmods = depset(order = "postorder", direct = [kmod], transitive = [d.transitive_kmods for d in deps]),
        fixup_deps = depset(order = "postorder", direct = [struct(outline = koutline, marker = marker, shared_outline = shared.koutline)], transitive = [dep_fixups]),
        markers = depset([marker], transitive = [d.markers for d in deps]),
    )

def _fixed_up(info, done):
    """`info` as the fixed-up closure sees it: its modules in the test's environment, and no shared base dill.

    The base dill links the shared modules, so it holds `dart.vm.product` true; the test links the fixed-up ones.
    """
    fields = {name: getattr(info, name) for name in dir(info) if not name.startswith("to_")}
    fixed = [done[i] for i in info.recipe_ids]
    own = fixed[0] if info.kmod != None else None
    fields.update(
        kmod = own.kmod if own else None,
        koutline = own.koutline if own else None,
        transitive_kmods = depset(order = "postorder", transitive = [f.transitive_kmods for f in fixed]),
        transitive_koutlines = depset(order = "postorder", transitive = [f.transitive_koutlines for f in fixed]),
        base_dill = None,
        base_keys = None,
        base_kmods = depset(),
        unseeded_base_kmods = depset(),
    )
    return DartKernelInfo(**fields)

def fixed_up_kernel_infos(ctx, infos, product = False):
    """The `DartKernelInfo` of a test's dependencies, compiled again for `product`, or None.

    Args:
      ctx: The test's rule context.
      infos: The `DartKernelInfo` of the dependencies as a binary compiles them (`dart.vm.product` true).
      product: The `dart.vm.product` value of the test.

    Returns:
      A list parallel to `infos`, or None when a module of the closure carries no recipe (then the caller compiles
      every module in the test's own configuration, as without sharing).
    """
    if not infos or any([i.recipes == None or not i.modular for i in infos]):
        return None
    unused = ctx.actions.declare_file(ctx.label.name + ".flavour/empty.unused_inputs")
    ctx.actions.write(unused, "")

    # lint-allow: depset-flatten terminal: a test fixes up each module of its closure, once
    nodes = depset(order = "postorder", transitive = [i.recipes for i in infos]).to_list()
    done = {}
    for node in nodes:
        done[node.id] = _fix_up(ctx, node, [done[d] for d in node.dep_ids], unused, product)
    return [_fixed_up(i, done) for i in infos]
