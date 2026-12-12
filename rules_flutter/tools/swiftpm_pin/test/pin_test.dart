import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fixture.dart';

void main() {
  late Fixture f;
  setUp(() => f = Fixture());
  tearDown(() => f.dispose());

  test(
    'writing the fixture package gives the checked-in model byte for byte',
    () async {
      final RunResult r = await f.run([]);
      expect(r.code, 0, reason: r.err);
      final String written = File(f.model).readAsStringSync();
      final String? update = Platform.environment['UPDATE_GOLDEN'];
      if (update != null) File(update).writeAsStringSync(written);
      expect(
        written,
        File(p.join(testdata(), 'swiftpm_model.golden')).readAsStringSync(),
      );
    },
  );

  test(
    'writing twice, and from an empty cache, gives identical bytes',
    () async {
      expect((await f.run([])).code, 0);
      final String first = File(f.model).readAsStringSync();
      final RunResult r = await f.run([]);
      expect(r.out, contains('unchanged'));
      expect(File(f.model).readAsStringSync(), first);
      Directory(f.cache).deleteSync(recursive: true);
      Directory(p.join(f.root.path, 'cache2')).createSync();
      expect(
        (await f.run(['--cache-dir', p.join(f.root.path, 'cache2')])).code,
        0,
      );
      expect(File(f.model).readAsStringSync(), first);
    },
  );

  test('no value starts with / and no path of this machine occurs', () async {
    expect((await f.run([])).code, 0);
    final String text = File(f.model).readAsStringSync();
    final stack = <Object?>[jsonDecode(text)];
    while (stack.isNotEmpty) {
      final Object? node = stack.removeLast();
      if (node is String) expect(node, isNot(startsWith('/')));
      if (node is Map) {
        for (final MapEntry<Object?, Object?> e in node.entries) {
          expect(e.key! as String, isNot(startsWith('/')));
          stack.add(e.value);
        }
      }
      if (node is List) stack.addAll(node);
    }
    for (final String path in [
      f.root.path,
      f.app,
      f.cache,
      Platform.environment['HOME'] ?? '/nonexistent-home',
    ]) {
      expect(text, isNot(contains(path)), reason: path);
    }
  });

  test('the model records what each tool supplied', () async {
    expect((await f.run([])).code, 0);
    final model =
        jsonDecode(File(f.model).readAsStringSync()) as Map<String, Object?>;
    final packages = model['packages']! as Map<String, Object?>;
    expect(packages.keys, ['liba', 'libb']);
    final liba =
        (packages['liba']! as Map<String, Object?>)['targets']!
            as Map<String, Object?>;
    final libA = liba['LibA']! as Map<String, Object?>;
    // Only what the plugin reaches: LibA and LibACore, not the test target.
    expect(liba.keys, unorderedEquals(['LibA', 'LibACore']));
    expect(libA['sources'], ['a.m', 'b.m']);
    expect(libA['public_header_files'], ['Extra/Other.h', 'LibA.h']);
    expect(libA['module_map'], {'umbrella': 'include/LibA.h'});
    expect((model['toolchain']! as Map)['manifest_choice'], {
      'liba': 'Package@swift-6.2.swift',
    });
    expect(((packages['liba']! as Map)['source'] as Map)['version'], '1.2.3');
    expect((packages['liba']! as Map)['traits'], ['Extra']);
    expect(((packages['libb']! as Map)['targets'] as Map)['LibBBinary'], {
      'kind': 'binary',
      'url': 'https://example.com/LibB.xcframework.zip',
      'checksum': '0123456789abcdef',
    });
  });

  test('packages are evaluated in parallel', () async {
    expect((await f.run(['--jobs', '4'])).code, 0);
    final List<String> par = [
      for (final String l in File('${f.log}.par').readAsLinesSync())
        if (l.contains('/checkouts/')) l.split(' ').first,
    ];
    expect(par, [
      'start',
      'start',
      'end',
      'end',
    ], reason: 'the two packages overlap');
  });

  test('pinning twice evaluates 0 packages the second time; one change evaluates 1', () async {
    expect((await f.run([])).code, 0);
    expect(f.packageEvaluations(), hasLength(2));
    File(f.log).writeAsStringSync('');
    final RunResult r = await f.run([]);
    expect(r.code, 0, reason: r.err);
    expect(f.packageEvaluations(), isEmpty);
    expect(
      f.calls('dump-package'),
      isEmpty,
      reason: 'the plugin manifest is cached too',
    );
    expect(f.calls('describe'), isEmpty);
    expect(f.calls('curl'), isEmpty, reason: 'no archive is downloaded again');
    expect(r.err, contains('evaluated 0'));

    // One package's manifest changes: only that package is evaluated again.
    final manifest = File(
      p.join(f.cache, 'scratch/checkouts/LibB/Package.swift'),
    );
    manifest.writeAsStringSync('${manifest.readAsStringSync()}// changed\n');
    File(f.log).writeAsStringSync('');
    expect((await f.run([])).code, 0);
    final List<String> again = f.packageEvaluations();
    expect(again, hasLength(1));
    expect(again.single, contains('LibB'));
    expect(f.calls('describe'), hasLength(1));
  });

  test('a changed revision evaluates that package again', () async {
    expect((await f.run([])).code, 0);
    File(f.log).writeAsStringSync('');
    final resolved = File(f.resolved);
    resolved.writeAsStringSync(
      resolved.readAsStringSync().replaceAll('bbbbbbbb', 'cccccccc'),
    );
    expect((await f.run([])).code, 0);
    expect(f.packageEvaluations(), hasLength(1));
    expect(File(f.model).readAsStringSync(), contains('cccccccc'));
  });

  test(
    'the same revision from another URL evaluates again, with its archive',
    () async {
      expect((await f.run([])).code, 0);
      final String before = File(f.model).readAsStringSync();
      File(f.log).writeAsStringSync('');
      final resolved = File(f.resolved);
      resolved.writeAsStringSync(
        resolved.readAsStringSync().replaceAll(
          'https://github.com/example/LibB',
          'https://github.com/fork/LibB',
        ),
      );
      expect((await f.run([])).code, 0);
      expect(f.packageEvaluations(), hasLength(1));
      final String after = File(f.model).readAsStringSync();
      expect(after, contains('https://github.com/fork/LibB/archive/'));
      expect(
        after,
        isNot(contains('https://github.com/example/LibB/archive/')),
      );
      expect(after, isNot(equals(before)));
    },
  );

  test('a declared host input is hashed into the model and recorded', () async {
    File(p.join(f.app, 'ios/Host.txt')).createSync(recursive: true);
    File(p.join(f.app, 'ios/Host.txt')).writeAsStringSync('one');
    final RunResult r = await f.run([
      '--host-input',
      'app:ios/Host.txt',
      '--host-env',
      'PERMISSION_X',
    ]);
    expect(r.code, 0, reason: r.err);
    final model =
        jsonDecode(File(f.model).readAsStringSync()) as Map<String, Object?>;
    final inputs = model['inputs']! as Map<String, Object?>;
    final host = inputs['host_inputs']! as Map<String, Object?>;
    expect(host['env'], ['PERMISSION_X']);
    expect((host['files']! as Map<String, Object?>).keys, [
      'app:ios/Host.txt',
    ]);
  });

  test(
    'a changed host file or variable evaluates again; no change evaluates 0',
    () async {
      final host = File(p.join(f.app, 'ios/Host.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('one');
      final args = ['--host-input', 'app:ios/Host.txt', '--host-env', 'HOST_X'];
      Future<void> pin(Map<String, String> env) async {
        File(f.log).writeAsStringSync('');
        final RunResult r = await f.run(args, env: env);
        expect(r.code, 0, reason: r.err);
        expect(r.err, isNot(contains('secret')));
      }

      await pin({'HOST_X': 'secret-1'});
      expect(f.packageEvaluations(), hasLength(2));

      await pin({'HOST_X': 'secret-1'});
      expect(f.packageEvaluations(), isEmpty);
      expect(f.calls('dump-package'), isEmpty);

      host.writeAsStringSync('two');
      await pin({'HOST_X': 'secret-1'});
      expect(
        f.packageEvaluations(),
        hasLength(2),
        reason: 'a host file changed',
      );
      expect(f.calls('dump-package'), hasLength(3), reason: 'the plugin too');

      await pin({'HOST_X': 'secret-2'});
      expect(
        f.packageEvaluations(),
        hasLength(2),
        reason: 'a variable changed',
      );
      expect(f.calls('dump-package'), hasLength(3), reason: 'the plugin too');

      await pin({});
      expect(f.packageEvaluations(), hasLength(2), reason: 'a variable unset');
      expect(File(f.model).readAsStringSync(), isNot(contains('secret')));
    },
  );

  test('a host input outside its root, or missing, is refused', () async {
    final RunResult r = await f.run(['--host-input', 'app:../x']);
    expect(r.code, 1);
    expect(r.err, contains('stay inside its root'));
    final RunResult m = await f.run(['--host-input', 'app:ios/Missing.txt']);
    expect(m.code, 1);
    expect(m.err, contains('does not exist'));
  });

  test('a condition the schema cannot hold is an error, not a guess', () async {
    final dump = File(p.join(f.root.path, 'data/liba.dump.json'));
    // The stub reads the shared testdata; this one is read from a copy.
    Directory(dump.parent.path).createSync(recursive: true);
    for (final File e in Directory(testdata()).listSync().whereType<File>()) {
      e.copySync(p.join(dump.parent.path, p.basename(e.path)));
    }
    final decoded = jsonDecode(dump.readAsStringSync()) as Map<String, Object?>;
    final targets = decoded['targets']! as List<Object?>;
    final settings =
        (targets.first! as Map<String, Object?>)['settings']! as List<Object?>;
    (settings.first! as Map<String, Object?>)['condition'] = {
      'config': 'debug',
    };
    dump.writeAsStringSync(jsonEncode(decoded));
    final out = StringBuffer();
    final err = StringBuffer();
    final Map<String, String> env = f.environment()
      ..['STUB_DATA'] = dump.parent.path;
    final int code = await runWith(f, env, out, err);
    expect(code, 1);
    expect('$err', contains('build-configuration condition'));
    expect(File(f.model).existsSync(), isFalse);
  });

  test('a public header that is a symlink to a file is listed', () async {
    // `nanopb` publishes `spm_headers/nanopb/pb.h` as a link to the real header.
    Link(
      p.join(f.checkouts, 'LibA/Sources/LibA/include/Linked/Sym.h'),
    ).createSync('../LibA.h', recursive: true);
    final RunResult r = await f.run([]);
    expect(r.code, 0, reason: r.err);
    final model =
        jsonDecode(File(f.model).readAsStringSync()) as Map<String, Object?>;
    final liba =
        ((model['packages']! as Map)['liba']! as Map)['targets']!
            as Map<String, Object?>;
    expect((liba['LibA']! as Map)['public_header_files'], [
      'Extra/Other.h',
      'LibA.h',
      'Linked/Sym.h',
    ]);
  });

  test('a plugin that depends on another plugin by path is pinned', () async {
    // `firebase_messaging` depends on `firebase_core` by path: that package is the other plugin, an
    // app dependency of its own, and not one of the model's packages.
    final data = Directory(p.join(f.root.path, 'data'))
      ..createSync(recursive: true);
    for (final File e in Directory(testdata()).listSync().whereType<File>()) {
      e.copySync(p.join(data.path, p.basename(e.path)));
    }
    File(p.join(data.path, 'other_plugin.dump.json')).writeAsStringSync(
      jsonEncode({
        'name': 'other-plugin',
        'toolsVersion': {'_version': '5.9.0'},
        'targets': [
          {
            'name': 'other_plugin',
            'type': 'regular',
            'path': 'Sources/other_plugin',
            'dependencies': [
              {
                'product': ['LibA', 'LibA', null, null],
              },
              {
                'product': ['fake-plugin', 'fake-plugin', null, null],
              },
            ],
            'settings': <Object?>[],
            'resources': <Object?>[],
          },
        ],
        'products': [
          {
            'name': 'other-plugin',
            'targets': ['other_plugin'],
            'type': {
              'library': ['automatic'],
            },
          },
        ],
      }),
    );
    final String other = p.join(f.root.path, 'app/other/ios/other_plugin');
    Directory(other).createSync(recursive: true);
    File(p.join(other, 'Package.swift')).writeAsStringSync(
      '// swift-tools-version: 5.9\nimport PackageDescription\n',
    );
    final plugins = File(p.join(f.app, '.flutter-plugins-dependencies'));
    final decoded =
        jsonDecode(plugins.readAsStringSync()) as Map<String, Object?>;
    ((decoded['plugins']! as Map)['ios']! as List).add({
      'name': 'other_plugin',
      'path': p.join(f.root.path, 'app/other/'),
    });
    plugins.writeAsStringSync(jsonEncode(decoded));
    final out = StringBuffer();
    final err = StringBuffer();
    final Map<String, String> env = f.environment()..['STUB_DATA'] = data.path;
    expect(await runWith(f, env, out, err), 0, reason: '$err');
    final model =
        jsonDecode(File(f.model).readAsStringSync()) as Map<String, Object?>;
    expect((model['packages']! as Map).keys, ['liba', 'libb']);
    expect((model['plugins']! as Map).keys, ['fake_plugin', 'other_plugin']);
  });
}
