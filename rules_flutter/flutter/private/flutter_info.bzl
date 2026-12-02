"""The `FlutterInfo` constructor.

`FlutterInfo` is built by several rules — `flutter_library`, `flutter_plugin`,
and `flutter_data_asset`.
Construction goes through here so no caller decides how a field merges: a rule
that does not contribute on a channel must still forward its dependencies'
values, and writing `depset()` instead silently drops them.

Reading a dependency goes through here too, by `flutter_info_of()`: a plain
`dart_library` carries no `FlutterInfo`, so what the plugins below it put there
reaches its dependents on `flutter_info_forward_aspect`'s provider instead, and
every attribute a rule reads `FlutterInfo` from carries that aspect. A target
that provides `FlutterInfo` is read for it directly.

This mirrors `dart_info()` in rules_dart, deliberately — the two providers
travel together and a reader who has understood one should recognise the other.
The one structural difference is that `DartInfo` always records a package of
its own, so it needs a second constructor for the degenerate case, while every
`FlutterInfo` channel is optional by nature. Contributing on none of them is an
ordinary call with no arguments, not a special one.
"""

load("@rules_dart//dart:providers.bzl", "DartInfo")
load("@rules_dart//dart:utils.bzl", "owned_package_records")
load("//flutter:providers.bzl", "FlutterInfo")

visibility(["//flutter/..."])

_ForwardedFlutterInfo = provider(
    doc = """What the dependencies of a target without `FlutterInfo` put there.

Private, and a separate provider rather than a `FlutterInfo` the aspect hands a
plain `dart_library`, so it never clashes with one the target provides itself
and nothing outside these rules mistakes the target for a Flutter one.""",
    fields = {
        "info": "`FlutterInfo`: the dependencies' channels merged, with no plugin of its own, and near the plugins its dependencies declare when the target is a library the application owns.",
    },
)

def flutter_info_of(dep):
    """The `FlutterInfo` a dependency carries, its own or forwarded through it.

    A target that provides `FlutterInfo` is read for it. A target that does not,
    such as a plain `dart_library` over a plugin, is read for what
    `flutter_info_forward_aspect` forwarded through it, which the attribute
    `dep` came from must carry.

    Args:
      dep: A dependency target.

    Returns:
      A `FlutterInfo`, or None when nothing below `dep` contributes one.
    """
    if FlutterInfo in dep:
        return dep[FlutterInfo]
    if _ForwardedFlutterInfo in dep:
        return dep[_ForwardedFlutterInfo].info
    return None

def flutter_infos_of(deps):
    """The `FlutterInfo` of each dependency that carries one (`flutter_info_of`).

    Args:
      deps: Dependency targets.

    Returns:
      The list of `FlutterInfo`s, in the order of `deps`.
    """
    infos = []
    for dep in deps:
        info = flutter_info_of(dep)
        if info != None:
            infos.append(info)
    return infos

def _merge_depsets(dep_infos, direct, field):
    """Merges one plain depset channel: this target's files over its dependencies'."""
    return depset(direct = direct, transitive = [getattr(info, field) for info in dep_infos])

def flutter_asset_channels(apple_privacy_manifests = []):
    """Groups what a target contributes to the bundled-file channels.

    One of the parameter objects `flutter_info()` takes. What an app's asset
    bundle holds is read from the pubspecs, not carried here.

    Args:
      apple_privacy_manifests: `PrivacyInfo.xcprivacy` files this target ships.

    Returns:
      A struct carrying the channel above.
    """
    return struct(
        apple_privacy_manifests = apple_privacy_manifests,
    )

def flutter_plugin_libraries(
        apple_plugin_libraries = [],
        linux_plugin_libraries = [],
        windows_plugin_libraries = []):
    """Groups what a target contributes to the per-platform plugin channels.

    One channel per platform rather than one tagged union, because the
    integration mechanisms genuinely differ: Apple carries compiled
    `CcInfo`/`SwiftInfo` to link against, Linux and Windows carry source bundles their runner
    folds into its own compile. Apple multiplexes macOS and iOS in one channel
    precisely because those two do share a mechanism.

    Args:
      apple_plugin_libraries: Apple plugin library structs this target declares
        (`platform`, `label`, `cc_info`, `swift_info`, `package`).
      linux_plugin_libraries: Linux plugin source bundles this target declares
        (`label`, `srcs`, `hdrs`, `include_dirs`, `package`).
      windows_plugin_libraries: Windows plugin source bundles, same shape.

    Returns:
      A struct carrying the three channels above.
    """
    return struct(
        apple_plugin_libraries = apple_plugin_libraries,
        linux_plugin_libraries = linux_plugin_libraries,
        windows_plugin_libraries = windows_plugin_libraries,
    )

