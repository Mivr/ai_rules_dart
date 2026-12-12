/// A fake app, a stubbed `swift` and `curl`, and the cache, in a temporary directory.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:swiftpm_pin/swiftpm_pin.dart';

/// The directory of `tests/swiftpm_pin/testdata` and the golden model in it.
String testdata() {
  final String golden = Platform.environment['SWIFTPM_PIN_GOLDEN'] ?? '';
  final String? base =
      Platform.environment['RUNFILES_DIR'] ??
      Platform.environment['TEST_SRCDIR'];
  final String path = base != null && !p.isAbsolute(golden)
      ? p.join(base, golden)
      : golden;
  return p.dirname(path);
}

const String _swiftStub = r'''
#!/bin/bash
echo "$*" >> "$STUB_LOG"
if [ "$1" = "--version" ]; then
  echo "Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)"
  exit 0
fi
dir="$3"; scratch="$5"; sub="$6"
case "$sub" in
  resolve)
    mkdir -p "$scratch"
    [ -d "$scratch/checkouts" ] || cp -R "$STUB_CHECKOUTS" "$scratch/checkouts"
    ;;
  show-dependencies)
    sed -e "s#@SCRATCH@#$scratch#g" -e "s#@APP@#$STUB_APP#g" "$STUB_DATA/deps.json"
    ;;
  dump-package|describe)
    name=$(basename "$dir" | tr 'A-Z' 'a-z')
    if [ "$sub" = "dump-package" ]; then
      echo "start $dir" >> "$STUB_LOG.par"; sleep 0.4; echo "end $dir" >> "$STUB_LOG.par"
      file="$name.dump.json"
    else
      file="$name.describe.json"
    fi
    sed -e "s#@CHECKOUT@#$dir#g" "$STUB_DATA/$file"
    ;;
  *) echo "stub: unknown $sub" >&2; exit 2 ;;
esac
''';

const String _curlStub = r'''
#!/bin/bash
echo "curl $*" >> "$STUB_LOG"
printf 'archive:%s' "${@: -1}"
''';

/// What a run of the tool returned.
typedef RunResult = ({int code, String out, String err});

/// One temporary world for a test.
class Fixture {
  Fixture() : root = Directory.systemTemp.createTempSync('swiftpm_pin_test') {
    final String data = testdata();
    Directory(app).createSync(recursive: true);
    final String plugin = p.join(root.path, 'app/plugin/ios/fake_plugin');
    Directory(plugin).createSync(recursive: true);
    File(p.join(plugin, 'Package.swift')).writeAsStringSync(
      '// swift-tools-version: 5.9\nimport PackageDescription\n',
    );
    File(p.join(app, '.flutter-plugins-dependencies')).writeAsStringSync(
      jsonEncode({
        'plugins': {
          'ios': [
            {'name': 'fake_plugin', 'path': p.join(root.path, 'app/plugin/')},
            // A pod-only plugin: no Package.swift, so it is not in this model.
            {
              'name': 'pod_plugin',
              'path': p.join(root.path, 'app/pod_plugin/'),
            },
          ],
        },
      }),
    );
    Directory(p.join(root.path, 'app/pod_plugin/ios'))
        .createSync(recursive: true);
    Directory(
      p.join(
        app,
        'ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage',
      ),
    ).createSync(recursive: true);
    File(
      p.join(
        app,
        'ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage/Package.swift',
      ),
    ).writeAsStringSync('// generated\n');
    Directory(p.dirname(resolved)).createSync(recursive: true);
    File(p.join(data, 'Package.resolved')).copySync(resolved);

    // What `swift package resolve` checks out.
    for (final (String name, List<String> files) in [
      (
        'LibA',
        [
          'Package.swift',
          'Package@swift-6.2.swift',
          'Sources/LibA/a.m',
          'Sources/LibA/b.m',
          'Sources/LibA/include/LibA.h',
          'Sources/LibA/include/Extra/Other.h',
          'Sources/LibA/Resources/PrivacyInfo.xcprivacy',
        ],
      ),
      ('LibB', ['Package.swift']),
    ]) {
      for (final file in files) {
        final f = File(p.join(checkouts, name, file))
          ..createSync(recursive: true);
        f.writeAsStringSync('// $name $file\n');
      }
    }
    File(p.join(root.path, 'bin/swift'))
      ..createSync(recursive: true)
      ..writeAsStringSync(_swiftStub);
    File(p.join(root.path, 'bin/curl')).writeAsStringSync(_curlStub);
    Process.runSync('chmod', [
      '+x',
      p.join(root.path, 'bin/swift'),
      p.join(root.path, 'bin/curl'),
    ]);
    File(log).writeAsStringSync('');
  }

  final Directory root;

  String get app => p.join(root.path, 'app');
  String get cache => p.join(root.path, 'cache');
  String get checkouts => p.join(root.path, 'checkouts');
  String get log => p.join(root.path, 'calls.log');
  String get model => p.join(app, 'swiftpm_model.json');
  String get resolved => p.join(
    app,
    'ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved',
  );
  String get pluginManifest =>
      p.join(app, 'plugin/ios/fake_plugin/Package.swift');

  Map<String, String> environment({
    bool swift = true,
    Map<String, String> extra = const {},
  }) => {
    ...Platform.environment,
    ...extra,
    'BUILD_WORKSPACE_DIRECTORY': root.path,
    'SWIFTPM_PIN_SWIFT': swift
        ? p.join(root.path, 'bin/swift')
        : p.join(root.path, 'bin/no_swift_here'),
    'SWIFTPM_PIN_CURL': p.join(root.path, 'bin/curl'),
    'SWIFTPM_PIN_CACHE_DIR': cache,
    'STUB_LOG': log,
    'STUB_DATA': testdata(),
    'STUB_CHECKOUTS': checkouts,
    'STUB_APP': app,
  };

  /// Runs the tool with `--app app` and [args]; returns the exit code and what it printed.
  Future<RunResult> run(
    List<String> args, {
    bool swift = true,
    Map<String, String> env = const {},
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final int code = await swiftpmPin(
      ['--app', 'app', ...args],
      environment: environment(swift: swift, extra: env),
      out: out,
      err: err,
    );
    return (code: code, out: '$out', err: '$err');
  }

  /// The calls the stub saw that run `<sub>` (`dump-package`, `describe`, ...), one string each.
  List<String> calls(String sub) => [
    for (final String line in File(log).readAsLinesSync())
      if (line.contains(' $sub')) line,
  ];

  /// `dump-package` calls in a package checkout (not the plugin's).
  List<String> packageEvaluations() => [
    for (final String line in calls('dump-package'))
      if (line.contains('/checkouts/')) line,
  ];

  void dispose() => root.deleteSync(recursive: true);
}

/// Runs the pin with another environment than the fixture's.
Future<int> runWith(
  Fixture f,
  Map<String, String> env,
  StringSink out,
  StringSink err,
) => swiftpmPin(['--app', 'app'], environment: env, out: out, err: err);
