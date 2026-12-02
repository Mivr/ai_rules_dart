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

import 'package:flutter_dev/src/kernel_seed.dart';

/// The defines the stock tool sets itself, whatever its command line says (`--flavor`, the pubspec's
/// version, `flutter --version`, `flutter config`), and refuses in `--dart-define`. The libraries of
/// `package:flutter` that read them keep the values the Bazel build gave them, as in the app Bazel
/// installed; a library the stock tool recompiles sees its own.
const Set<String> stockToolDefines = <String>{
  'FLUTTER_APP_FLAVOR',
  'FLUTTER_BUILD_NAME',
  'FLUTTER_BUILD_NUMBER',
  'FLUTTER_VERSION',
  'FLUTTER_CHANNEL',
  'FLUTTER_GIT_URL',
  'FLUTTER_FRAMEWORK_REVISION',
  'FLUTTER_ENGINE_REVISION',
  'FLUTTER_DART_VERSION',
  'FLUTTER_ENABLED_FEATURE_FLAGS',
};

/// The library whose constant names the plugin registrant (`-Dflutter.dart_plugin_registrant`):
/// the Bazel kernel's names Bazel's registrant, so the stock tool always recompiles it.
const String registrantLookupLibrary =
    'package:flutter/src/dart_plugin_registrant.dart';

/// The debug kernel of an application, as the `flutter_dev_files` aspect describes it.
class SeedKernel {
  /// A kernel at [path] (absolute), compiled with [defines] after the lines of [definesFile].
  new({
    required this.path,
    required this.trackWidgetCreation,
    required this.defines,
    required this.definesFile,
  });

  /// The kernel file.
  final String path;

  /// Whether it was compiled with `--track-widget-creation`.
  final bool trackWidgetCreation;

  /// Its `KEY=VALUE` defines.
  final List<String> defines;

  /// Its `dart_defines` file (absolute), one `-DKEY=VALUE` per line, or null.
  final String? definesFile;

  /// The environment it compiled with: the file's lines, then [defines] (the last one wins).
  Map<String, String> environment() {
    final env = <String, String>{};
    final String? file = definesFile;
    if (file != null) {
      for (final String line in File(file).readAsLinesSync()) {
        final String l = line.trim();
        if (l.startsWith('-D')) _put(env, l.substring(2));
      }
    }
    for (final String d in defines) {
      _put(env, d);
    }
    return env;
  }
}

void _put(Map<String, String> env, String define) {
  final int eq = define.indexOf('=');
  if (eq <= 0) return;
  env[define.substring(0, eq)] = define.substring(eq + 1);
}

/// Why the stock tool, run with [args], would not compile the libraries of a kernel as they are,
/// or null when it would: the kernel was compiled with [trackWidgetCreation] and [environment]
/// (`SeedKernel.environment`).
String? seedMismatch(
  List<String> args, {
  required bool trackWidgetCreation,
  required Map<String, String> environment,
}) {
  final stock = <String, String>{};
  bool? track;
  for (var i = 0; i < args.length; i++) {
    final String a = args[i];
    final String? next = i + 1 < args.length ? args[i + 1] : null;
    // The value of option [name] at [a], given as `name=value` or as the next argument.
    String? valueOf(String name) => a == name
        ? next
        : a.startsWith('$name=')
        ? a.substring(name.length + 1)
        : null;

    if (a == '--track-widget-creation') track = true;
    if (a == '--no-track-widget-creation') track = false;
    if (a.startsWith('--dart-define-from-file')) {
      return 'it reads defines from a file (--dart-define-from-file)';
    }
    if (a.startsWith('--extra-front-end-options') ||
        a.startsWith('--enable-experiment')) {
      return 'it compiles with front-end options of its own (${a.split('=').first})';
    }
    final String? define = a == '-D'
        ? next
        : a.startsWith('-D')
        ? a.substring(2)
        : valueOf('--dart-define') ?? valueOf('--dart-defines');
    final String? flavor = valueOf('--flavor');
    if (define != null) {
      _put(stock, define);
    } else if (flavor != null) {
      stock['FLUTTER_APP_FLAVOR'] = flavor;
    } else {
      continue;
    }
    if (a == '-D' ||
        a == '--dart-define' ||
        a == '--dart-defines' ||
        a == '--flavor') {
      i++;
    }
  }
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
  final String want = <String>[
    for (final k in differ)
      if (environment.containsKey(k) && !stockToolDefines.contains(k))
        '--dart-define=$k=${environment[k]}',
  ].join(' ');
  return 'its defines differ from the ones Bazel compiled the app with (${differ.join(', ')})'
      '${want.isEmpty ? '' : "; pass $want to start from Bazel's kernel"}';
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