def flutter_native_channels(
        native_libs = [],
        native_lib_sources = [],
        binding_contracts = [],
        data_assets = []):
    """Groups what a target contributes to the native-code channels.

    Args:
      native_libs: Shared libraries this target contributes, typically from a
        plugin's `native_deps`.
      native_lib_sources: `struct(library, sources)` pairs this target
        contributes — the first-party sources each of its native libraries is
        built from.
      binding_contracts: `struct(library, contract)` pairs this target
        contributes, one per `flutter_native_library` in its `native_deps`.
      data_assets: `FlutterDataAssetInfo` providers this target declares.

    Returns:
      A struct carrying the four channels above.
    """
    return struct(
        native_libs = native_libs,
        native_lib_sources = native_lib_sources,
        binding_contracts = binding_contracts,
        data_assets = data_assets,
    )

def _merge_asset_channels(dep_infos, channels):
    """Merges one `flutter_asset_channels` over its dependencies' contributions."""
    return struct(
        apple_privacy_manifests = depset(
            direct = channels.apple_privacy_manifests,
            transitive = [info.apple_privacy_manifests for info in dep_infos],
        ),
    )

def _merge_plugin_libraries(dep_infos, channels):
    """Merges one `flutter_plugin_libraries` over its dependencies' contributions."""
    return struct(
        apple_plugin_libraries = depset(
            direct = channels.apple_plugin_libraries,
            transitive = [info.apple_plugin_libraries for info in dep_infos],
        ),
        linux_plugin_libraries = depset(
            direct = channels.linux_plugin_libraries,
            transitive = [info.linux_plugin_libraries for info in dep_infos],
        ),
        windows_plugin_libraries = depset(
            direct = channels.windows_plugin_libraries,
            transitive = [info.windows_plugin_libraries for info in dep_infos],
        ),
    )

def _merge_native_channels(dep_infos, channels):
    """Merges one `flutter_native_channels` over its dependencies' contributions."""
    return struct(
        transitive_native_libs = _merge_depsets(dep_infos, channels.native_libs, "transitive_native_libs"),
        native_lib_sources = _merge_depsets(dep_infos, channels.native_lib_sources, "native_lib_sources"),
        binding_contracts = _merge_depsets(dep_infos, channels.binding_contracts, "binding_contracts"),
        data_assets = depset(
            direct = channels.data_assets,
            transitive = [info.data_assets for info in dep_infos],
        ),
    )

_SCALARS = ("string", "bool", "int", "float", "NoneType")

def _freeze_value(v):
    """A hashable stand-in for one platform entry's value: itself when scalar, else its JSON."""
    return v if type(v) in _SCALARS else struct(json = json.encode(v))

def _thaw_value(v):
    """The value `_freeze_value` stood in for."""
    return json.decode(v.json) if type(v) == "struct" else v

def _freeze_platforms(platforms):
    """The `platforms` dict of a plugin as nested tuples, in its own order, so a depset can hold it."""
    if type(platforms) != "dict":
        return _freeze_value(platforms)
    frozen = []
    for platform, info in platforms.items():
        if type(info) == "dict":
            frozen.append((platform, tuple([(k, _freeze_value(v)) for k, v in info.items()])))
        else:
            frozen.append((platform, _freeze_value(info)))
    return tuple(frozen)

def _thaw_platforms(frozen):
    """The `platforms` dict `_freeze_platforms` froze, in the same order."""
    if type(frozen) != "tuple":
        return _thaw_value(frozen)
    platforms = {}
    for platform, info in frozen:
        if type(info) == "tuple":
            platforms[platform] = {k: _thaw_value(v) for k, v in info}
        else:
            platforms[platform] = _thaw_value(info)
    return platforms

