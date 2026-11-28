import 'dart:convert';
import 'dart:io';

import 'package:apple_pin/apple_pin.dart';
import 'package:apple_pin/src/app.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const String _podfile = "platform :ios, '13.0'\n";

late Directory _root;
late String _app;
late String _pubCache;
late String _flutter;

void _write(String path, String text) {
  File(path)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);
}

/// A Flutter app after `flutter pub get` and a pin: one plugin with an iOS side.
void _writeApp({String pluginVersion = '6.4.2'}) {
  _write(p.join(_app, 'pubspec.yaml'), '''
name: app
flutter:
  config:
    enable-swift-package-manager: false
''');
  _write(p.join(_app, 'pubspec.lock'), '''
packages:
  url_launcher_ios:
    dependency: transitive
    description:
      name: url_launcher_ios
      sha256: "8faa"
      url: "https://pub.dev"
    source: hosted
    version: "$pluginVersion"
''');
  final String plugin = p.join(
    _pubCache,
    'hosted',
    'pub.dev',
    'url_launcher_ios-6.4.2',
  );
  _write(
    p.join(_app, '.flutter-plugins-dependencies'),
    jsonEncode({
      'plugins': {
        'ios': [
          {'name': 'url_launcher_ios', 'path': '$plugin/'},
        ],
      },
    }),
  );
  Directory(p.join(_app, 'ios', 'Runner.xcodeproj'))
      .createSync(recursive: true);
  _write(p.join(_app, 'ios', 'Flutter', 'Generated.xcconfig'), '''
// This is a generated file; do not edit or check into version control.
FLUTTER_ROOT=$_flutter
FLUTTER_APPLICATION_PATH=$_app
''');
  _write(
    p.join(_app, 'ios', 'Flutter', 'Debug.xcconfig'),
    '#include "Generated.xcconfig"\n',
  );
  _write(
    p.join(_app, 'ios', 'Flutter', 'Release.xcconfig'),
    '#include "Generated.xcconfig"\n',
  );
  _write(p.join(_app, 'ios', 'Podfile'), _podfile);
  _write(p.join(_app, 'ios', 'Podfile.lock'), '''
PODS:
  - Flutter (1.0.0)
  - url_launcher_ios (0.0.1):
    - Flutter

PODFILE CHECKSUM: ${sha1.convert(utf8.encode(_podfile))}
''');
  _write(
    p.join(_app, 'apple_model.json'),
    jsonEncode({
      'schema': 1,
      'podfile': {'checksum': sha1.convert(utf8.encode(_podfile)).toString()},
      'pub_packages': {
        'url_launcher_ios': {'version': '6.4.2'},
      },
      'pods': {
        'Flutter': {
          'version': '1.0.0',
          'specs': ['Flutter'],
        },
        'url_launcher_ios': {
          'version': '0.0.1',
          'specs': ['url_launcher_ios'],
        },
      },
    }),
  );
}

Map<String, String> get _env => {'BUILD_WORKSPACE_DIRECTORY': _root.path};

void main() {
  setUp(() {
    _root = Directory.systemTemp.createTempSync('apple_pin_test');
    _app = p.join(_root.path, 'app');
    _pubCache = p.join(_root.path, 'pub-cache');
    _flutter = p.join(_root.path, 'flutter');
    _writeApp();
  });
  tearDown(() => _root.deleteSync(recursive: true));

  test('the app names its Flutter SDK, pub cache and plugins', () {
    final app = App(_app);
    expect(app.flutterRoot(), _flutter);
    expect(app.pubCache(), _pubCache);
    expect(app.iosPlugins().map((plugin) => plugin.name), ['url_launcher_ios']);
    expect(app.lockedVersions(['url_launcher_ios', 'nothing']), {
      'url_launcher_ios': '6.4.2',
      'nothing': null,
    });
    expect(app.swiftPackageManagerOff(), isTrue);
  });

  test('a missing Podfile is written from the SDK template, as flutter build ios does', () {
    File(p.join(_app, 'ios', 'Podfile')).deleteSync();
    _write(
      p.join(
        _flutter,
        'packages',
        'flutter_tools',
        'templates',
        'cocoapods',
        'Podfile-ios',
      ),
      '# the template\n',
    );
    final app = App(_app);
    expect(
      app.setUpPodfile(_flutter).map((path) => p.relative(path, from: _app)),
      [
        'ios/Podfile',
        'ios/Flutter/Debug.xcconfig',
        'ios/Flutter/Release.xcconfig',
      ],
    );
    expect(File(app.podfile).readAsStringSync(), '# the template\n');
    expect(
      File(p.join(_app, 'ios', 'Flutter', 'Debug.xcconfig')).readAsStringSync(),
      '#include? "Pods/Target Support Files/Pods-Runner/Pods-Runner.debug.xcconfig"\n'
      '#include "Generated.xcconfig"\n',
    );
    // A second run finds everything in place.
    expect(app.setUpPodfile(_flutter), isEmpty);
  });

  test('without flutter pub get the pin says to run it', () {
    File(p.join(_app, '.flutter-plugins-dependencies')).deleteSync();
    expect(
      () => App(_app).requirePinnable(),
      throwsA(
        isA<PinException>().having(
          (e) => e.message,
          'message',
          startsWith('run `flutter pub get` in $_app first'),
        ),
      ),
    );
  });

  test('--check passes on a current model and fails on a stale one', () async {
    final args = <String>[
      '--check',
      '--app',
      'app',
      '--target',
      '//app:apple_pin',
    ];
    expect(await applePin(args, environment: _env), 0);

    _writeApp(pluginVersion: '6.4.1');
    expect(await applePin(args, environment: _env), 1);

    _writeApp();
    _write(p.join(_app, 'ios', 'Podfile'), "platform :ios, '15.0'\n");
    expect(await applePin(args, environment: _env), 1);
  });

  test('--check refuses a model of another schema', () async {
    _write(p.join(_app, 'apple_model.json'), jsonEncode({'schema': 2}));
    expect(await applePin(['--check', '--app', 'app'], environment: _env), 1);
  });

  test('outside bazel run the tool says so', () async {
    expect(await applePin(['--check'], environment: const {}), 1);
  });
}
