"""Which model holds a plugin: the split stock Flutter makes between SwiftPM and CocoaPods.

In SwiftPM mode `darwin_dependency_management.dart` (`setUp`) sets
`useCocoapods = swiftPackageCount < totalCount`: `swiftPackageCount` counts the plugins with a
`Package.swift` for the platform, `totalCount` those with a `Package.swift` or a podspec. A plugin
with a `Package.swift` goes to SwiftPM, also when it has a podspec; every other plugin with a podspec
goes to pods (`podhelper.rb` skips the first and takes the second).
"""

load("//flutter/private:versions.bzl", "FLUTTER_VERSIONS")

visibility(["//flutter/...", "//tests/swiftpm_model/..."])

# The line of `useCocoapods = swiftPackageCount < totalCount` in `darwin_dependency_management.dart`
# of each pinned Flutter tag. A version in `FLUTTER_VERSIONS` without a row is refused: its
# tag has to be read again before the rule is trusted for it.
CHECKED_LINES = {
    "3.44.8": 90,
    "3.47.7": 90,
    "3.50.1": 85,
}

def pinned_flutter_versions():
    """The Flutter versions this repository pins (`flutter/private/versions.bzl`)."""
    return sorted(FLUTTER_VERSIONS.keys())

def plugin_model(flutter_version, has_package_swift, has_podspec):
    """The model a plugin belongs in.

    Args:
        flutter_version: A pinned Flutter version.
        has_package_swift: Whether the plugin has a `Package.swift` for the platform.
        has_podspec: Whether it has a podspec for the platform.

    Returns:
        "swiftpm", "pods", or None when the plugin has neither (it is not an Apple plugin).
    """
    if flutter_version not in CHECKED_LINES:
        fail("swiftpm_model: Flutter %s is not in CHECKED_LINES (flutter/private/swiftpm_model/split.bzl): read `darwin_dependency_management.dart` of its tag, and add it." % flutter_version)
    if has_package_swift:
        return "swiftpm"
    if has_podspec:
        return "pods"
    return None

def stock_uses_cocoapods(flutter_version, plugins):
    """Stock's `useCocoapods` for an app in SwiftPM mode.

    Args:
        flutter_version: A pinned Flutter version.
        plugins: A dict from plugin name to a struct with `package_swift` and `podspec` (bools).

    Returns:
        True when stock runs CocoaPods for the app.
    """
    swift_packages = 0
    total = 0
    for plugin in plugins.values():
        plugin_model(flutter_version, plugin.package_swift, plugin.podspec)  # refuses an unchecked version
        if plugin.package_swift:
            swift_packages += 1
        if plugin.package_swift or plugin.podspec:
            total += 1
    return swift_packages < total

def check_split(flutter_version, plugins, swiftpm_model, apple_model, swiftpm_file = "swiftpm_model.json", apple_file = "apple_model.json"):
    """Finds every plugin held by the model stock would not give it to.

    Args:
        flutter_version: A pinned Flutter version.
        plugins: A dict from plugin name to a struct with `package_swift` and `podspec` (bools).
        swiftpm_model: The decoded `swiftpm_model.json`.
        apple_model: The decoded `apple_model.json` (its `pub_packages` name its plugins).
        swiftpm_file: The first file's name or label, for messages.
        apple_file: The second file's name or label, for messages.

    Returns:
        A list of messages, one per plugin in the wrong model, empty when the split is right.
    """
    errors = []
    in_swiftpm = swiftpm_model.get("plugins", {})
    in_pods = apple_model.get("pub_packages", {})
    for name, plugin in plugins.items():
        want = plugin_model(flutter_version, plugin.package_swift, plugin.podspec)
        if want == "pods" and name in in_swiftpm:
            errors.append("plugin `%s` is in %s, but it has no `Package.swift`: it belongs in %s. Fix: `bazel run //:apple_pin`, and `bazel run //:swiftpm_pin` to drop it from %s." % (name, swiftpm_file, apple_file, swiftpm_file))
        elif want == "swiftpm" and name in in_pods:
            errors.append("plugin `%s` is in %s, but it has a `Package.swift`: it belongs in %s. Fix: `bazel run //:swiftpm_pin`, and `bazel run //:apple_pin` to drop it from %s." % (name, apple_file, swiftpm_file, apple_file))
    return errors