def plugin_entry(p):
    """The entry a `FlutterInfo.plugins` depset holds for a plugin struct.

    A depset element must be hashable, and a plugin's `platforms` is a dict,
    so the entry holds it as nested tuples; `plugin_metadata` gives the plugin
    struct back.

    Args:
      p: A plugin struct (`name`, `platforms`, `implements`, `direct`).

    Returns:
      `struct(name, platforms, implements, direct)`, hashable.
    """
    return struct(
        name = p.name,
        platforms = _freeze_platforms(p.platforms),
        implements = getattr(p, "implements", "") or "",
        direct = getattr(p, "direct", False),
    )

def plugin_metadata(entry, direct = None):
    """The plugin struct of a `FlutterInfo.plugins` entry, its `platforms` a dict again.

    Args:
      entry: An element of a `FlutterInfo.plugins` depset (`plugin_entry`).
      direct: Overrides the entry's own `direct` mark when not None.

    Returns:
      `struct(name, platforms, implements, direct)`.
    """
    return struct(
        name = entry.name,
        platforms = _thaw_platforms(entry.platforms),
        implements = entry.implements,
        direct = entry.direct if direct == None else direct,
    )

def _is_pub_package(dep):
    """Whether `dep` is a third-party pub package rather than app-owned code.

    The generated pub spokes state the version pub resolved on every package
    record they build; a hand-written target states none. A merged
    multi-package target is a pub package when any package it owns is.

    Args:
        dep: A dependency target.

    Returns:
        True when `dep` owns a package record that states a version.
    """
    if DartInfo not in dep:
        return False
    for record in owned_package_records(dep[DartInfo]):
        if getattr(record, "version", ""):
            return True
    return False

def merge_plugin_entries(entries, direct = {}):
    """One plugin struct per name from `FlutterInfo.plugins` entries, the first of each name kept.

    A plugin reached through two paths in the dependency graph — the common
    case for a federated pub plugin — is registered once. A name is direct
    when it is in `direct` or when any of its entries is declared direct, so
    the result does not depend on the order the paths are listed in.

    Args:
      entries: `plugin_entry` structs, in the registrants' order.
      direct: Names to mark direct, as keys.

    Returns:
      List of `plugin_metadata` structs, in first-seen order.
    """
    marked = dict(direct)
    for entry in entries:
        if entry.direct:
            marked[entry.name] = True
    seen = {}
    plugins = []
    for entry in entries:
        if entry.name not in seen:
            seen[entry.name] = True
            plugins.append(plugin_metadata(entry, direct = entry.name in marked))
    return plugins

def _direct_names(dep, info):
    """The plugins a dependency of an application makes direct, by name.

    Flutter counts only the dependencies of the application's own pubspec. A
    plugin is direct when the dependency is that plugin itself (it declares
    plugins: those), or when it is a library the application owns that
    depends on the plugin (the plugins its direct dependencies declare). The
    plugin dependencies of a third-party pub package never make a plugin
    direct. Both come from the dependency's own provider, so this reads no
    closure.
    """
    if info.own_plugins:
        return info.own_plugins
    if _is_pub_package(dep):
        return ()
    return info.near_plugins

def collect_flutter_plugin_deps(deps):
    """Collects the plugin sets `deps` propagate on `FlutterInfo`.

    An application and a platform integration-test rule both read the same
    channels off their dependencies; collecting them here keeps one definition
    of what a plugin dependency contributes. Both are terminal: the plugin
    depset is expanded here, once.

    A plugin reached through a dependency without `FlutterInfo` (a plain
    `dart_library`) is collected from what `flutter_info_forward_aspect`
    forwarded through it. It is direct when that dependency is a library the
    application owns and declares the plugin as a dependency of its own, as
    through a `flutter_library`; never through a pub package.

    Args:
        deps: Targets that may carry `FlutterInfo` (`flutter_info_of`).

    Returns:
        A struct with `all_plugins` (one plugin struct per name, in the
        registrants' order: each dependency's own plugins before its
        dependencies'), and one depset per plugin library kind, plus
        `apple_privacy_manifests`.
    """
    infos = [(dep, flutter_info_of(dep)) for dep in deps]
    infos = [(dep, info) for dep, info in infos if info != None]
    direct = {}
    for dep, info in infos:
        for name in _direct_names(dep, info):
            direct[name] = True

    # lint-allow: depset-flatten terminal: an application registers its closure's plugins, once
    entries = depset(order = "preorder", transitive = [info.plugins for _, info in infos]).to_list()
    all_plugins = merge_plugin_entries(entries, direct)
    return struct(
        all_plugins = all_plugins,
        apple_plugin_libraries = depset(transitive = [info.apple_plugin_libraries for _, info in infos]),
        apple_privacy_manifests = depset(transitive = [info.apple_privacy_manifests for _, info in infos]),
        linux_plugin_libraries = depset(transitive = [info.linux_plugin_libraries for _, info in infos]),
        windows_plugin_libraries = depset(transitive = [info.windows_plugin_libraries for _, info in infos]),
    )

