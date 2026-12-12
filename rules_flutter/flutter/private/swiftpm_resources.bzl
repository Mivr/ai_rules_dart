"""Resources of a SwiftPM model target (slice 5 of docs/swiftpm-model.md).

A target with `resources` gets a `<Package>_<Target>.bundle`, as stock SwiftPM puts it, and the
accessor its sources use: `Bundle.module` for a Swift target, `SWIFTPM_MODULE_BUNDLE` for a Clang one.
This file has the pure functions that plan the bundle and write the accessors and BUILD text (the
reader, `flutter_pub_apple_swiftpm.bzl`, calls them), the repository-rule helper that lists the files
of a resource directory, and (in `swiftpm_resource_bundle.bzl`, which a generated BUILD file loads) the `swiftpm_resource_bundle` rule.

The resource actions are their own: the bundle is built by `swiftpm_resource_bundle` (symlinks and one
`Info.plist`), reached from the library only through `data`, which no compile action reads. So a
resource file that changes runs no `SwiftCompile` or `ObjcCompile`, and a source file that changes
copies no resource. The accessors are written by the repository rule from names only. The exception is
`embedInCode`: the resource becomes a source file (a `genrule`), so a change to it recompiles by design.
"""

load(":swiftpm_paths.bzl", "swiftpm_join_path", "swiftpm_normalize_relative_path")

visibility(["//flutter/...", "//tests/..."])

# Files `process` compiles or converts for a platform in stock SwiftPM. Nothing here does that, so a
# target with one is refused instead of getting the raw file in its bundle.
_PROCESSED_SUFFIXES = [".xcassets", ".storyboard", ".xib", ".xcdatamodeld", ".xcdatamodel", ".xcmappingmodel", ".intentdefinition", ".xcstrings", ".metal", ".mlmodel", ".mlpackage"]

_C99_OK = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_"

_BOUND = 1000000

def _c99(name):
    return "".join([name[i] if name[i] in _C99_OK else "_" for i in range(len(name))])

def _basename(path):
    return path.rsplit("/", 1)[-1]

def swiftpm_bundle_name(package_name, target_name):
    """The bundle directory name SwiftPM gives a target's resources.

    Args:
        package_name: The manifest's `name:` (the identity when the model has none).
        target_name: The target name.

    Returns:
        `<Package>_<Target>.bundle`.
    """
    return "{package}_{target}.bundle".format(package = package_name, target = target_name)

def swiftpm_list_resource_files(ctx, root, target):
    """Lists the files of a target's resources. For a repository rule.

    Args:
        ctx: The repository context, with the package extracted in its directory.
        root: The target's directory, relative to the repository root.
        target: The target's model entry.

    Returns:
        A dict of each resource's `path` to the list of files under it (relative to `root`; the path
        itself for a file). A resource that does not exist is absent.
    """
    listing = {}
    for resource in target.get("resources", []):
        relative = swiftpm_normalize_relative_path(resource["path"])
        if not relative.ok:
            continue
        top = relative.path
        path = ctx.path(swiftpm_join_path(root, top) or ".")
        if not path.exists:
            continue
        if not path.is_dir:
            listing[resource["path"]] = [top]
            continue
        found = []
        stack = [top]
        for _ in range(_BOUND):
            if not stack:
                break
            current = stack.pop()
            for child in ctx.path(swiftpm_join_path(root, current)).readdir():
                full = swiftpm_join_path(current, child.basename)
                if child.is_dir:
                    stack.append(full)
                else:
                    found.append(full)
        listing[resource["path"]] = sorted(found)
    return listing

def _lproj_suffix(parts):
    """The path from the first `<lang>.lproj` component on, or None."""
    for i, part in enumerate(parts):
        if part.endswith(".lproj"):
            return "/".join(parts[i:])
    return None

