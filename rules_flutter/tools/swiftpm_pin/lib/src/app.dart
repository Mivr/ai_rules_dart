/// The app's files the pin reads: the plugins with a `Package.swift` and `Package.resolved`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:swiftpm_pin/src/util.dart';

/// The prefix of the root a pub package's directory is named by.
const String pubRootPrefix = 'flutter_pub:';

/// The root name of the app's own directory (for `host_inputs` files).
const String appRoot = 'app';

/// A Flutter app with an iOS side: the directory of its `pubspec.yaml`.
class App {
  /// The app at [dir]; [resolvedOverride] names its `Package.resolved` (relative to [dir]).
  App(this.dir, {this.resolvedOverride});

  /// The directory of `pubspec.yaml`.
  final String dir;

  /// `--resolved`, or `null` for the places Xcode writes it.
  final String? resolvedOverride;

  /// `flutter pub get`'s list of the plugins and their platforms.
  String get pluginsFile => p.join(dir, '.flutter-plugins-dependencies');

  /// `Package.resolved` of the app: [resolvedOverride], else the workspace's, else the project's.
  String get resolved {
    if (resolvedOverride != null) return p.join(dir, resolvedOverride);
    for (final String candidate in _resolvedPlaces) {
      final String path = p.join(dir, candidate);
      if (File(path).existsSync()) return path;
    }
    return p.join(dir, _resolvedPlaces.first);
  }

  static const List<String> _resolvedPlaces = [
    'ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved',
    'ios/Runner.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved',
  ];

  /// The aggregate package Flutter generates for the plugins that have a `Package.swift`.
  String get generatedPackage => p.join(
    dir,
    'ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage',
  );

  /// Refuses an app on which `flutter pub get` has not run.
  void requirePubGet() {
    if (!File(pluginsFile).existsSync()) {
      throw PinException(
        '$pluginsFile does not exist: run `flutter pub get` in $dir first',
      );
    }
  }

  /// The iOS plugins by name with their directory (the pub package's root), from `pluginsFile`.
  Map<String, String> iosPlugins() {
    requirePubGet();
    final Object? decoded;
    try {
      decoded = jsonDecode(File(pluginsFile).readAsStringSync());
    } on FormatException catch (e) {
      throw PinException('$pluginsFile is not JSON (${e.message})');
    }
    final Object? plugins = decoded is Map ? decoded['plugins'] : null;
    final Object? ios = plugins is Map ? plugins['ios'] : null;
    final result = <String, String>{};
    if (ios is List) {
      for (final Object? plugin in ios) {
        if (plugin is Map &&
            plugin['name'] is String &&
            plugin['path'] is String) {
          result[plugin['name'] as String] = p.normalize(
            p.absolute(p.join(dir, plugin['path'] as String)),
          );
        }
      }
    }
    return result;
  }

  /// The directory of the plugin's Swift package (`ios/<name>` or `darwin/<name>` of the plugin), or
  /// `null` when the plugin has no `Package.swift` for iOS (it is a pod).
  static String? packageDirOf(String pluginDir, String name) {
    for (final platform in ['ios', 'darwin']) {
      final String dir = p.join(pluginDir, platform, name);
      if (File(p.join(dir, 'Package.swift')).existsSync()) return dir;
    }
    return null;
  }

  /// The real directory a root name stands for: `flutter_pub:<name>` is that plugin's directory,
  /// `app` the app's.
  String rootDir(String root, Map<String, String> plugins) {
    if (root == appRoot) return dir;
    if (root.startsWith(pubRootPrefix)) {
      final String? plugin = plugins[root.substring(pubRootPrefix.length)];
      if (plugin != null) return plugin;
      throw PinException(
        'root $root is not a plugin of $pluginsFile any more',
      );
    }
    throw PinException(
      'unknown root $root (`$appRoot` or `$pubRootPrefix<name>`)',
    );
  }

  /// The file a `host_inputs` entry `<root>:<path>` names, or a refusal that says what is wrong.
  String hostFile(String entry, Map<String, String> plugins) {
    final int colon = entry.startsWith(pubRootPrefix)
        ? entry.indexOf(':', pubRootPrefix.length)
        : entry.indexOf(':');
    if (colon < 0) {
      throw PinException(
        'host input `$entry` is not `<root>:<path>` (`$appRoot:ios/Runner.xcodeproj/project.pbxproj`)',
      );
    }
    final String path = entry.substring(colon + 1);
    if (p.isAbsolute(path) || p.split(p.normalize(path)).contains('..')) {
      throw PinException(
        'host input `$entry`: the path must stay inside its root, not start with `/` or `..`',
      );
    }
    return p.join(rootDir(entry.substring(0, colon), plugins), path);
  }
}