def flutter_info(
        deps = [],
        plugins = [],
        asset_channels = None,
        plugin_libraries = None,
        native_channels = None,
        stands_for = None):
    """Builds a `FlutterInfo`, merging its dependencies' contributions.

    The caller supplies only what this target contributes itself, grouped into
    the parameter objects built by `flutter_asset_channels()`,
    `flutter_plugin_libraries()` and `flutter_native_channels()`; everything transitive is merged here, so every
    dependency's contribution on every channel arrives without the caller
    naming it. Adding a field to `FlutterInfo` is therefore a change to this
    function and its group constructors, and nothing else. A group the caller
    passes nothing for is left at its default, which contributes empty values.

    An unknown channel fails analysis: an unknown keyword to any group
    constructor is an error, and a hand-built struct missing a field fails when
    its field is read here.

    A `deps` entry with no `FlutterInfo` of its own is read for what
    `flutter_info_forward_aspect` forwarded through it (`flutter_info_of`),
    and skipped when nothing was: a Flutter target's `deps` legally holds
    plain `dart_library` targets, and the plugins below one still reach the
    application. Such an entry declares no plugin, so it makes none near.

    Args:
      deps: Targets whose `FlutterInfo` contributions are merged in. Entries
        that carry none are ignored.
      plugins: Plugin metadata structs this target declares. Deduplicated by
        name against the dependencies' plugins, this target's first.
      asset_channels: A `flutter_asset_channels()` struct with this target's
        `apple_privacy_manifests`.
      plugin_libraries: A `flutter_plugin_libraries()` struct with this
        target's per-platform plugin libraries.
      native_channels: A `flutter_native_channels()` struct with this target's
        `native_libs`, `native_lib_sources`, `binding_contracts` and
        `data_assets`.
      stands_for: The `FlutterInfo` of one of `deps` that this target stands
        for, as a merged pub cycle's member target stands for its member's
        `_flutter_info`: the plugins that dependency declares are this
        target's own too, so an application that depends on this target
        names them. Their entries already arrive through `deps`.

    Returns:
      A `FlutterInfo` carrying this target's channels merged with every dependency's.
    """
    if asset_channels == None:
        asset_channels = flutter_asset_channels()
    if plugin_libraries == None:
        plugin_libraries = flutter_plugin_libraries()
    if native_channels == None:
        native_channels = flutter_native_channels()
    dep_infos = flutter_infos_of(deps)

    near = {}
    for info in dep_infos:
        for name in info.own_plugins:
            near[name] = True

    own = [p.name for p in plugins]
    if stands_for != None:
        own += [name for name in stands_for.own_plugins if name not in own]

    return _build_flutter_info(dep_infos, plugins, asset_channels, plugin_libraries, native_channels, near.keys(), own)

