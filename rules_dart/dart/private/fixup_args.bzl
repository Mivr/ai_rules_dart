"""The module compiler's fix-up flags, for a rule that fixes a shared module up for its environment.

A module compiled once records what it read of the environment (`--output-env-record`). A rule whose environment
differs (a flavour's defines, a test's `dart.vm.product`) compiles the module again as a fix-up (`--fixup-of`): the
compiler copies the shared module when the record names no key the environment sets otherwise and no dependency
changed what the module used, and compiles it otherwise. The flags are copied from rules_flutter's
`flutter_kernel_module.bzl`, which switches to these later.
"""

visibility(["//dart/..."])

def fixup_dep_args(dep):
    """The `--fixup-dep` flags of one dependency module of a fix-up.

    Args:
      dep: struct(outline, marker, shared_outline) of the dependency in the new environment.

    Returns:
      The flag and its three paths.
    """
    return ["--fixup-dep", dep.outline.path, dep.marker.path, dep.shared_outline.path]

def add_fixup_args(args, fixup):
    """Appends a fix-up's flags to `args`.

    Args:
      args: The `Args` of the module compile.
      fixup: struct(shared, marker, deps, dep_digests): `shared` holds the shared module's `kmod`, `koutline`,
        `excluded`, `unused` and `env_record` Files (and `library_digests`, a struct with `root` or None), `marker`
        the File recording copied or compiled, `deps` a depset of `fixup_dep_args` structs and `dep_digests` a list
        of `(outline, shared digests root)`.
    """
    shared = fixup.shared
    args.add("--fixup-of")
    args.add_all([shared.kmod, shared.koutline, shared.excluded, shared.unused, shared.env_record], expand_directories = False)
    args.add(shared.library_digests.root if shared.library_digests != None else "")
    args.add("--fixup-marker", fixup.marker)
    args.add_all(fixup.deps, map_each = fixup_dep_args)
    for outline, root in fixup.dep_digests:
        args.add("--fixup-dep-digests")
        args.add(outline.path)
        args.add(root)
