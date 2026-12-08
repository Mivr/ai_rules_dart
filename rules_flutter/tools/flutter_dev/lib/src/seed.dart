/// Starts the stock tool's compiler from the debug kernel Bazel built (`--initialize-from-dill`),
/// so its first compile is incremental instead of the whole program again.
///
/// The stock frontend server keeps every library of a starting kernel whose file it can match and
/// whose text it holds unchanged, and recompiles the rest (see `kernel_seed.dart`). The kept
/// libraries keep what they compiled to, so the seed is only offered when the stock compile would
/// produce the same: the same widget tracking, the same front-end options, and the same defines.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_dev/src/defines.dart';
import 'package:flutter_dev/src/kernel_seed.dart';

/// The library whose constant names the plugin registrant (`-Dflutter.dart_plugin_registrant`):
/// the Bazel kernel's names Bazel's registrant, so the stock tool always recompiles it.
const String registrantLookupLibrary =
    'package:flutter/src/dart_plugin_registrant.dart';

/// The debug kernel of an application, as the `flutter_dev_files` aspect describes it.
class SeedKernel {
  /// A kernel at [path] (absolute).
  SeedKernel({required this.path, required this.trackWidgetCreation});

  /// The kernel file.
  final String path;

  /// Whether it was compiled with `--track-widget-creation`.
  final bool trackWidgetCreation;
}

/// Why the stock tool, run with [args], would not compile the libraries of a kernel as they are,
/// or null when it would: the kernel was compiled with [trackWidgetCreation] and [environment]
/// (`AppDefines.environment`). The defines the stock tool sets itself ([stockToolDefines]) keep
/// the kernel's values: the libraries of `package:flutter` that read them keep the values the
/// Bazel build gave them, as in the app Bazel installed. An explicit `--flavor` is compared.
String? seedMismatch(
  List<String> args, {
  required bool trackWidgetCreation,
  required Map<String, String> environment,
}) {
  final given = StockArgs.parse(args);
  if (given.definesFromFile) {
    return 'it reads defines from a file (--dart-define-from-file)';
  }
  if (given.frontEndOption case final String option) {
    return 'it compiles with front-end options of its own ($option)';
  }
  final stock = <String, String>{
    ...given.defines,
    if (given.flavor case final String flavor) 'FLUTTER_APP_FLAVOR': flavor,
  };
  final bool? track = given.trackWidgetCreation;
  if ((track ?? true) != trackWidgetCreation) {
    return trackWidgetCreation
        ? 'Bazel compiled the app with widget tracking and the stock tool runs without it'
        : 'Bazel compiled the app without widget tracking (track_widget_creation = False)';
  }
  final differ = <String>[];
  for (final key in <String>{...environment.keys, ...stock.keys}) {
    // The stock tool sets these itself; an explicit --flavor is compared.
    if (stockToolDefines.contains(key) && !stock.containsKey(key)) continue;
    if (environment[key] != stock[key]) differ.add(key);
  }
  if (differ.isEmpty) return null;
  differ.sort();
  return 'its defines differ from the ones Bazel compiled the app with (${differ.join(', ')})';
}

/// Maps the `org-dartlang-app:///` URIs of a Bazel kernel to the URIs the stock tool compiles
/// the same files from: each package's root in [bazelConfig] to its root in [stockConfig], the
/// longest root first. Returns null for a URI no root covers.
String? Function(String uri) seedUriMap(
  Map<String, Object?> bazelConfig,
  Map<String, Object?> stockConfig,
) {
  String dir(String root) => root.endsWith('/') ? root : '$root/';
  final stockRoots = <String, String>{
    for (final Map<String, Object?> p
        in (stockConfig['packages']! as List<Object?>)
            .cast<Map<String, Object?>>())
      p['name']! as String: dir(p['rootUri']! as String),
  };
  final roots = <(String, Uri)>[];
  for (final p in (bazelConfig['packages']! as List<Object?>)) {
    final package = p! as Map<String, Object?>;
    final root = package['rootUri']! as String;
    final String? stock = stockRoots[package['name']];
    if (stock == null || !root.startsWith('org-dartlang-app:')) continue;
    roots.add((dir(root), Uri.parse(stock)));
  }
  roots.sort((a, b) => b.$1.length.compareTo(a.$1.length));
  return (String uri) {
    for (final (from, to) in roots) {
      if (uri.startsWith(from)) {
        return to.resolve(uri.substring(from.length)).toString();
      }
    }
    return null;
  };
}

/// The file URI the stock tool compiles [packageUri] from, by [stockConfig]; null when the
/// config has no such package.
String? stockFileUri(Map<String, Object?> stockConfig, String packageUri) {
  final Uri uri = Uri.parse(packageUri);
  final String name = uri.pathSegments.first;
  for (final p in (stockConfig['packages']! as List<Object?>)) {
    final package = p! as Map<String, Object?>;
    if (package['name'] != name) continue;
    final root = package['rootUri']! as String;
    final Uri lib = Uri.parse(
      root.endsWith('/') ? root : '$root/',
    ).resolve((package['packageUri'] as String?) ?? 'lib/');
    return lib.resolve(uri.pathSegments.skip(1).join('/')).toString();
  }
  return null;
}

/// Marks the start of a build: writes `build_start` in [dir] and returns its modification time.
///
/// The time comes from the file system that holds the sources, so [writeSeed] compares their
/// modification times with a time of the same clock and resolution.
DateTime markBuildStart(String dir) {
  Directory(dir).createSync(recursive: true);
  final marker = File('$dir/build_start')..writeAsStringSync('$pid');
  return marker.lastModifiedSync();
}

/// Writes the seed of [kernel] to `<dir>/seed.dill`, or keeps the one there when it was written
/// from the same kernel file with the same [stockConfig]; returns its path and what was written.
///
/// A file gets its text in the seed only when it is older than [buildStart]: Bazel compiled what
/// the seed then holds. A newer file, and the registrant lookup library, get none, so the stock
/// compiler recompiles them.
({String path, SeedStats? stats}) writeSeed({
  required SeedKernel kernel,
  required String dir,
  required Map<String, Object?> bazelConfig,
  required Map<String, Object?> stockConfig,
  required DateTime buildStart,
}) {
  final seed = '$dir/seed.dill';
  final stamp = File('$dir/seed.json');
  final FileStat stat = File(kernel.path).statSync();
  final String key = jsonEncode(<String, Object?>{
    'kernel': kernel.path,
    'size': stat.size,
    'modified': stat.modified.microsecondsSinceEpoch,
    'config': stockConfig,
  });
  if (File(seed).existsSync() &&
      stamp.existsSync() &&
      stamp.readAsStringSync() == key) {
    return (path: seed, stats: null);
  }
  if (stamp.existsSync()) stamp.deleteSync();
  Directory(dir).createSync(recursive: true);
  final String? registrant = stockFileUri(stockConfig, registrantLookupLibrary);
  final SeedStats stats = writeKernelSeed(
    kernel.path,
    seed,
    mapUri: seedUriMap(bazelConfig, stockConfig),
    sourceOf: (String uri) {
      if (!uri.startsWith('file:') || uri == registrant) return null;
      final file = File.fromUri(Uri.parse(uri));
      final FileStat s = file.statSync();
      if (s.type == FileSystemEntityType.notFound ||
          !s.modified.isBefore(buildStart)) {
        return null;
      }
      final Uint8List bytes = file.readAsBytesSync();
      return bytes;
    },
  );
  stamp.writeAsStringSync(key);
  return (path: seed, stats: stats);
}
