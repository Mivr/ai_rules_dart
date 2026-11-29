"""Bazel targets for the pods of one source, from the pinned CocoaPods model.

One library per pod, named as the pod: `objc_library` for C-family sources, `swift_library` for Swift,
`mixed_language_library` for both in one module. Resource bundles, binary frameworks and privacy
manifests are their own targets and travel as dependencies of the library. A pod CocoaPods links as
a dynamic framework also has `<pod>.framework`, which wraps the library as one; a pod that declares
`static_framework` has none and is linked into the binary of whoever depends on it.

Every value comes from the model; no podspec is read. What the model holds and these rules cannot
build stops the pod's library at analysis with an error that names the pod and the setting, and is
on the library as a tag `rdf-unsupported=<what>`. A flag known to differ from Xcode's without
stopping the build is a tag `rdf-differs=<what>`. `bazel query 'attr(tags, "rdf-", //...)'` lists both.
"""

load("@rules_apple//apple:apple.bzl", "apple_dynamic_framework_import", "apple_dynamic_xcframework_import", "apple_static_framework_import", "apple_static_xcframework_import")
load("@rules_apple//apple:ios.bzl", "ios_framework")
load("@rules_apple//apple:resources.bzl", "apple_bundle_import", "apple_resource_bundle", "apple_resource_group")
load("@rules_cc//cc:objc_import.bzl", "objc_import")
load("@rules_cc//cc:objc_library.bzl", "objc_library")
load("@rules_swift//mixed_language:mixed_language_library.bzl", "mixed_language_library")
load("@rules_swift//swift:swift.bzl", "swift_interop_hint", "swift_library")
load(":flags.bzl", "by_configuration", "cc_words", "extension_of", "is_c_family", "make_word", "pod_flags")
load(":hub.bzl", "apple_model_error")

def _files(root, paths):
    """Labels of model paths; a path that ends in `/` is a directory (a bundle, an asset catalog)."""
    out = []
    for path in paths:
        if path.endswith("/"):
            out.extend(native.glob([root + "/" + path + "**"], allow_empty = True))
        else:
            out.append(root + "/" + path)
    return out

def _bundle_id(name):
    return "".join([c if c.isalnum() else "-" for c in name.elems()])

def _basename(path, suffix = ""):
    return path.rstrip("/").rsplit("/", 1)[-1].removesuffix(suffix)

def _resources(name, pod, root):
    """Resource targets of a pod: its bundles (a privacy manifest is a file inside one) and loose files.

    Returns:
        Labels for the library's `data`.
    """
    resources = []
    for bundle, info in pod["resource_bundles"].items():
        # A ready-made bundle inside the podspec's bundle stays a directory of its own.
        nested = []
        for path in [f for f in info["files"] if f.endswith(".bundle/")]:
            target = "%s.bundle.%s.%s" % (name, bundle, _basename(path))
            apple_bundle_import(name = target, bundle_imports = _files(root, [path]))
            nested.append(":" + target)
        apple_resource_bundle(
            name = "%s.bundle.%s" % (name, bundle),
            bundle_id = "org.cocoapods." + _bundle_id(bundle),
            bundle_name = bundle,
            infoplists = ["gen/%s.%s-Info.plist" % (name, bundle)],
            resources = _files(root, [f for f in info["files"] if not f.endswith(".bundle/")]) + nested,
        )
        resources.append(":%s.bundle.%s" % (name, bundle))
    loose = [r for r in pod["resources"] if not r.endswith(".bundle/")]
    if loose:
        apple_resource_group(name = name + ".resources", resources = _files(root, loose))
        resources.append(":" + name + ".resources")
    for path in [r for r in pod["resources"] if r.endswith(".bundle/")]:
        target = "%s.import.%s" % (name, _basename(path))
        apple_bundle_import(name = target, bundle_imports = _files(root, [path]))
        resources.append(":" + target)
    return resources

