import 'dart:convert';

import 'package:apple_pin/src/check.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const String _podfile = "platform :ios, '13.0'\n";

/// A Podfile.lock as CocoaPods writes it; [checksum] stands for the SHA-1 of a plugin's podspec JSON,
/// which depends on the `json` gem of whoever ran `pod install`.
String _lock({String mapsVersion = '9.4.0', String checksum = 'aaaa'}) =>
    '''
PODS:
  - Flutter (1.0.0)
  - Google-Maps-iOS-Utils (6.1.0):
    - GoogleMaps (~> 9.0)
  - GoogleMaps ($mapsVersion):
    - GoogleMaps/Maps (= $mapsVersion)
  - GoogleMaps/Maps ($mapsVersion)
  - url_launcher_ios (0.0.1):
    - Flutter

SPEC CHECKSUMS:
  Flutter: cabc95a1d2626b1b06e7179b784ebcf0c0cde467
  url_launcher_ios: $checksum

PODFILE CHECKSUM: ${sha1.convert(utf8.encode(_podfile))}

COCOAPODS: 1.16.2
''';

Map<String, Object?> _model({
  String lockSha = 'bbbb',
  String checksum = 'aaaa',
}) => {
  'schema': 1,
  'podfile': {
    'checksum': sha1.convert(utf8.encode(_podfile)).toString(),
    'lock_sha256': lockSha,
  },
  'pub_packages': {
    'url_launcher_ios': {'version': '6.4.2'},
  },
  'pods': {
    'Flutter': {
      'version': '1.0.0',
      'specs': ['Flutter'],
    },
    'Google-Maps-iOS-Utils': {
      'version': '6.1.0',
      'specs': ['Google-Maps-iOS-Utils'],
    },
    'GoogleMaps': {
      'version': '9.4.0',
      'specs': ['GoogleMaps', 'GoogleMaps/Maps'],
    },
    'url_launcher_ios': {
      'version': '0.0.1',
      'checksum': checksum,
      'specs': ['url_launcher_ios'],
    },
  },
};

AppState _state({
  String podfile = _podfile,
  String pluginVersion = '6.4.2',
  String lock = '',
}) => AppState(
  podfile: utf8.encode(podfile),
  plugins: {'url_launcher_ios': pluginVersion},
  pods: lockedPods(loadYaml(lock.isEmpty ? _lock() : lock)),
);

void main() {
  test('a model pinned from the app as it is is current', () {
    expect(staleness(_model(), _state()), isEmpty);
  });

  test(
    'another json gem moves the checksums and nothing the check compares',
    () {
      // What a Mac developer's own `pod install` with json 2.7.2 does to a lock pinned with 3.2.0.
      final AppState now = _state(lock: _lock(checksum: 'cccc'));
      expect(
        staleness(_model(lockSha: 'dddd', checksum: 'eeee'), now),
        isEmpty,
      );
    },
  );

  test('a changed Podfile makes the model stale', () {
    final List<String> lines = staleness(
      _model(),
      _state(podfile: "platform :ios, '15.0'\n"),
    );
    expect(lines, hasLength(1));
    expect(lines.single, startsWith('ios/Podfile has changed'));
  });

  test('another version of a plugin makes the model stale and names it', () {
    expect(staleness(_model(), _state(pluginVersion: '6.4.1')), [
      'plugin url_launcher_ios is 6.4.1 in pubspec.lock (the model has 6.4.2)',
    ]);
  });

  test('a plugin added or removed is named', () {
    final now = AppState(
      podfile: utf8.encode(_podfile),
      plugins: {'image_picker_ios': '0.8.13+16'},
      pods: lockedPods(loadYaml(_lock())),
    );
    expect(staleness(_model(), now), [
      'plugin image_picker_ios 0.8.13+16 is in pubspec.lock and not in the model',
      'plugin url_launcher_ios 6.4.2 is in the model and no longer in pubspec.lock',
    ]);
  });

  test('another pod version in Podfile.lock is named by its root pod', () {
    expect(staleness(_model(), _state(lock: _lock(mapsVersion: '9.5.0'))), [
      'pod GoogleMaps is 9.5.0 in ios/Podfile.lock (the model has 9.4.0)',
    ]);
  });

  test('no Podfile.lock is stale', () {
    final now = AppState(
      podfile: utf8.encode(_podfile),
      plugins: {'url_launcher_ios': '6.4.2'},
      pods: null,
    );
    expect(staleness(_model(), now), [
      'ios/Podfile.lock does not exist; the model was pinned with one',
    ]);
  });

  test('lockedPods takes root names from subspecs and dependency lists', () {
    expect(lockedPods(loadYaml(_lock())), {
      'Flutter': '1.0.0',
      'Google-Maps-iOS-Utils': '6.1.0',
      'GoogleMaps': '9.4.0',
      'url_launcher_ios': '0.0.1',
    });
  });

  test('a schema this tool does not read is named with the one it reads', () {
    expect(schemaOf({'schema': 1}).problem, isNull);
    expect(
      schemaOf({'schema': 2}).problem,
      'has schema 2 and this tool reads schema 1',
    );
    expect(schemaOf(<Object?>[]).problem, 'is not a JSON object');
    expect(schemaOf(<String, Object?>{}).problem, 'has no schema number');
  });

  test('firstDifference names the first line that differs', () {
    expect(firstDifference('a\nb\n', 'a\nb\n'), isEmpty);
    expect(firstDifference('a\n"x": "1.16.2"\nc\n', 'a\n"x": "1.16.3"\nc\n'), [
      'first difference at line 2:',
      '  committed: "x": "1.16.2"',
      '  the pin:   "x": "1.16.3"',
    ]);
    expect(firstDifference('a\n', 'a\nb\n'), [
      'first difference at line 2:',
      '  committed: (the text ends before this line)',
      '  the pin:   b',
    ]);
    expect(firstDifference('a\n', 'a'), [
      'the lines are the same; their line ends or the last newline differ',
    ]);
  });
}
