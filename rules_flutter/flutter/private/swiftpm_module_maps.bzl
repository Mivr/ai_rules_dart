"""The module maps of a C-family library's dependencies, as a response file plus inputs.

Clang loads the `module.modulemap` of an `-I` directory only when a header of that directory is
included, so `@import Other;` in an Objective-C source finds the module of a dependency only if the
compile is told its module map: stock Xcode passes one `-fmodule-map-file` per module it reaches.
`swiftpm_module_maps` does the same for one library: it collects, through `SwiftInfo`, the module
maps of every module its `deps` reach (the generated map of a Swift target included, which names
`<Module>-Swift.h`) and writes one `-fmodule-map-file=<path>` line per map into a response file.
The library takes the target as `additional_compiler_inputs` (the maps and the file become inputs of
its compile, so the sandbox has them) and `@$(execpath :<name>)` in `copts`. Every path is relative
to the execution root.

One rule for every package and target: nothing here names a module.
"""

load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("@rules_swift//swift:swift.bzl", "SwiftInfo", "swift_clang_module_aspect")

def _module_maps(deps):
    """Return the module map files of every module `deps` reach, without duplicates.

    Args:
        deps: Targets that carry a `SwiftInfo` (a `swift_library`, or a C-family library through the
            aspect that synthesizes one).

    Returns:
        A list of `File`s, ordered by path.
    """
    by_path = {}
    for dep in deps:
        if SwiftInfo not in dep:
            continue
        for module in dep[SwiftInfo].transitive_modules.to_list():
            if not module.clang:
                continue
            module_map = module.clang.module_map
            if module_map and type(module_map) == "File":
                by_path[module_map.path] = module_map
    return [by_path[path] for path in sorted(by_path)]

def _swiftpm_module_maps_impl(ctx):
    maps = _module_maps(ctx.attr.deps)
    response_file = ctx.actions.declare_file(ctx.label.name + ".rsp")
    ctx.actions.write(
        response_file,
        "".join(["-fmodule-map-file=" + module_map.path + "\n" for module_map in maps]),
    )
    files = [response_file] + maps
    return [
        DefaultInfo(files = depset([response_file])),
        CcInfo(compilation_context = cc_common.create_compilation_context(headers = depset(files))),
    ]

swiftpm_module_maps = rule(
    implementation = _swiftpm_module_maps_impl,
    attrs = {
        "deps": attr.label_list(
            aspects = [swift_clang_module_aspect],
            doc = "The dependencies of the library whose compile needs the module maps.",
        ),
    },
    doc = "A response file of `-fmodule-map-file` flags for the modules `deps` reach, and the maps it names.",
)
