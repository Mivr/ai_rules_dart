/// `bazel run //:apple_pin`: CocoaPods writes the app's Apple model, once.
///
/// The target is a `flutter_apple_pin` (`@rules_flutter//flutter:ios.bzl`) in the BUILD file beside the
/// app's `pubspec.yaml`. Running it lets stock CocoaPods install the app's `ios/Podfile`, in the pin's
/// container when Docker is there and else with the host's Ruby under the pin's `Gemfile.lock`, and
/// writes what CocoaPods computed into `apple_model.json` (docs/apple-model.md). `--check` says,
/// without CocoaPods, whether the committed model is stale; `--reproduce` pins again and fails unless
/// the bytes are the committed ones.
library;

import 'dart:convert';
import 'dart:io';

import 'package:apple_pin/src/app.dart';
import 'package:apple_pin/src/check.dart';
import 'package:apple_pin/src/run.dart';
import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

final ArgParser _parser = ArgParser()
  ..addOption(
    'app',
    help: 'The package of the app, relative to the workspace.',
    defaultsTo: '.',
  )
  ..addOption(
    'out',
    help: 'The model file, relative to the app.',
    defaultsTo: 'apple_model.json',
  )
  ..addOption(
    'target',
    help: 'The pin target, for messages.',
    defaultsTo: '//:apple_pin',
  )
  ..addFlag(
    'check',
    negatable: false,
    help: 'Fail when the committed model is stale; runs no CocoaPods.',
  )
  ..addFlag(
    'reproduce',
    negatable: false,
    help: 'Pin again and fail unless the model is the committed one byte for byte.',
  )
  ..addFlag(
    'docker',
    negatable: false,
    help: "Run CocoaPods in the pin's container.",
  )
  ..addFlag(
    'local',
    negatable: false,
    help: 'Run CocoaPods with the local Ruby, under Bundler.',
  )
  ..addOption(
    'cache-dir',
    help:
        "The pin's cache (CocoaPods' home and downloads, the gems, archive hashes); also "
        'APPLE_PIN_CACHE_DIR. Without it the '
        "container keeps them in the Docker volume $cacheVolume, and --local uses CocoaPods' and "
        "Bundler's own places.",
  )
  ..addFlag('verbose', negatable: false, help: "Show CocoaPods' own output.")
  ..addFlag('help', abbr: 'h', negatable: false);

/// Runs the tool with [args]; returns the exit code. [environment] defaults to the process's.
Future<int> applePin(
  List<String> args, {
  Map<String, String>? environment,
}) async {
  final Map<String, String> env = environment ?? Platform.environment;
  try {
    final ArgResults options;
    try {
      options = _parser.parse(args);
    } on FormatException catch (e) {
      throw PinException('${e.message}\n${_parser.usage}');
    }
    if (options.flag('help')) {
      stdout.writeln(
        'bazel run ${options.option('target')} -- [options]\n${_parser.usage}',
      );
      return 0;
    }
    if (options.flag('docker') && options.flag('local')) {
      throw PinException('--docker and --local exclude each other');
    }
    if (options.flag('check') && options.flag('reproduce')) {
      throw PinException('--check and --reproduce exclude each other');
    }
    final String? workspace = env['BUILD_WORKSPACE_DIRECTORY'];
    if (workspace == null) throw PinException('run this with `bazel run`');
    final app = App(p.normalize(p.join(workspace, options.option('app'))));
    final String out = p.join(app.dir, options.option('out'));
    final String target = options.option('target')!;
    if (options.flag('check')) return _check(app, out, target);
    return await _pin(app, out, target, options, env);
  } on PinException catch (e) {
    stderr.writeln('apple_pin: ${e.message}');
    return 1;
  }
}

