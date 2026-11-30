"""Targets of a pin's hub repository, and the small rules the pods' repositories share with it.

The hub (`@apple_model`) holds an alias per pod, the engine as the `Flutter` pod, one library per
aggregate target of the Podfile (`Pods-Runner`), and `defs.bzl` with the pin's `flutter_ios_app`.
"""

load("@rules_apple//apple:apple.bzl", "apple_dynamic_xcframework_import")
load("@rules_cc//cc:objc_library.bzl", "objc_library")
load("@rules_swift//swift:swift.bzl", "swift_interop_hint")
load(":flags.bzl", "by_configuration", "cc_words")

def _apple_model_error_impl(ctx):
    fail(ctx.attr.message)

apple_model_error = rule(
    doc = "Fails analysis with a message: stands where the model holds something these rules cannot build.",
    implementation = _apple_model_error_impl,
    attrs = {
        "message": attr.string(mandatory = True, doc = "The error, naming the pod or the pin and what to do."),
    },
)

def _framework_module_maps_impl(ctx):
    return [DefaultInfo(files = depset([
        f
        for f in ctx.files.frameworks
        if f.dirname.endswith(".framework/Modules") and f.extension == "modulemap"
    ]))]

framework_module_maps = rule(
    doc = "The module maps among the files of frameworks or XCFrameworks that another repository holds.",
    implementation = _framework_module_maps_impl,
    attrs = {
        "frameworks": attr.label_list(allow_files = True, mandatory = True, doc = "The frameworks' files."),
    },
)

def _engine_xcframework():
    # As `flutter_ios_engine`: the JIT engine for a debug build, the profile or release AOT engine else.
    return select({
        Label("//flutter/private:dbg"): [Label("@flutter_ios_engine//:Flutter_xcframework_debug")],
        Label("//flutter/private:profile"): [Label("@flutter_ios_engine_profile//:Flutter_xcframework")],
        "//conditions:default": [Label("@flutter_ios_engine//:Flutter_xcframework")],
    })

def engine_pod(name):
    """The engine as the pod `Flutter`, whose podspec is a placeholder the Flutter tool writes.

    rules_apple's import gives an Objective-C dependent the framework's headers and search path, and
    the module map only to Swift. `<name>.modules` puts the module map among the inputs of every pod
    that depends on `Flutter`; without it `@import Flutter;` finds no module.

    Args:
        name: The pod's name, `Flutter`.
    """
    apple_dynamic_xcframework_import(name = name, xcframework_imports = _engine_xcframework())
    framework_module_maps(name = name + ".modules.files", frameworks = _engine_xcframework())
    swift_interop_hint(name = name + ".modules.hint", suppressed = True)
    objc_library(name = name + ".modules", hdrs = [":" + name + ".modules.files"], aspect_hints = [":" + name + ".modules.hint"])

def aggregate_library(name, defines, deps):
    """An aggregate target of the Podfile (`Pods-Runner`): its pods, for the app's own code.

    Args:
        name: The aggregate target's name.
        defines: What its pods tell their user to define (nanopb's `PB_FIELD_32BIT=1`). CocoaPods
            puts these on the aggregate target, not on every pod that depends on them.
        deps: The pods' libraries; a `select` when the Podfile gives a configuration other pods.
    """
    objc_library(name = name, defines = cc_words(defines), deps = deps)

def apple_model_hub_targets(name, hub):
    """Declares the targets of a pin's hub repository.

    Args:
        name: Unused; a macro has a name.
        hub: `HUB` of the repository's `model.bzl`.
    """
    if hub["engine"]:
        engine_pod(hub["engine"])
    for pod, label in hub["labels"].items():
        if pod == hub["engine"]:
            continue
        native.alias(name = pod, actual = label)
        if pod in hub["frameworks"]:
            native.alias(name = pod + ".framework", actual = label + ".framework")
    for aggregate, target in hub["aggregates"].items():
        aggregate_library(
            name = aggregate,
            defines = target["defines"],
            deps = by_configuration({c: [hub["labels"][p] for p in pods] for c, pods in target["pods"].items()}),
        )

def app_frameworks(repository, frameworks):
    """The pods' frameworks an app embeds, by the build's mode.

    Debug keeps CocoaPods' own linkage: a pod CocoaPods links dynamically is a framework of the
    bundle. Profile and Release link every pod statically into the app's binary, as CocoaPods does
    with `use_frameworks! :linkage => :static`: no pod framework is embedded, and a pod's resource
    bundles land at the root of the app, where code linked into the app binary finds them.
    Vendored dynamic frameworks are not pod frameworks: they travel as dependencies of their pod's
    library and are embedded in every mode.

    Args:
        repository: The hub repository, as the start of a label (`@@name//:`).
        frameworks: A dict of CocoaPods' configurations (`Debug`, `Profile`, `Release`) to the
            pods it links as dynamic frameworks in each.

    Returns:
        The labels of the frameworks; a `select` over the mode when the debug list is not empty.
    """
    return by_configuration({
        "Debug": [repository + pod + ".framework" for pod in frameworks["Debug"]],
        "Profile": [],
        "Release": [],
    })

def apple_model_app_settings(hub, repository, aggregate):
    """What `flutter_ios_app` needs of a pin to take an app's plugins from it.

    Args:
        hub: `HUB` of the hub repository's `model.bzl`.
        repository: The hub repository, as the start of a label (`@@name//:`).
        aggregate: The Podfile's aggregate target the app links, `Pods-Runner` for a stock project.

    Returns:
        The struct `flutter_ios_app` takes as `apple_model`: `aggregate` (the library of the
        aggregate target), `frameworks` (the pods' frameworks the app embeds: CocoaPods' dynamic
        ones in debug, none in profile and release, see `app_frameworks`),
        `minimum_os_version` (the deployment target the pods are built for), `plugins` and
        `plugins_without_pod` (the app's iOS plugins as the pin saw them), and for messages `model`
        (the pin file) and `pin_command` (how it is written again).
    """
    target = hub["aggregates"].get(aggregate)
    if target == None:
        fail("apple_model: %s has no aggregate target %s; it has %s." % (hub["model"], aggregate, ", ".join(sorted(hub["aggregates"])) or "none"))
    return struct(
        aggregate = repository + aggregate,
        frameworks = app_frameworks(repository, target["frameworks"]),
        minimum_os_version = target["min_os"],
        model = hub["model"],
        pin_command = hub["pin_command"],
        plugins = hub["plugins"],
        plugins_without_pod = hub["plugins_without_pod"],
    )
