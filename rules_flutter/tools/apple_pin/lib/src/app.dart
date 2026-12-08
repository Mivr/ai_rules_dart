/// The app's files the pin reads, and the stock steps it takes before CocoaPods runs.
library;

import 'dart:convert';
import 'dart:io';

import 'package:apple_pin/src/check.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

/// A refusal: what is missing and how to fix it. The tool prints the message and exits 1.
class PinException implements Exception {
  /// A refusal that says [message].
  PinException(this.message);

  /// What to tell the user.
  final String message;

  @override
  String toString() => message;
}

/// A Flutter app with an iOS side: the directory of its `pubspec.yaml`.
class App {
  /// The app at [dir].
  App(this.dir);

  /// The directory of `pubspec.yaml`.
  final String dir;

  /// The Xcode side of the app, as `flutter create --platforms=ios` writes it.
  String get ios => p.join(dir, 'ios');

  /// The Podfile CocoaPods installs.
  String get podfile => p.join(ios, 'Podfile');

  /// The lock CocoaPods writes beside it.
  String get podfileLock => p.join(ios, 'Podfile.lock');

  /// `flutter pub get`'s list of the plugins and their platforms.
  String get pluginsFile => p.join(dir, '.flutter-plugins-dependencies');

  /// What `flutter pub get` writes for Xcode, the Flutter SDK's path among it.
  String get generatedXcconfig => p.join(ios, 'Flutter', 'Generated.xcconfig');

  /// Refuses an app the pin cannot run on, naming the step that is missing.
  void requirePinnable() {
    if (!Directory(p.join(ios, 'Runner.xcodeproj')).existsSync()) {
      throw PinException(
        "$ios has no Runner.xcodeproj. The pin installs the app's stock iOS project: create it with "
        '`flutter create --platforms=ios .` in $dir',
      );
    }
    requirePubGet();
  }

  /// Refuses an app on which `flutter pub get` has not run.
  void requirePubGet() {
    for (final String file in [pluginsFile, generatedXcconfig]) {
      if (!File(file).existsSync()) {
        throw PinException(
          'run `flutter pub get` in $dir first: CocoaPods reads the plugin list and the path of the '
          'Flutter SDK it writes ($file does not exist)',
        );
      }
    }
  }

  /// The Flutter SDK `flutter pub get` ran with: `FLUTTER_ROOT` of `Generated.xcconfig`, which the
  /// Podfile reads to find Flutter's `podhelper.rb`.
  String flutterRoot() {
    for (final String line in File(generatedXcconfig).readAsLinesSync()) {
      if (line.startsWith('FLUTTER_ROOT=')) {
        return line.substring('FLUTTER_ROOT='.length).trim();
      }
    }
    throw PinException(
      '$generatedXcconfig names no FLUTTER_ROOT; run `flutter pub get` in $dir again',
    );
  }

  /// The plugins with an iOS side, from `.flutter-plugins-dependencies`: name and directory.
  List<({String name, String path})> iosPlugins() {
    final Object? decoded = tryJson(File(pluginsFile).readAsStringSync());
    final Object? plugins = decoded is Map ? decoded['plugins'] : null;
    final Object? ios = plugins is Map ? plugins['ios'] : null;
    if (ios is! List) return const [];
    return [
      for (final Object? plugin in ios)
        if (plugin case {'name': final String name, 'path': final String path})
          (name: name, path: path),
    ];
  }

  /// The versions of [names] in `pubspec.lock`; `null` for a name the lock does not have.
  Map<String, String?> lockedVersions(Iterable<String> names) {
    final Object? lock = loadYaml(
      File(p.join(dir, 'pubspec.lock')).readAsStringSync(),
    );
    final Object? packages = lock is Map ? lock['packages'] : null;
    return {
      for (final name in names)
        name: switch (packages is Map ? packages[name] : null) {
          {'version': final String version} => version,
          _ => null,
        },
    };
  }

  /// The pub cache the plugins were fetched into: the directory above `hosted/` of a hosted
  /// plugin's path. `null` when no plugin comes from the cache.
  String? pubCache() {
    for (final ({String name, String path}) plugin in iosPlugins()) {
      final List<String> parts = p.split(plugin.path);
      final int hosted = parts.indexOf('hosted');
      if (hosted > 0) return p.joinAll(parts.take(hosted));
    }
    return null;
  }

  /// Whether `pubspec.yaml` turns Swift Package Manager off for the app's plugins
  /// (`flutter: config: enable-swift-package-manager: false`). With it on, a Mac builds the
  /// plugins that ship a `Package.swift` through SwiftPM, not as the pods of this model.
  bool swiftPackageManagerOff() {
    final Object? pubspec = loadYaml(
      File(p.join(dir, 'pubspec.yaml')).readAsStringSync(),
    );
    return switch (pubspec) {
      {'flutter': {'config': {'enable-swift-package-manager': false}}} => true,
      _ => false,
    };
  }

  /// The app's state for the staleness check.
  AppState state() {
    final Map<String, String?> plugins = lockedVersions(
      iosPlugins().map((plugin) => plugin.name),
    );
    final lock = File(podfileLock);
    return AppState(
      podfile: File(podfile).readAsBytesSync(),
      plugins: plugins,
      pods: lock.existsSync()
          ? lockedPods(loadYaml(lock.readAsStringSync()))
          : null,
    );
  }

  /// Writes `ios/Podfile` from the Flutter SDK's template when the app has none, and makes the
  /// Flutter xcconfig files include CocoaPods' ones, as the stock `flutter build ios` does before
  /// its first `pod install` (`CocoaPods.setupPodfile` in flutter_tools). Returns what it wrote.
  List<String> setUpPodfile(String flutterRoot) {
    final written = <String>[];
    final podfile = File(this.podfile);
    if (!podfile.existsSync()) {
      final template = File(
        p.join(
          flutterRoot,
          'packages',
          'flutter_tools',
          'templates',
          'cocoapods',
          'Podfile-ios',
        ),
      );
      if (!template.existsSync()) {
        throw PinException(
          '$ios has no Podfile and the Flutter SDK at $flutterRoot has no template for one '
          '(${template.path})',
        );
      }
      template.copySync(podfile.path);
      written.add(podfile.path);
    }
    for (final mode in ['Debug', 'Release']) {
      final xcconfig = File(p.join(ios, 'Flutter', '$mode.xcconfig'));
      if (!xcconfig.existsSync()) continue;
      final String text = xcconfig.readAsStringSync();
      if (text.contains('Pods/Target Support Files/Pods-')) continue;
      xcconfig.writeAsStringSync(
        '#include? "Pods/Target Support Files/Pods-Runner/Pods-Runner.${mode.toLowerCase()}.xcconfig"\n$text',
      );
      written.add(xcconfig.path);
    }
    return written;
  }
}

/// A one-line summary of [model] for the tool's messages.
String describe(Map<String, Object?> model) {
  int count(Object? value) => value is Map ? value.length : 0;
  return '${count(model['pub_packages'])} plugins, ${count(model['pods'])} pods';
}

/// Canonical JSON of [value], to compare two parts of models.
String canonicalJson(Object? value) => jsonEncode(value);