int _check(App app, String out, String target) {
  final String name = p.basename(out);
  final Map<String, Object?>? model = readModel(out);
  if (model == null) {
    throw PinException(
      '$out does not exist or is not a model. Pin and commit the result: bazel run $target',
    );
  }
  if (schemaOf(model).problem case final String problem) {
    throw PinException(
      '$name $problem. Pin again and commit the result: bazel run $target',
    );
  }
  app.requirePubGet();
  if (!File(app.podfile).existsSync()) {
    throw PinException(
      '${app.podfile} does not exist; the model was pinned from one',
    );
  }
  final List<String> stale = staleness(model, app.state());
  if (stale.isNotEmpty) {
    stderr.writeln('apple_pin: $name is stale:');
    for (final line in stale) {
      stderr.writeln('  $line');
    }
    stderr.writeln('Pin again and commit the result:\n  bazel run $target');
    return 1;
  }
  stdout.writeln('apple_pin: $name is current (${describe(model)})');
  return 0;
}

Future<int> _pin(
  App app,
  String out,
  String target,
  ArgResults options,
  Map<String, String> env,
) async {
  final String name = p.basename(out);
  final String? toolDirEnv = env['APPLE_PIN_TOOL_DIR'];
  if (toolDirEnv == null) {
    throw PinException(
      'APPLE_PIN_TOOL_DIR is not set: run the tool through its `flutter_apple_pin` target',
    );
  }
  // The runfiles are links; the container mounts, and Bundler reads, the real directory.
  final String toolDir = p.dirname(
    File(p.join(toolDirEnv, 'pin.rb')).resolveSymbolicLinksSync(),
  );
  app.requirePinnable();
  final String flutterRoot = app.flutterRoot();
  for (final String written in app.setUpPodfile(flutterRoot)) {
    stderr.writeln(
      'apple_pin: wrote ${p.relative(written, from: app.dir)} as `flutter build ios` would; '
      'check it in',
    );
  }
  if (!app.swiftPackageManagerOff()) {
    stderr.writeln(
      'apple_pin: warning: pubspec.yaml does not set '
      '`flutter: config: enable-swift-package-manager: false`. On a Mac, Flutter then builds the '
      'plugins that ship a Package.swift with SwiftPM, not as these pods',
    );
  }
  final Mode mode = await chooseMode(
    options.flag('docker')
        ? Mode.docker
        : options.flag('local')
        ? Mode.local
        : null,
    env,
  );
  final lock = File(app.podfileLock);
  final List<int>? lockBefore = lock.existsSync()
      ? lock.readAsBytesSync()
      : null;
  final String? cacheDir = switch (options.option('cache-dir')) {
    final String flag => flag,
    _ => switch (env['APPLE_PIN_CACHE_DIR']) {
      final String dir when dir.isNotEmpty => dir,
      _ => null,
    },
  };
  final run = PinRun(
    app: app,
    toolDir: toolDir,
    cacheDir: cacheDir == null ? null : p.absolute(cacheDir),
    flutterRoot: flutterRoot,
    pubCache: app.pubCache(),
    verbose: options.flag('verbose'),
    environment: env,
  );
  stderr.writeln('apple_pin: CocoaPods installs ios/Podfile (${mode.name})');
  // One directory per run, named by the process: the container writes the model and the engine's
  // stand-ins there.
  final scratch = Directory(p.join(tempRoot(env), 'apple_pin.$pid'));
  if (scratch.existsSync()) scratch.deleteSync(recursive: true);
  scratch.createSync(recursive: true);
  try {
    final newModel = File(await run.run(mode, scratch));
    final newLock = File(p.join(p.dirname(newModel.path), 'Podfile.lock'));
    // The scratch directory was empty: both files are what this run wrote.
    if (!newModel.existsSync() || !newLock.existsSync()) {
      throw PinException(
        'the pin wrote no model or no Podfile.lock into ${scratch.path}',
      );
    }
    final List<int> model = newModel.readAsBytesSync();
    final List<int> generatedLock = newLock.readAsBytesSync();
    final committed = File(out);
    final List<int>? committedModel = committed.existsSync()
        ? committed.readAsBytesSync()
        : null;
    final bool same = _same(committedModel, model);
    final bool lockSame = _same(lockBefore, generatedLock);

    if (options.flag('reproduce')) {
      stderr.writeln(
        'apple_pin: compared ${newModel.path}, written by this run (sha256 ${_sha(model)}), with '
        'the committed $name (sha256 ${_sha(committedModel)}); and ${newLock.path}, the Podfile.lock '
        "this run's CocoaPods generated (sha256 ${_sha(generatedLock)}), with the committed "
        'ios/Podfile.lock (sha256 ${_sha(lockBefore)})',
      );
      if (!lockSame) {
        final String kept = p.join(
          tempRoot(env),
          'apple_pin.$pid.Podfile.lock',
        );
        newLock.copySync(kept);
        stderr.writeln(
          'apple_pin: CocoaPods generates another ios/Podfile.lock than the committed one; it gives '
          '$kept',
        );
        if (lockBefore != null) {
          for (final String line in firstDifference(
            utf8.decode(lockBefore, allowMalformed: true),
            utf8.decode(generatedLock, allowMalformed: true),
          )) {
            stderr.writeln('  $line');
          }
        }
        // `pod install` may have rewritten it; the committed one stays.
        if (lockBefore != null) lock.writeAsBytesSync(lockBefore);
      }
      if (!same) {
        final String kept = p.join(tempRoot(env), 'apple_pin.$pid.$name');
        newModel.copySync(kept);
        stderr.writeln(
          'apple_pin: the pin does not give the committed $name; it gives $kept',
        );
        for (final String line in _differences(
          readModel(out),
          readModel(kept),
        )) {
          stderr.writeln('  $line');
        }
        if (committedModel != null) {
          for (final String line in firstDifference(
            utf8.decode(committedModel, allowMalformed: true),
            utf8.decode(model, allowMalformed: true),
          )) {
            stderr.writeln('  $line');
          }
        }
        return 1;
      }
      if (!lockSame) return 1;
      stdout.writeln(
        'apple_pin: the pin gives $name byte for byte, and the same ios/Podfile.lock',
      );
      return 0;
    }
    if (!same) newModel.copySync(out);
    // CocoaPods leaves a Podfile.lock that means the same as its own untouched; the pin writes its text.
    final bool lockChanged = !lockSame;
    if (!_same(
      lock.existsSync() ? lock.readAsBytesSync() : null,
      generatedLock,
    )) {
      lock.writeAsBytesSync(generatedLock);
    }
    stdout.writeln(
      same
          ? 'apple_pin: unchanged: $out'
          : 'apple_pin: wrote $out (${describe(readModel(out)!)}); check it in',
    );
    if (lockChanged) {
      stdout.writeln(
        'apple_pin: wrote ${app.podfileLock}, the one CocoaPods generated; check it in',
      );
    }
    return 0;
  } finally {
    scratch.deleteSync(recursive: true);
  }
}

String _sha(List<int>? bytes) =>
    bytes == null ? 'none: there is no file' : sha256.convert(bytes).toString();

bool _same(List<int>? a, List<int>? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Where two models differ: top-level sections, and in `pods` the pods.
List<String> _differences(
  Map<String, Object?>? was,
  Map<String, Object?>? now,
) {
  if (was == null || now == null) {
    return const ['one of the two is not a model'];
  }
  final lines = <String>[];
  for (final String key in {...was.keys, ...now.keys}.toList()..sort()) {
    final Object? a = was[key];
    final Object? b = now[key];
    if (key == 'pods' &&
        a is Map<String, Object?> &&
        b is Map<String, Object?>) {
      for (final String pod in {...a.keys, ...b.keys}.toList()..sort()) {
        if (canonicalJson(a[pod]) != canonicalJson(b[pod])) {
          lines.add('pods.$pod differs');
        }
      }
    } else if (canonicalJson(a) != canonicalJson(b)) {
      lines.add('$key differs');
    }
  }
  return lines;
}
