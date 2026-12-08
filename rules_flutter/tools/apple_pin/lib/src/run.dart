/// Where CocoaPods runs: in the pin's container, or under Bundler with the pin's `Gemfile.lock`.
/// Never with whatever `pod` is on `PATH`: another CocoaPods or another `json` gem writes another
/// model (docs/apple-model.md, "Who writes it").
library;

import 'dart:convert';
import 'dart:io';

import 'package:apple_pin/src/app.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// How CocoaPods is started.
enum Mode {
  /// In the container the pin's Dockerfile builds.
  docker,

  /// With the host's Ruby and Bundler, from the pin's Gemfile.lock.
  local,
}

/// The slices of `Flutter.xcframework` that Flutter's `podhelper.rb` lists to set the engine's
/// framework search paths. On a host without the iOS artifacts (Linux) the container gets empty
/// directories of these names, as Flutter 3.47 and 3.50 ship them.
const List<String> engineSlices = ['ios-arm64', 'ios-arm64_x86_64-simulator'];

/// The directories of the engine that `podhelper.rb` requires, under the Flutter SDK.
const List<String> engineDirs = ['ios', 'ios-release'];

/// The Docker volume that holds the container's CocoaPods home, its download cache and the archive
/// hashes, when no `--cache-dir` is given.
const String cacheVolume = 'rules_flutter_apple_pin';

/// Where the cache is inside the container; the Dockerfile makes it writable for every user.
const String _cacheInContainer = '/apple_pin_cache';

/// The files the pin's image is built from.
const List<String> imageFiles = ['Dockerfile', 'Gemfile', 'Gemfile.lock'];

/// Everything one pin run needs.
class PinRun {
  /// A run of the pin on [app].
  PinRun({
    required this.app,
    required this.toolDir,
    required this.cacheDir,
    required this.flutterRoot,
    required this.pubCache,
    required this.verbose,
    required this.environment,
  });

  /// The app.
  final App app;

  /// The directory of `pin.rb`, `Gemfile`, `Gemfile.lock` and `Dockerfile`.
  final String toolDir;

  /// The pin's cache on the host (`--cache-dir`): CocoaPods' home and downloads, the gems of the local
  /// path, archive hashes. `null`: the container keeps them in [cacheVolume], and the local path uses
  /// CocoaPods' and Bundler's own places.
  final String? cacheDir;

  /// The Flutter SDK of the app's `Generated.xcconfig`.
  final String flutterRoot;

  /// The pub cache of the app's plugins, if any comes from one.
  final String? pubCache;

  /// Whether CocoaPods' own output is shown.
  final bool verbose;

  /// The tool's environment; every process the pin starts gets it, with what the pin sets.
  final Map<String, String> environment;

  List<String> _pinArgs(String out, String pinCache) => [
    '--ios',
    app.ios,
    '--out',
    out,
    '--lock-out',
    p.join(p.dirname(out), 'Podfile.lock'),
    '--cache',
    pinCache,
    if (pubCache case final String cache) ...['--pub-cache', cache],
    '--flutter-root',
    flutterRoot,
    if (verbose) '--verbose',
  ];

  /// Runs the pin in [mode] with [scratch] (a fresh directory the pin may write into) and returns the
  /// path of the model it wrote; the Podfile.lock CocoaPods generated is `Podfile.lock` beside it.
  Future<String> run(Mode mode, Directory scratch) => switch (mode) {
    Mode.docker => _docker(scratch.path),
    Mode.local => _local(scratch.path),
  };

  /// The image tag: the hash of what the image is built from, so that a changed lock builds anew.
  String imageTag() {
    final Digest digest = sha256.convert([
      for (final String file in imageFiles) ...[
        ...File(p.join(toolDir, file)).readAsBytesSync(),
        0,
      ],
    ]);
    return 'rules_flutter_apple_pin:${digest.toString().substring(0, 16)}';
  }