def _vendored(name, pod, root, cannot):
    """Imports of a pod's binary frameworks and libraries, by the linkage CocoaPods read from them.

    rules_apple's imports hand an Objective-C dependent a framework's headers and its search path,
    and the module map only to Swift. Without the file among its inputs `@import GoogleMaps;` finds
    no module, so the module maps travel as headers of `<pod>.modules`, a library that is no module
    itself.

    Returns:
        Labels for the library's `deps`.
    """
    deps = []
    vendored = pod["vendored"]
    module_maps = []
    for xc in vendored["xcframeworks"]:
        target = "%s.xcframework.%s" % (name, _basename(xc["path"], ".xcframework"))
        linkages = {s["linkage"]: True for s in xc["slices"]}
        if len(linkages) != 1:
            cannot.append("its %s has static and dynamic slices" % _basename(xc["path"]))
        rule = apple_dynamic_xcframework_import if "dynamic" in linkages else apple_static_xcframework_import
        rule(name = target, xcframework_imports = _files(root, [xc["path"] + "/"]))
        deps.append(":" + target)
        module_maps.extend(native.glob([root + "/" + xc["path"] + "/*/*.framework/Modules/*.modulemap"], allow_empty = True))
    for kind, rule in (("static_frameworks", apple_static_framework_import), ("dynamic_frameworks", apple_dynamic_framework_import)):
        for path in vendored[kind]:
            target = "%s.framework.%s" % (name, _basename(path, ".framework"))
            rule(name = target, framework_imports = _files(root, [path + "/"]))
            deps.append(":" + target)
            module_maps.extend(native.glob([root + "/" + path + "/Modules/*.modulemap"], allow_empty = True))
    if module_maps:
        swift_interop_hint(name = name + ".modules.hint", suppressed = True)
        objc_library(name = name + ".modules", hdrs = module_maps, aspect_hints = [":" + name + ".modules.hint"])
        deps.append(":" + name + ".modules")
    if vendored["static_libraries"]:
        objc_import(name = name + ".archives", archives = [root + "/" + a for a in vendored["static_libraries"]])
        deps.append(":" + name + ".archives")
    if vendored["dynamic_libraries"]:
        cannot.append("it ships dynamic libraries (vendored_libraries): " + ", ".join(vendored["dynamic_libraries"]))
    return deps

def pod_refusals(pod):
    """What of a pod's description these rules cannot build, beside its flags and its binaries.

    Args:
        pod: The pod's entry of the model, as the extension trimmed it.

    Returns:
        One line per refusal, for the error of the pod's library.
    """
    cannot = []
    other = [s for s in pod["sources"] if extension_of(s) != "swift" and not is_c_family(s)]
    if other:
        cannot.append("it has sources these rules do not compile: " + ", ".join(sorted(other)[:5]))
    features = pod["features"]
    if features.get("script_phases"):
        cannot.append("its podspec has script phases")
    if features.get("on_demand_resources"):
        cannot.append("its podspec has on-demand resources")
    if features.get("info_plist"):
        # CocoaPods merges them into the framework's Info.plist; the rules write that file from the
        # pod's version only, and would build the framework without them.
        cannot.append("its podspec adds entries to the Info.plist of its framework (info_plist), which these rules do not write")
    if pod.get("prefix_header_file"):
        cannot.append("its podspec names a prefix header file (%s)" % pod["prefix_header_file"])
    return cannot

def _workspace_root(label):
    return native.package_relative_label(label).workspace_root

def fetched_store(name, pod, model):
    """Where the generated files of a pod of a fetched source are: files of its repository.

    Args:
        name: The pod target's name in the model.
        pod: The pod's entry of the model.
        model: `MODEL` of the pod's repository.

    Returns:
        The struct `pod_library` takes as `store`.
    """
    return struct(
        public = native.glob(["hdr/%s/public/**" % name], allow_empty = True),
        private = native.glob(["hdr/%s/private/**" % name], allow_empty = True),
        umbrella = native.glob(["hdr/%s/umbrella/*.h" % name], allow_empty = True),
        module_map = native.glob(["hdr/%s/public/%s/module.modulemap" % (name, pod["build"]["module_name"])], allow_empty = True),
        here = _workspace_root(model["deps"][name]["label"]),
        workspace_root = _workspace_root,
        words = lambda words: words,
        cannot = [],
    )