def swiftpm_resource_plan(package_name, target_name, root, resources, listing, default_localization = ""):
    """What the bundle of one target holds.

    Stock SwiftPM puts a `process`ed file at the bundle's root, keeping the `<lang>.lproj` directory
    of a localized one, and a `copy`ed file or directory under its own name. `embedInCode` files are
    not in the bundle; they become a source.

    Args:
        package_name: The manifest's `name:` (the identity when the model has none).
        target_name: The target name.
        root: The target's directory, relative to the package root.
        resources: The model target's `resources` (`path`, `rule` and, for `process`, the `localization` the
            pin resolved; paths relative to `root`).
        listing: What `swiftpm_list_resource_files` returned.
        default_localization: The package's `defaultLocalization`, or "".

    Returns:
        `struct(ok, error, bundle, entries, embeds, info)`. `entries` is a list of
        `struct(src, dest)`, `src` relative to the package root and `dest` relative to the bundle;
        `embeds` a list of `struct(src, name)`; `info` the text of the bundle's `Info.plist`. `bundle`
        is "" when nothing goes in a bundle (a target with only `embedInCode` resources).
    """
    entries = {}
    embeds = []
    dests = {}
    for resource in resources:
        files = listing.get(resource["path"])
        if not files:
            return _refuse("resource {path} does not exist or is empty".format(path = repr(resource["path"])))
        rule = resource["rule"]
        top = swiftpm_normalize_relative_path(resource["path"]).path
        for file in files:
            src = swiftpm_join_path(root, file)
            parts = file.split("/")
            if rule == "embed_in_code":
                embeds.append(struct(src = src, name = _c99(_basename(file))))
                continue
            if rule == "process":
                for part in parts:
                    for suffix in _PROCESSED_SUFFIXES:
                        if part.endswith(suffix):
                            return _refuse("resource {path} has {part}, which `process` compiles in stock SwiftPM and this build does not (slice 5 of docs/swiftpm-model.md); use `copy` or leave it out".format(path = repr(resource["path"]), part = repr(part)))

                # A file outside an `<lang>.lproj` directory that the manifest localizes goes in one.
                localization = resource.get("localization", "")
                dest = _lproj_suffix(parts) or (localization + ".lproj/" + parts[-1] if localization else parts[-1])
            else:
                # `copy`: a directory keeps its name, a file is put at the root.
                below = file[len(top) + 1:] if file != top else ""
                dest = _basename(top) + "/" + below if below else _basename(top)
            if dest == "Info.plist":
                return _refuse("resource {path} would replace the bundle's Info.plist".format(path = repr(resource["path"])))
            if dest in dests:
                return _refuse("resources {a} and {b} both go to {dest} in the bundle".format(a = repr(dests[dest]), b = repr(src), dest = repr(dest)))
            if src in entries:
                return _refuse("resource file {src} is named by two resources".format(src = repr(src)))
            dests[dest] = src
            entries[src] = dest
    sorted_entries = [struct(src = src, dest = entries[src]) for src in sorted(entries.keys())]
    if not sorted_entries:
        return struct(ok = True, error = "", bundle = "", entries = [], embeds = embeds, info = "")
    region = ""
    if default_localization:
        region = "\n    <key>CFBundleDevelopmentRegion</key>\n    <string>{region}</string>".format(region = default_localization)
    info = "\n".join([
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">",
        "<plist version=\"1.0\">",
        "<dict>",
        "    <key>CFBundleIdentifier</key>",
        "    <string>{identifier}</string>".format(identifier = "swiftpm." + _c99(package_name + "." + target_name).replace("_", "-")),
        "    <key>CFBundleName</key>",
        "    <string>{name}</string>".format(name = package_name + "_" + target_name) + region,
        "    <key>CFBundlePackageType</key>",
        "    <string>BNDL</string>",
        "</dict>",
        "</plist>",
        "",
    ])
    return struct(
        ok = True,
        error = "",
        bundle = swiftpm_bundle_name(package_name, target_name),
        entries = sorted_entries,
        embeds = embeds,
        info = info,
    )

def _refuse(message):
    return struct(ok = False, error = message, bundle = "", entries = [], embeds = [], info = "")

def _swift_accessor(bundle):
    return "\n".join([
        "import Foundation",
        "",
        "private final class SwiftPMBundleFinder {}",
        "",
        "extension Foundation.Bundle {",
        "    /// The resource bundle of this target.",
        "    static let module: Bundle = {",
        "        let name = {bundle}".replace("{bundle}", "\"" + bundle + "\""),
        "        let candidates = [",
        "            Bundle.main.resourceURL,",
        "            Bundle(for: SwiftPMBundleFinder.self).resourceURL,",
        "            Bundle.main.bundleURL,",
        "        ]",
        "        for candidate in candidates {",
        "            if let path = candidate?.appendingPathComponent(name).path, let found = Bundle(path: path) {",
        "                return found",
        "            }",
        "        }",
        "        fatalError(\"unable to find bundle named \\(name)\")",
        "    }()",
        "}",
        "",
    ])

def _clang_accessor_header(function):
    return "\n".join([
        "#if __OBJC__",
        "#import <Foundation/Foundation.h>",
        "",
        "#if __cplusplus",
        "extern \"C\" {",
        "#endif",
        "",
        "NSBundle* {function}(void);".replace("{function}", function),
        "#define SWIFTPM_MODULE_BUNDLE {function}()".replace("{function}", function),
        "",
        "#if __cplusplus",
        "}",
        "#endif",
        "#endif",
        "",
    ])

def _clang_accessor_source(function, header, bundle):
    return "\n".join([
        "#import \"{header}\"".replace("{header}", header),
        "",
        "NSBundle* {function}(void) {".replace("{function}", function),
        "    static NSBundle *found = nil;",
        "    static dispatch_once_t once;",
        "    dispatch_once(&once, ^{",
        "        NSURL *candidates[] = {[NSBundle mainBundle].resourceURL, [NSBundle mainBundle].bundleURL};",
        "        for (NSUInteger i = 0; i < 2; i++) {",
        "            if (candidates[i] == nil) continue;",
        "            NSBundle *bundle = [NSBundle bundleWithURL:[candidates[i] URLByAppendingPathComponent:@\"{bundle}\"]];".replace("{bundle}", bundle),
        "            if (bundle) { found = bundle; break; }",
        "        }",
        "    });",
        "    if (!found) {",
        "        [NSException raise:NSInternalInconsistencyException format:@\"unable to find bundle named {bundle}\"];".replace("{bundle}", bundle),
        "    }",
        "    return found;",
        "}",
        "",
    ])