  Future<String> _docker(String scratch) async {
    final String tag = imageTag();
    final ProcessResult inspect = await Process.run(
      'docker',
      ['image', 'inspect', '--format', '{{.Id}}', tag],
      environment: environment,
      includeParentEnvironment: false,
    );
    if (inspect.exitCode != 0) {
      stderr.writeln(
        "apple_pin: building the pin's image $tag once (CocoaPods and its gems by Gemfile.lock)",
      );
      final context = Directory(p.join(scratch, 'image'))..createSync();
      for (final String file in imageFiles) {
        File(p.join(toolDir, file)).copySync(p.join(context.path, file));
      }
      await _stream(
        'docker',
        ['build', '-t', tag, context.path],
        'docker build',
      );
    }

    const out = '/apple_pin_out';
    // A host directory Docker had to create would belong to root.
    if (cacheDir case final String dir) {
      Directory(dir).createSync(recursive: true);
    }
    final mounts = <String>[
      '${cacheDir ?? cacheVolume}:$_cacheInContainer',
      '$scratch:$out',
      '${app.dir}:${app.dir}',
      '$toolDir:/apple_pin_tool:ro',
      '${_podhelper()}:${_podhelper()}:ro',
      if (pubCache case final String cache) '$cache:$cache:ro',
      for (final String dir in engineDirs)
        '${_engine(dir, scratch)}:${_engineIn(dir)}:ro',
    ];
    await _stream('docker', [
      'run',
      '--rm',
      ...await _user(),
      for (final mount in mounts) ...['-v', mount],
      '-e',
      'HOME=$_cacheInContainer/home',
      '-e',
      'CP_HOME_DIR=$_cacheInContainer/cocoapods',
      '-e',
      'CP_CACHE_DIR=$_cacheInContainer/cocoapods-cache',
      '-w',
      app.ios,
      tag,
      'ruby',
      '/apple_pin_tool/pin.rb',
      ..._pinArgs('$out/apple_model.json', '$_cacheInContainer/pin'),
    ], 'CocoaPods in the container $tag');
    return p.join(scratch, 'apple_model.json');
  }

  String _podhelper() => p.join(
    flutterRoot,
    'packages',
    'flutter_tools',
    'bin',
    'podhelper.rb',
  );

  /// `--user uid:gid` where the host has them, so that what CocoaPods writes into the app belongs to
  /// the user.
  Future<List<String>> _user() async {
    if (Platform.isWindows) return const [];
    final List<ProcessResult> ids = [
      for (final flag in ['-u', '-g'])
        await Process.run(
          'id',
          [flag],
          environment: environment,
          includeParentEnvironment: false,
        ),
    ];
    if (ids.any((id) => id.exitCode != 0)) return const [];
    return ['--user', ids.map((id) => '${id.stdout}'.trim()).join(':')];
  }

  /// The engine directory the container mounts for [dir]: the SDK's own when it has the iOS
  /// artifacts, else empty slices of the same names in [scratch].
  String _engine(String dir, String scratch) {
    final String real = _engineIn(dir);
    if (Directory(p.join(real, 'Flutter.xcframework')).existsSync()) {
      return real;
    }
    final String stub = p.join(scratch, 'engine', dir);
    for (final String slice in engineSlices) {
      Directory(
        p.join(stub, 'Flutter.xcframework', slice),
      ).createSync(recursive: true);
    }
    return stub;
  }

  String _engineIn(String dir) =>
      p.join(flutterRoot, 'bin', 'cache', 'artifacts', 'engine', dir);