def _build_flutter_info(dep_infos, plugins, asset_channels, plugin_libraries, native_channels, near_plugins, own_plugins):
    """The `FlutterInfo` of `flutter_info()`, over dependency infos already read."""
    assets = _merge_asset_channels(dep_infos, asset_channels)
    libraries = _merge_plugin_libraries(dep_infos, plugin_libraries)
    native = _merge_native_channels(dep_infos, native_channels)

    return FlutterInfo(
        # Preorder: the registrants' order is this target's own plugins, then
        # each dependency's in turn, the first of a name kept.
        plugins = depset(
            [plugin_entry(p) for p in plugins],
            order = "preorder",
            transitive = [info.plugins for info in dep_infos],
        ),
        own_plugins = tuple(own_plugins),
        near_plugins = tuple(near_plugins),
        transitive_native_libs = native.transitive_native_libs,
        native_lib_sources = native.native_lib_sources,
        binding_contracts = native.binding_contracts,
        apple_plugin_libraries = libraries.apple_plugin_libraries,
        linux_plugin_libraries = libraries.linux_plugin_libraries,
        windows_plugin_libraries = libraries.windows_plugin_libraries,
        apple_privacy_manifests = assets.apple_privacy_manifests,
        data_assets = native.data_assets,
    )

# Every channel of `FlutterInfo` but `own_plugins` and `near_plugins`, which
# name plugins rather than carry them.
_CHANNELS = (
    "plugins",
    "transitive_native_libs",
    "native_lib_sources",
    "binding_contracts",
    "apple_plugin_libraries",
    "linux_plugin_libraries",
    "windows_plugin_libraries",
    "apple_privacy_manifests",
    "data_assets",
)

def _carries_anything(info):
    """Whether any channel of `info` holds something. A depset's truth is constant-time."""
    for field in _CHANNELS:
        if getattr(info, field):
            return True
    return False

def _flutter_info_forward_aspect_impl(target, ctx):
    # A target with `FlutterInfo` of its own merged its dependencies already,
    # through `flutter_info()`, whose rule carries this aspect on its `deps`.
    if FlutterInfo in target:
        return []
    deps = getattr(ctx.rule.attr, "deps", None)
    if type(deps) != "list":
        return []
    infos = [info for info in flutter_infos_of(deps) if _carries_anything(info)]

    # Most of a Dart graph reaches no plugin: it forwards nothing, and costs
    # no provider.
    if not infos:
        return []

    # A library the application owns makes the plugins its dependencies
    # declare near, as `flutter_info()` does for a `flutter_library`: an
    # application that depends on it names them, whichever rule the library
    # is. A pub package's are never near: a plugin it reaches is one its own
    # pubspec names, not the application's.
    near = {}
    for info in infos:
        for name in info.own_plugins:
            near[name] = True
    if near and _is_pub_package(target):
        near = {}

    # A chain of plain libraries over one contributor hands its info on as it
    # is, when it names no plugin of its own or near one, as a forwarded one
    # over no plugin never does.
    if len(infos) == 1 and not near and not infos[0].own_plugins and not infos[0].near_plugins:
        return [_ForwardedFlutterInfo(info = infos[0])]

    # The target declares no plugin of its own.
    return [_ForwardedFlutterInfo(info = _build_flutter_info(
        infos,
        plugins = [],
        asset_channels = flutter_asset_channels(),
        plugin_libraries = flutter_plugin_libraries(),
        native_channels = flutter_native_channels(),
        near_plugins = near.keys(),
        own_plugins = (),
    ))]

flutter_info_forward_aspect = aspect(
    implementation = _flutter_info_forward_aspect_impl,
    attr_aspects = ["deps"],
    doc = """Forwards `FlutterInfo` through a dependency that does not provide it.

A plain `dart_library` carries no `FlutterInfo`, and a pub package with no
plugin block, assets, fonts or shaders is one; a plugin below it would
otherwise reach no application. On such a target this returns its `deps`'
`FlutterInfo` merged, on a private provider that `flutter_info_of()` reads.
Every rule attribute read for `FlutterInfo` carries it: `flutter_info()`'s
callers', the applications' and the integration tests'.""",
)

# The attribute `flutter_library` and `flutter_plugin` share for a package's
# link hook, which `flutter_application` runs for the assets it lists in
# `link_hook_assets`. Mirrors `dart_library.link_hook`.
LINK_HOOK_ATTR = attr.label(
    doc = "The package's `hook/link.dart`, if it has one. An application " +
          "that lists the package's assets in `link_hook_assets` runs it " +
          "over the compiler's recorded uses in a release or profile build. " +
          "Keep it out of `srcs`; its imports (`hooks`, `data_assets`, " +
          "`record_use`) are ordinary `deps`.",
    allow_single_file = [".dart"],
)
