import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fixture.dart';

void main() {
  late Fixture f;
  setUp(() async {
    f = Fixture();
    File(p.join(f.app, 'ios/Host.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('one');
    final RunResult r = await f.run(['--host-input', 'app:ios/Host.txt']);
    expect(r.code, 0, reason: r.err);
    File(f.log).writeAsStringSync('');
  });
  tearDown(() => f.dispose());

  const manifestKey = 'flutter_pub:fake_plugin/ios/fake_plugin/Package.swift';

  test(
    '--check passes on a clean model, on Linux without Swift, running nothing',
    () async {
      final RunResult r = await f.run(['--check'], swift: false);
      expect(r.code, 0, reason: r.err);
      expect(r.out, contains('is current'));
      expect(r.out, contains('Swift 6.4.2'));
      expect(
        File(f.log).readAsStringSync(),
        isEmpty,
        reason: 'no swift, no curl',
      );
    },
  );

  test('--check names the first stale file after one byte of a Package.swift changes', () async {
    final manifest = File(f.pluginManifest);
    manifest.writeAsStringSync('${manifest.readAsStringSync()} ');
    final RunResult r = await f.run(['--check'], swift: false);
    expect(r.code, 1);
    expect(r.err, contains('swiftpm_model.json is stale'));
    expect(
      r.err.split('\n').firstWhere((l) => l.startsWith('  ')),
      contains(manifestKey),
    );
    expect(r.err, contains('bazel run //:swiftpm_pin'));
  });

  test('--check names Package.resolved when it changes', () async {
    File(f.resolved)
        .writeAsStringSync('${File(f.resolved).readAsStringSync()} ');
    final RunResult r = await f.run(['--check'], swift: false);
    expect(r.code, 1);
    expect(r.err, contains('Package.resolved has changed'));
  });

  test(
    'a new Package@swift-*.swift beside a pinned manifest is stale',
    () async {
      File(p.join(p.dirname(f.pluginManifest), 'Package@swift-6.2.swift'))
          .writeAsStringSync('//');
      final RunResult r = await f.run(['--check'], swift: false);
      expect(r.code, 1);
      expect(
        r.err,
        contains(
          'Package@swift-6.2.swift is a manifest the model was not pinned from',
        ),
      );
    },
  );

  test(
    'a declared host input is hashed: changing it makes --check stale',
    () async {
      File(p.join(f.app, 'ios/Host.txt')).writeAsStringSync('two');
      final RunResult r = await f.run(['--check'], swift: false);
      expect(r.code, 1);
      expect(r.err, contains('host input app:ios/Host.txt has changed'));
    },
  );

  test('a plugin that gains a Package.swift is stale', () async {
    File(p.join(f.app, 'pod_plugin/ios/pod_plugin/Package.swift'))
      ..createSync(recursive: true)
      ..writeAsStringSync('//');
    final RunResult r = await f.run(['--check'], swift: false);
    expect(r.code, 1);
    expect(
      r.err,
      contains('plugin pod_plugin has a Package.swift and is not in the model'),
    );
  });

  test(
    'an unknown schema, a missing model and a missing pub get are refused',
    () async {
      File(f.model).writeAsStringSync(
        File(f.model)
            .readAsStringSync()
            .replaceFirst('"schema": 1', '"schema": 9'),
      );
      RunResult r = await f.run(['--check'], swift: false);
      expect(r.code, 1);
      expect(r.err, contains('has schema 9'));
      final String good = File(
        f.model,
      ).readAsStringSync().replaceFirst('"schema": 9', '"schema": 1');
      File(f.model).deleteSync();
      r = await f.run(['--check'], swift: false);
      expect(r.err, contains('does not exist'));
      File(f.model).writeAsStringSync(good);
      File(p.join(f.app, '.flutter-plugins-dependencies')).deleteSync();
      r = await f.run(['--check'], swift: false);
      expect(r.err, contains('flutter pub get'));
    },
  );
}