  Future<String> _local(String scratch) async {
    for (final String dir in engineDirs) {
      final String framework = p.join(_engineIn(dir), 'Flutter.xcframework');
      if (!Directory(framework).existsSync()) {
        throw PinException(
          "$framework does not exist, and CocoaPods (Flutter's podhelper.rb) lists it: run "
          '`flutter precache --ios`, or pin in the container (`--docker`)',
        );
      }
    }
    final String? cache = cacheDir;
    final String locale =
        environment['LC_ALL'] ??
        environment['LC_CTYPE'] ??
        environment['LANG'] ??
        '';
    final Map<String, String> env = {
      ...environment,
      'BUNDLE_GEMFILE': p.join(toolDir, 'Gemfile'),
      'BUNDLE_FROZEN': 'true',
      'COCOAPODS_DISABLE_STATS': 'true',
      if (cache != null) ...{
        'BUNDLE_PATH': p.join(cache, 'gems'),
        'BUNDLE_APP_CONFIG': p.join(cache, 'bundle'),
        'CP_HOME_DIR': p.join(cache, 'cocoapods'),
        'CP_CACHE_DIR': p.join(cache, 'cocoapods-cache'),
      },
      // CocoaPods refuses to run without a UTF-8 locale.
      if (!locale.toUpperCase().contains('UTF-8'))
        'LC_ALL': Platform.isMacOS ? 'en_US.UTF-8' : 'C.UTF-8',
    }..remove('RUBYOPT');
    final ProcessResult check = await Process.run(
      'bundle',
      ['check'],
      environment: env,
      includeParentEnvironment: false,
      workingDirectory: app.ios,
    );
    if (check.exitCode != 0) {
      stderr.writeln(
        "apple_pin: installing the pin's gems once (Gemfile.lock)"
        "${cache == null ? '' : ' into ${env['BUNDLE_PATH']}'}",
      );
      await _stream('bundle', ['install'], 'bundle install', environment: env);
    }
    // The archive hashes persist in the cache, or else in the temporary directory.
    final String pinCache = cache != null
        ? p.join(cache, 'pin')
        : p.join(tempRoot(environment), 'rules_flutter_apple_pin');
    final String out = p.join(scratch, 'apple_model.json');
    await _stream(
      'bundle',
      ['exec', 'ruby', p.join(toolDir, 'pin.rb'), ..._pinArgs(out, pinCache)],
      'CocoaPods under Bundler',
      environment: env,
    );
    return out;
  }

  Future<void> _stream(
    String executable,
    List<String> args,
    String what, {
    Map<String, String>? environment,
  }) async {
    final Process process = await Process.start(
      executable,
      args,
      environment: environment ?? this.environment,
      includeParentEnvironment: false,
      workingDirectory: app.ios,
    );
    // The pin's own output is for the user; it goes to stderr so that stdout stays the verdict.
    await Future.wait([
      process.stdout.listen(stderr.add).asFuture<void>(),
      process.stderr.listen(stderr.add).asFuture<void>(),
    ]);
    final int code = await process.exitCode;
    if (code != 0) {
      throw PinException(
        '$what failed (exit $code); the model was not changed',
      );
    }
  }
}

/// Picks the mode: [requested] when given, else the container when Docker answers, else Bundler.
/// Refuses by name when neither is there. [environment] is the tool's.
Future<Mode> chooseMode(
  Mode? requested,
  Map<String, String> environment,
) async {
  Future<bool> docker() => _answers('docker', [
    'version',
    '--format',
    '{{.Server.Version}}',
  ], environment);
  Future<bool> bundler() => _answers('bundle', ['--version'], environment);
  switch (requested) {
    case Mode.docker:
      if (await docker()) return Mode.docker;
      throw PinException(
        '--docker: `docker version` reaches no Docker server. Start Docker, or pin with the local '
        'Ruby (`--local`)',
      );
    case Mode.local:
      if (await bundler()) return Mode.local;
      throw PinException(
        "--local: there is no `bundle` (Ruby's Bundler) on PATH. Install Ruby with Bundler, or pin "
        'in the container (`--docker`)',
      );
    case null:
      if (await docker()) return Mode.docker;
      if (await bundler()) return Mode.local;
      throw PinException(
        'the pin runs CocoaPods in its container (Docker) or under Bundler with its own Gemfile.lock '
        '(Ruby), and neither is here: `docker version` reaches no server and there is no `bundle` '
        'on PATH. It does not run the `pod` on PATH: another CocoaPods or another `json` gem writes '
        'another model. Install Docker, or Ruby with Bundler',
      );
  }
}

Future<bool> _answers(
  String executable,
  List<String> args,
  Map<String, String> environment,
) async {
  try {
    final ProcessResult result = await Process.run(
      executable,
      args,
      environment: environment,
      includeParentEnvironment: false,
    );
    return result.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// The temporary directory of [environment] (`TMPDIR`, or on Windows `TEMP`).
String tempRoot(Map<String, String> environment) =>
    environment['TMPDIR'] ??
    environment['TEMP'] ??
    environment['TMP'] ??
    '/tmp';

/// Decodes the JSON file at [path] as an object, or `null`.
Map<String, Object?>? readModel(String path) {
  final file = File(path);
  if (!file.existsSync()) return null;
  try {
    final Object? decoded = jsonDecode(file.readAsStringSync());
    return decoded is Map<String, Object?> ? decoded : null;
  } on FormatException {
    return null;
  }
}