def _embed_cmd(kind, embeds):
    """The shell text of the `genrule` that writes the embedded-resources source."""
    lines = []
    if kind == "swift":
        lines.append("echo 'enum PackageResources {'")
    for embed in embeds:
        if kind == "swift":
            lines.append("echo -n '    static let {name}: [UInt8] = ['".format(name = embed.name))
        else:
            lines.append("echo -n 'const unsigned char PackageResources_{name}[] = {{'".format(name = embed.name))
        lines.append("od -An -v -tu1 \"$(location {src})\" | tr -s ' \\n' ',' | sed 's/^,//;s/,$$//' | tr -d '\\n'".format(src = embed.src))
        lines.append("echo ']'" if kind == "swift" else "echo '};'")
        if kind != "swift":
            lines.append("echo 'const unsigned long PackageResources_{name}_length = sizeof(PackageResources_{name});'".format(name = embed.name))
    if kind == "swift":
        lines.append("echo '}'")
    return "( " + "; ".join(lines) + " ) > $@"

def swiftpm_resource_contribution(target_name, kind, root, plan):
    """The files, labels and BUILD text one target's resources add to its library.

    Args:
        target_name: The target name.
        kind: `swift` or `clang`.
        root: The target's directory, relative to the package root.
        plan: What `swiftpm_resource_plan` returned (ok).

    Returns:
        `struct(srcs, private_hdrs, includes, copts, data, files, blocks, loads)`: sources to add to the
        library's, private headers, include directories, compiler options, `data` labels, the
        generated files (path to content), BUILD blocks, and the `load` lines the blocks need.
    """
    srcs = []
    hdrs = []
    includes = []
    copts = []
    data = []
    files = {}
    blocks = []
    loads = []
    if plan.bundle:
        bundle = plan.bundle
        function = _c99(target_name) + "_SWIFTPM_MODULE_BUNDLE"
        if kind == "swift":
            path = swiftpm_join_path(root, target_name + "_resource_bundle_accessor.swift")
            files[path] = _swift_accessor(bundle)
            srcs.append(path)
        else:
            # The accessor lives in a directory of its own, the only include directory this adds, so a
            # dependent does not see the target's private headers.
            private = swiftpm_join_path(root, "_swiftpm_resources")
            header = target_name + "_resource_bundle_accessor.h"
            source = swiftpm_join_path(private, target_name + "_resource_bundle_accessor.m")
            files[swiftpm_join_path(private, header)] = _clang_accessor_header(function)
            files[source] = _clang_accessor_source(function, header, bundle)
            srcs.append(source)
            hdrs.append(swiftpm_join_path(private, header))
            includes.append(private)
            copts += ["-include", header]
        blocks.append("swiftpm_resource_bundle(\n    name = {name},\n    bundle = {bundle},\n    files = [{files}],\n    dests = [{dests}],\n    info = {info},\n    tags = [\"manual\"],\n)".format(
            name = repr(target_name + "_resources"),
            bundle = repr(bundle),
            files = ", ".join([repr(e.src) for e in plan.entries]),
            dests = ", ".join([repr(e.dest) for e in plan.entries]),
            info = repr(plan.info),
        ))
        blocks.append("apple_bundle_import(\n    name = {name},\n    bundle_imports = [{resources}],\n    tags = [\"manual\"],\n)".format(
            name = repr(target_name + "_bundle"),
            resources = repr(":" + target_name + "_resources"),
        ))
        data.append(":" + target_name + "_bundle")
        loads += [
            "load(\"@rules_apple//apple:resources.bzl\", \"apple_bundle_import\")",
            "load(\"@rules_flutter//flutter/private:swiftpm_resource_bundle.bzl\", \"swiftpm_resource_bundle\")",
        ]
    if plan.embeds:
        out = target_name + "_embedded_resources." + ("swift" if kind == "swift" else "c")
        blocks.append("genrule(\n    name = {name},\n    srcs = [{srcs}],\n    outs = [{out}],\n    cmd = {cmd},\n    tags = [\"manual\"],\n)".format(
            name = repr(target_name + "_embedded_resources"),
            srcs = ", ".join([repr(e.src) for e in plan.embeds]),
            out = repr(out),
            cmd = repr(_embed_cmd(kind, plan.embeds)),
        ))
        srcs.append(":" + out)
    return struct(srcs = srcs, private_hdrs = hdrs, includes = includes, copts = copts, data = data, files = files, blocks = blocks, loads = loads)