def pod_library(name, pod, model, store, visibility = None):
    """Declares the targets of one pod.

    Args:
        name: The pod target's name in the model.
        pod: The pod's entry of the model, as the extension trimmed it.
        model: The pods of the source or package (`pods`), the label and root of each of them and of
            what they depend on (`deps`), the engine, the deployment target and the Pods project's
            settings.
        store: Where the pod's generated files are (`fetched_store`, or `path_store` of
            `path_pod.bzl`): `public`, `private`, `umbrella` and `module_map` (labels), `here` (their
            directory's execution path, as flags name it), `workspace_root` (of a label, for
            `pod_flags`), `words` (turns the C-family words into the attribute's) and `cannot` (what
            the store itself refuses).
        visibility: Of the pod's library and framework; None for the package's default.
    """
    own = model["deps"][name]
    root = own["root"]
    here = store.here
    build = pod["build"]
    module = build["module_name"]

    non_arc = {s: True for s in pod["non_arc_sources"] if extension_of(s) in ("m", "mm")}
    swift_srcs = [root + "/" + s for s in pod["sources"] if extension_of(s) == "swift"]
    clang_srcs = [root + "/" + s for s in pod["sources"] if is_c_family(s) and s not in non_arc]
    non_arc_srcs = [root + "/" + s for s in pod["sources"] if s in non_arc]
    headers = [root + "/" + h for h in pod["headers"]["all"]]
    public = list(store.public)
    private = list(store.private)

    flags = pod_flags(name, pod, model, workspace_root = store.workspace_root)
    cannot = list(store.cannot) + list(flags.cannot)
    differs = list(flags.differs)
    cannot.extend(pod_refusals(pod))

    resources = _resources(name, pod, root)
    deps = [model["deps"][d]["label"] for d in pod["dependencies"]]
    if model["engine"] in pod["dependencies"]:
        # The engine's module map, which its import does not hand to Objective-C (see hub.bzl).
        deps.append(model["deps"][model["engine"]]["label"] + ".modules")
    deps.extend(_vendored(name, pod, root, cannot))

    # CocoaPods' prefix header (it imports UIKit for Objective-C) goes in front of every C-family file.
    clang_copts = list(flags.clang)
    if pod.get("generated_prefix_header"):
        private.append("gen/%s-prefix.h" % name)
        clang_copts.extend(["-include", "%s/gen/%s-prefix.h" % (here, name)])

    # The module of a pod without Swift is defined once: by the pod's own module map, or by the one
    # CocoaPods generated, which the repository rule put beside the public headers. Swift dependents
    # get that file by name, Objective-C dependents find it on the include path.
    module_map = root + "/" + pod["module_map"] if pod.get("module_map") else None
    if not module_map:
        module_map = store.module_map[0] if store.module_map else None

    mixed = bool(swift_srcs) and bool(clang_srcs or non_arc_srcs or public)
    if mixed and flags.has_cxx and (flags.cxx or flags.c_std):
        # One `clang_copts` serves C, Objective-C and C++ alike in a mixed module, and either
        # language refuses the other's standard: such a pod is compiled with the compiler's own.
        differs.append("no C or C++ standard reaches a module with Swift and C++")

    if cannot:
        # The library stays, so that queries and the other pods of this source load; building it,
        # or anything that depends on it, stops here.
        apple_model_error(
            name = name + ".unsupported",
            message = "apple_model: pod %s of %s cannot be built by these rules:\n%s\nIf the pod is not needed, take it out of the Podfile and pin again." % (name, model["model"], "\n".join(["  - " + c for c in cannot])),
            tags = ["manual"],
        )
        resources = resources + [":" + name + ".unsupported"]
    tags = ["rdf-unsupported=" + c for c in cannot] + ["rdf-differs=" + d for d in differs]

    # The Pods project's definitions of the configuration (POD_CONFIGURATION_DEBUG=1), for the C
    # family and for Swift's view of C.
    swift_copts = [make_word(w) for w in flags.swift] + by_configuration({
        configuration: [make_word(w) for d in definitions for w in ("-Xcc", "-D" + d)]
        for configuration, definitions in flags.configurations.items()
    })
    clang_copts = store.words(cc_words(clang_copts + flags.objc_std)) + by_configuration({
        configuration: cc_words(["-D" + d for d in definitions])
        for configuration, definitions in flags.configurations.items()
    })

    # A pod with Swift: rules_swift writes the module map that names the generated header, and shows
    # it to Objective-C dependents only with this feature. Xcode puts the same into the pod's
    # framework, and other pods import it (`@import GTMAppAuth;` in GoogleSignIn).
    swift_features = ["swift.propagate_generated_module_map"]
    link = dict(
        sdk_frameworks = pod["frameworks"],
        weak_sdk_frameworks = pod["weak_frameworks"],
        sdk_dylibs = pod["libraries"],
    )

    if mixed:
        umbrella = store.umbrella
        mixed_language_library(
            name = name,
            visibility = visibility,
            swift_srcs = swift_srcs,
            clang_srcs = clang_srcs + headers + private,
            non_arc_srcs = non_arc_srcs,
            hdrs = public,
            includes = flags.includes,
            clang_copts = clang_copts,
            umbrella_header = umbrella[0] if umbrella else None,
            swift_copts = swift_copts,
            module_name = module,
            module_map = module_map,
            enable_modules = True,
            alwayslink = True,
            data = resources,
            deps = deps,
            features = swift_features,
            tags = tags,
            **link
        )
    elif swift_srcs:
        swift_library(
            name = name,
            visibility = visibility,
            srcs = swift_srcs,
            module_name = module,
            copts = swift_copts,
            generates_header = True,
            generated_header_name = module + "-Swift.h",
            alwayslink = True,
            linkopts = ["-Wl,-framework," + f for f in pod["frameworks"]] + ["-Wl,-weak_framework," + f for f in pod["weak_frameworks"]] + ["-l" + lib for lib in pod["libraries"]],
            data = resources,
            deps = deps,
            features = swift_features,
            tags = tags,
        )
    else:
        swift_interop_hint(name = name + ".hint", module_name = module, module_map = module_map)
        objc_library(
            name = name,
            visibility = visibility,
            srcs = clang_srcs + headers + private,
            non_arc_srcs = non_arc_srcs,
            hdrs = public,
            includes = flags.includes,
            copts = clang_copts,
            cxxopts = cc_words(flags.cxx),
            conlyopts = cc_words(flags.c_std),
            # No `module_map` here: with one rules_cc leaves `-fmodules` out of every compile of
            # the library (objc_compilation_support.bzl, `enable_modules and module_map == None`),
            # and a pod's files then cannot `@import` anything, nor carry linker directives. Xcode
            # compiles C and Objective-C of every pod with `-fmodules` (its log of the stock build).
            # The module map is the hint's business, for Swift, and the include path's, for clang.
            module_name = module,
            enable_modules = True,
            alwayslink = True,
            aspect_hints = [":" + name + ".hint"],
            data = resources,
            deps = deps,
            tags = tags,
            **link
        )

    # CocoaPods' own linkage: what it builds and links dynamically is a framework of its own,
    # linked against the frameworks of the pods under it.
    if own["framework"]:
        ios_framework(
            name = name + ".framework",
            visibility = visibility,
            bundle_name = module,
            bundle_id = "org.cocoapods." + _bundle_id(module),
            families = ["iphone", "ipad"],
            infoplists = ["gen/%s-Info.plist" % name],
            minimum_os_version = model["min_os"],
            deps = [":" + name],
            frameworks = [model["deps"][d]["label"] + ".framework" for d in pod["framework_deps"]],
            tags = ["manual"],
        )

def pod_targets(name, model):
    """Declares the targets of every pod of one source repository.

    Args:
        name: Unused; a macro has a name.
        model: `MODEL` of the repository's `model.bzl`: the pods of this source, and for each of
            them and of the pods they depend on its label and root.
    """
    for pod_name, pod in model["pods"].items():
        pod_library(pod_name, pod, model, fetched_store(pod_name, pod, model))
