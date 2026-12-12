/// The staleness check of `bazel run //:swiftpm_pin -- --check`.
///
/// It evaluates nothing and needs no Swift toolchain: it hashes the files the model was pinned from
/// (the plugins' `Package.swift` and `Package@swift-*.swift`, the app's `Package.resolved`, the files of
/// `host_inputs`) and names each one whose hash differs. The packages' own manifests are not read:
/// `Package.resolved` fixes their revisions.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:swiftpm_pin/src/app.dart';
import 'package:swiftpm_pin/src/util.dart';

/// The model's schema number problem as a sentence, or `null` when this tool reads [decoded].
String? schemaProblem(Object? decoded) {
  if (decoded is! Map) return 'is not a JSON object';
  final Object? schema = decoded['schema'];
  if (schema is! int) return 'has no schema number';
  if (schema != modelSchema) {
    return 'has schema $schema and this tool reads schema $modelSchema';
  }
  return null;
}

/// Every `Package.swift` and `Package@swift-*.swift` in [dir].
List<String> manifestFilesIn(String dir) {
  final names = <String>[];
  for (final FileSystemEntity entity in Directory(dir).listSync()) {
    final String name = p.basename(entity.path);
    if (entity is File &&
        (name == 'Package.swift' ||
            (name.startsWith('Package@swift-') && name.endsWith('.swift')))) {
      names.add(name);
    }
  }
  return names..sort();
}

/// The differences between [model] (a decoded `swiftpm_model.json`) and the files now, one line each,
/// in the order of the model's keys; empty when the model is current.
List<String> staleness(Map<String, Object?> model, App app) {
  final lines = <String>[];
  final Map<String, String> plugins = app.iosPlugins();
  final Object? inputs = model['inputs'];
  final Map<String, Object?> input = inputs is Map<String, Object?>
      ? inputs
      : const {};

  final String resolved = app.resolved;
  final String? resolvedNow = fileSha(resolved);
  final Object? resolvedPinned = input['Package.resolved'];
  if (resolvedNow == null) {
    lines.add(
      '${p.relative(resolved, from: app.dir)} does not exist; the model was pinned with one',
    );
  } else if (resolvedNow != resolvedPinned) {
    lines.add(
      '${p.relative(resolved, from: app.dir)} has changed (sha256 is now '
      '${resolvedNow.substring(7)}, the model was pinned from '
      '${_digest(resolvedPinned)})',
    );
  }

  final Object? manifests = input['manifests'];
  final pinned = <String, String>{
    if (manifests is Map<String, Object?>)
      for (final MapEntry<String, Object?> e in manifests.entries)
        e.key: '${e.value}',
  };
  final Set<String> seenDirs = {};
  for (final String key in pinned.keys.toList()..sort()) {
    final int slash = key.indexOf('/');
    final String root = slash < 0 ? key : key.substring(0, slash);
    final String file = key.substring(slash + 1);
    final String path;
    try {
      path = p.join(app.rootDir(root, plugins), file);
    } on PinException catch (e) {
      lines.add('$key: ${e.message}');
      continue;
    }
    seenDirs.add('$root/${p.dirname(file)}');
    final String? now = fileSha(path);
    if (now == null) {
      lines.add('$key does not exist any more');
    } else if (now != pinned[key]) {
      lines.add(
        '$key has changed (sha256 is now ${now.substring(7)}, the model was pinned from '
        '${_digest(pinned[key])})',
      );
    }
  }
  // A manifest that appeared beside a pinned one (`Package@swift-6.2.swift`) can change the choice.
  for (final String dirKey in seenDirs.toList()..sort()) {
    final int slash = dirKey.indexOf('/');
    final String root = dirKey.substring(0, slash);
    final String rel = dirKey.substring(slash + 1);
    final String dir;
    try {
      dir = p.join(app.rootDir(root, plugins), rel);
    } on PinException {
      continue;
    }
    if (!Directory(dir).existsSync()) continue;
    for (final String name in manifestFilesIn(dir)) {
      final key = '$root/${p.normalize(p.join(rel, name))}';
      if (!pinned.containsKey(key)) {
        lines.add('$key is a manifest the model was not pinned from');
      }
    }
  }

  // The plugins with a Package.swift, against the model's.
  final Object? roots = model['roots'];
  final pinnedRoots = <String>{
    if (roots is Map<String, Object?>) ...roots.keys,
  };
  final nowRoots = <String>{
    for (final MapEntry<String, String> e in plugins.entries)
      if (App.packageDirOf(e.value, e.key) != null) '$pubRootPrefix${e.key}',
  };
  for (final String root in nowRoots.difference(pinnedRoots).toList()..sort()) {
    lines.add(
      'plugin ${root.substring(pubRootPrefix.length)} has a Package.swift and is not in the model',
    );
  }
  for (final String root in pinnedRoots.difference(nowRoots).toList()..sort()) {
    lines.add(
      'plugin ${root.substring(pubRootPrefix.length)} is in the model and has no Package.swift now',
    );
  }

  // Host inputs: the files a manifest read outside its package.
  final Object? host = input['host_inputs'];
  final Object? files = host is Map ? host['files'] : null;
  if (files is Map<String, Object?>) {
    for (final String entry in files.keys.toList()..sort()) {
      final String? now;
      try {
        now = fileSha(app.hostFile(entry, plugins));
      } on PinException catch (e) {
        lines.add('host input $entry: ${e.message}');
        continue;
      }
      if (now == null) {
        lines.add('host input $entry does not exist any more');
      } else if (now != files[entry]) {
        lines.add(
          'host input $entry has changed (sha256 is now ${now.substring(7)}, the model was '
          'pinned from ${_digest(files[entry])})',
        );
      }
    }
  }
  return lines;
}

String _digest(Object? value) => value is String && value.startsWith('sha256:')
    ? value.substring(7)
    : '$value';
