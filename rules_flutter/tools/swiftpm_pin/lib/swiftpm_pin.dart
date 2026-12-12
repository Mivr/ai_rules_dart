/// `bazel run //:swiftpm_pin`: SwiftPM evaluates the app's packages, once; the result is checked in.
///
/// The target is a `flutter_swiftpm_pin` (`@rules_flutter//flutter:ios.bzl`) in the BUILD file beside
/// the app's `pubspec.yaml`. Running it lets SwiftPM resolve and evaluate the packages of the plugins
/// that have a `Package.swift` and writes `swiftpm_model.json` (docs/swiftpm-model.md). `--check`
/// says, without Swift, whether the committed model is stale.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:swiftpm_pin/src/app.dart';
import 'package:swiftpm_pin/src/check.dart';
import 'package:swiftpm_pin/src/pin.dart';
import 'package:swiftpm_pin/src/swift.dart';
import 'package:swiftpm_pin/src/util.dart';

StringSink _out = stdout;
StringSink _err = stderr;

final ArgParser _parser = ArgParser()
  ..addOption(
    'app',
    help: 'The package of the app, relative to the workspace.',
    defaultsTo: '.',
  )
  ..addOption(
    'out',
    help: 'The model file, relative to the app.',
    defaultsTo: 'swiftpm_model.json',
  )
  ..addOption(
    'target',
    help: 'The pin target, for messages.',
    defaultsTo: '//:swiftpm_pin',
  )
  ..addOption(
    'resolved',
    help: "The app's Package.resolved, relative to the app. Default: the one Xcode writes in ios/Runner.xcworkspace.",
  )
  ..addMultiOption(
    'host-input',
    help:
        'A file outside the packages that a manifest reads, as <root>:<path> (app:ios/x or '
        'flutter_pub:<plugin>:<path>). It is hashed into the model and by --check.',
  )
  ..addMultiOption(
    'host-env',
    help:
        'An environment variable name a manifest reads; recorded in the model.',
  )
  ..addFlag(
    'check',
    negatable: false,
    help: 'Fail when the committed model is stale; runs no Swift.',
  )
  ..addOption(
    'swift',
    help: 'The swift executable; also SWIFTPM_PIN_SWIFT. Default: swift.',
  )
  ..addOption(
    'cache-dir',
    help:
        "The pin's cache (evaluated packages, SwiftPM's scratch); also SWIFTPM_PIN_CACHE_DIR. Default: a "
        'directory in the temporary directory.',
  )
  ..addOption('jobs', help: 'Packages evaluated at once.', defaultsTo: '4')
  ..addFlag('help', abbr: 'h', negatable: false);

/// Runs the tool with [args]; returns the exit code. [environment] defaults to the process's.
///
/// [out] and [err] default to standard output and error; a test passes its own.
Future<int> swiftpmPin(
  List<String> args, {
  Map<String, String>? environment,
  StringSink? out,
  StringSink? err,
}) async {
  _out = out ?? stdout;
  _err = err ?? stderr;
  final Map<String, String> env = environment ?? Platform.environment;
  try {
    final ArgResults options;
    try {
      options = _parser.parse(args);
    } on FormatException catch (e) {
      throw PinException('${e.message}\n${_parser.usage}');
    }
    if (options.flag('help')) {
      _out.writeln(
        'bazel run ${options.option('target')} -- [options]\n${_parser.usage}',
      );
      return 0;
    }
    final String? workspace = env['BUILD_WORKSPACE_DIRECTORY'];
    if (workspace == null) throw PinException('run this with `bazel run`');
    final app = App(
      p.normalize(p.join(workspace, options.option('app'))),
      resolvedOverride: options.option('resolved'),
    );
    final String out = p.join(app.dir, options.option('out'));
    final String target = options.option('target')!;
    if (options.flag('check')) return _check(app, out, target);
    return await _pin(app, out, target, options, env);
  } on PinException catch (e) {
    _err.writeln('swiftpm_pin: ${e.message}');
    return 1;
  }
}

int _check(App app, String out, String target) {
  final String name = p.basename(out);
  final file = File(out);
  Object? model;
  if (file.existsSync()) {
    try {
      model = jsonDecode(file.readAsStringSync());
    } on FormatException {
      model = null;
    }
  }
  if (model == null) {
    throw PinException(
      '$out does not exist or is not JSON. Pin and commit the result: bazel run $target',
    );
  }
  if (schemaProblem(model) case final String problem) {
    throw PinException(
      '$name $problem. Pin again and commit the result: bazel run $target',
    );
  }
  final List<String> stale = staleness(model as Map<String, Object?>, app);
  if (stale.isNotEmpty) {
    _err.writeln('swiftpm_pin: $name is stale:');
    for (final line in stale) {
      _err.writeln('  $line');
    }
    _err.writeln('Pin again and commit the result:\n  bazel run $target');
    return 1;
  }
  final Object? toolchain = model['toolchain'];
  final Object? swift = toolchain is Map ? toolchain['swift'] : null;
  _out.writeln(
    'swiftpm_pin: $name is current. It was pinned with Swift $swift; --check does not run Swift, so it '
    'cannot tell whether another toolchain would choose other manifests (`bazel run $target` does)',
  );
  return 0;
}

Future<int> _pin(
  App app,
  String out,
  String target,
  ArgResults options,
  Map<String, String> env,
) async {
  final int? jobs = int.tryParse(options.option('jobs')!);
  if (jobs == null || jobs < 1) {
    throw PinException('--jobs is a positive number');
  }
  final String cache =
      options.option('cache-dir') ??
      env['SWIFTPM_PIN_CACHE_DIR'] ??
      p.join(env['TMPDIR'] ?? '/tmp', 'swiftpm_pin');
  final pin = Pin(
    app: app,
    swift: Swift(
      options.option('swift') ?? env['SWIFTPM_PIN_SWIFT'] ?? 'swift',
      env,
    ),
    cacheDir: p.absolute(cache),
    curl: env['SWIFTPM_PIN_CURL'] ?? 'curl',
    jobs: jobs,
    hostInputs: options.multiOption('host-input'),
    hostEnv: options.multiOption('host-env'),
    log: (line) => _err.writeln('swiftpm_pin: $line'),
  );
  final PinResult result = await pin.run();
  final file = File(out);
  if (file.existsSync() && file.readAsStringSync() == result.bytes) {
    _out.writeln('swiftpm_pin: unchanged: $out');
  } else {
    file.writeAsStringSync(result.bytes);
    _out.writeln('swiftpm_pin: wrote $out; check it in');
  }
  return 0;
}
