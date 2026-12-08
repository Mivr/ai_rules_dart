/// The staleness check of `bazel run //:apple_pin -- --check`.
///
/// It compares the committed model with what it was pinned from, and only with what does not depend
/// on whose gems ran CocoaPods: the Podfile's checksum, the plugins with an iOS side and their
/// versions, and the pods with their versions. It never compares `podfile.lock_sha256` or a pod's
/// `checksum`: a path pod's checksum is the SHA-1 of JSON the `json` gem writes, so a developer's
/// own `pod install` moves both without any change to the app (docs/apple-model.md, "Staleness").
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// The model schema this tool writes and reads.
const int modelSchema = 1;

/// What the app is now, read from its files: the inputs of [staleness].
class AppState {
  /// The state of an app whose `ios/Podfile` has the bytes [podfile].
  AppState({
    required this.podfile,
    required this.plugins,
    required this.pods,
  });

  /// The bytes of `ios/Podfile`.
  final List<int> podfile;

  /// The plugins with an iOS side (`.flutter-plugins-dependencies`), with their versions in
  /// `pubspec.lock`; `null` for a plugin the lock does not name.
  final Map<String, String?> plugins;

  /// The pods of `ios/Podfile.lock` by root name, with their versions; `null` when there is no
  /// `Podfile.lock`.
  final Map<String, String>? pods;
}

/// The differences between [model] (a decoded `apple_model.json`) and [now], one line each; empty when
/// the model is current.
List<String> staleness(Map<String, Object?> model, AppState now) {
  final lines = <String>[];
  final Object? podfile = model['podfile'];
  final Object? pinnedChecksum = podfile is Map ? podfile['checksum'] : null;
  final checksum = sha1.convert(now.podfile).toString();
  if (pinnedChecksum != checksum) {
    lines.add(
      'ios/Podfile has changed (its SHA-1 is $checksum, the model was pinned from $pinnedChecksum)',
    );
  }

  final Map<String, String?> pinnedPlugins = _versions(model['pub_packages']);
  lines.addAll(
    _compare(
      pinned: pinnedPlugins,
      now: now.plugins,
      what: 'plugin',
      where: 'pubspec.lock',
    ),
  );

  final Map<String, String>? pods = now.pods;
  if (pods == null) {
    lines.add('ios/Podfile.lock does not exist; the model was pinned with one');
  } else {
    lines.addAll(
      _compare(
        pinned: pinnedPods(model),
        now: pods,
        what: 'pod',
        where: 'ios/Podfile.lock',
      ),
    );
  }
  return lines;
}

/// The pods of [model] by root name (the part of a spec name before `/`), with their versions.
Map<String, String?> pinnedPods(Map<String, Object?> model) {
  final result = <String, String?>{};
  final Object? pods = model['pods'];
  if (pods is! Map) return result;
  for (final MapEntry<Object?, Object?>(:key, :value) in pods.entries) {
    if (value is! Map) continue;
    final Object? specs = value['specs'];
    final Object? first = specs is List && specs.isNotEmpty ? specs.first : key;
    final Object? version = value['version'];
    result['$first'.split('/').first] = version is String ? version : null;
  }
  return result;
}

/// The pods a `Podfile.lock` lists under `PODS`, by root name, with their versions. [lock] is the
/// decoded YAML; an entry is `"<name> (<version>)"`, alone or as the key of its dependency list.
Map<String, String> lockedPods(Object? lock) {
  final result = <String, String>{};
  final Object? pods = lock is Map ? lock['PODS'] : null;
  if (pods is! List) return result;
  for (final Object? item in pods) {
    final Object? entry = item is Map && item.length == 1
        ? item.keys.first
        : item;
    if (entry is! String) continue;
    final RegExpMatch? match = _nameAndVersion.firstMatch(entry);
    if (match == null) continue;
    result[match.group(1)!.split('/').first] = match.group(2)!;
  }
  return result;
}

/// CocoaPods' spelling of a spec and its version in `Podfile.lock`.
final RegExp _nameAndVersion = RegExp(r'^(\S+) \((.+)\)$');

Map<String, String?> _versions(Object? packages) {
  final result = <String, String?>{};
  if (packages is! Map) return result;
  for (final MapEntry<Object?, Object?>(:key, :value) in packages.entries) {
    final Object? version = value is Map ? value['version'] : null;
    result['$key'] = version is String ? version : null;
  }
  return result;
}

List<String> _compare({
  required Map<String, String?> pinned,
  required Map<String, String?> now,
  required String what,
  required String where,
}) {
  final lines = <String>[];
  final List<String> names = <String>{...pinned.keys, ...now.keys}.toList()
    ..sort();
  for (final name in names) {
    final bool wasThere = pinned.containsKey(name);
    final bool isThere = now.containsKey(name);
    if (!wasThere) {
      lines.add('$what $name ${now[name]} is in $where and not in the model');
    } else if (!isThere) {
      lines.add(
        '$what $name ${pinned[name]} is in the model and no longer in $where',
      );
    } else if (pinned[name] != now[name]) {
      lines.add(
        '$what $name is ${now[name]} in $where (the model has ${pinned[name]})',
      );
    }
  }
  return lines;
}

/// The model's schema number, or a sentence saying what is wrong with it.
({int? schema, String? problem}) schemaOf(Object? decoded) {
  if (decoded is! Map) return (schema: null, problem: 'is not a JSON object');
  final Object? schema = decoded['schema'];
  if (schema is! int) return (schema: null, problem: 'has no schema number');
  if (schema != modelSchema) {
    return (
      schema: schema,
      problem: 'has schema $schema and this tool reads schema $modelSchema',
    );
  }
  return (schema: schema, problem: null);
}

/// Decodes [text] as JSON, or `null` when it is not JSON.
Object? tryJson(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

/// Where the text [now] first departs from [was], as lines to print: the line number and both lines,
/// each cut to 160 characters. Empty when the two are equal.
List<String> firstDifference(String was, String now) {
  if (was == now) return const [];
  final List<String> a = const LineSplitter().convert(was);
  final List<String> b = const LineSplitter().convert(now);
  var line = 0;
  while (line < a.length && line < b.length && a[line] == b[line]) {
    line++;
  }
  if (line == a.length && line == b.length) {
    return [
      'the lines are the same; their line ends or the last newline differ',
    ];
  }
  String shown(List<String> lines) => line < lines.length
      ? _cut(lines[line])
      : '(the text ends before this line)';
  return [
    'first difference at line ${line + 1}:',
    '  committed: ${shown(a)}',
    '  the pin:   ${shown(b)}',
  ];
}

String _cut(String line) =>
    line.length > 160 ? '${line.substring(0, 160)}...' : line;
