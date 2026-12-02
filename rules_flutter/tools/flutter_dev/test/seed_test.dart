import 'dart:convert';
import 'dart:io';

import 'package:flutter_dev/src/seed.dart';
import 'package:test/test.dart';

import 'kernel_fixture.dart';

Map<String, Object?> _config(Map<String, String> roots) => <String, Object?>{
  'configVersion': 2,
  'packages': <Object?>[
    for (final MapEntry<String, String> e in roots.entries)
      <String, Object?>{
        'name': e.key,
        'rootUri': e.value,
        'packageUri': 'lib/',
      },
  ],
};

void main() {
  group('seedMismatch', () {
    const env = <String, String>{
      'APP_ENV': 'dev',
      'API_URL': 'https://dev.example.com',
      'FLUTTER_APP_FLAVOR': 'dev',
    };
    String? mismatch(List<String> args, {bool track = true}) =>
        seedMismatch(args, trackWidgetCreation: track, environment: env);
    const same = <String>['APP_ENV=dev', 'API_URL=https://dev.example.com'];

    test('the same defines, however they are spelled', () {
      expect(
        mismatch(<String>[
          '-d',
          'emulator-5554',
          for (final d in same) '--dart-define=$d',
        ]),
        isNull,
      );
      expect(mismatch(<String>[for (final d in same) '-D$d']), isNull);
      expect(
        mismatch(<String>[
          for (final d in same) ...<String>['-D', d],
        ]),
        isNull,
      );
      expect(
        mismatch(<String>[
          for (final d in same) ...<String>['--dart-define', d],
        ]),
        isNull,
      );
      expect(
        mismatch(<String>[
          '--dart-defines=${same[0]}',
          '--dart-define=${same[1]}',
        ]),
        isNull,
      );
      // The flavor the stock tool sets itself is Bazel's unless --flavor says otherwise.
      expect(
        mismatch(<String>[for (final d in same) '-D$d', '--flavor', 'dev']),
        isNull,
      );
      expect(
        mismatch(<String>[for (final d in same) '-D$d', '--flavor=dev']),
        isNull,
      );
    });

    test('a define missing, extra or different, with what to pass', () {
      expect(
        mismatch(<String>[]),
        allOf(
          contains('(API_URL, APP_ENV)'),
          contains(
            'pass --dart-define=API_URL=https://dev.example.com --dart-define=APP_ENV=dev',
          ),
        ),
      );
      expect(
        mismatch(<String>[for (final d in same) '-D$d', '-DEXTRA=1']),
        allOf(contains('(EXTRA)'), isNot(contains('pass'))),
      );
      expect(
        mismatch(<String>['-DAPP_ENV=prod', '-D${same[1]}']),
        contains('pass --dart-define=APP_ENV=dev'),
      );
      expect(
        mismatch(<String>[for (final d in same) '-D$d', '--flavor', 'prod']),
        allOf(contains('(FLUTTER_APP_FLAVOR)'), isNot(contains('pass'))),
      );
    });

    test('widget tracking, define files and front-end options', () {
      final args = <String>[for (final d in same) '-D$d'];
      expect(
        mismatch(<String>[...args, '--no-track-widget-creation']),
        contains('widget tracking'),
      );
      expect(mismatch(<String>[...args, '--track-widget-creation']), isNull);
      expect(
        mismatch(args, track: false),
        contains('track_widget_creation = False'),
      );
      expect(
        mismatch(<String>[...args, '--no-track-widget-creation'], track: false),
        isNull,
      );
      expect(
        mismatch(<String>[...args, '--dart-define-from-file=env.json']),
        contains('--dart-define-from-file'),
      );
      expect(
        mismatch(<String>[...args, '--extra-front-end-options=--foo']),
        contains('--extra-front-end-options'),
      );
      expect(
        mismatch(<String>[...args, '--enable-experiment=x']),
        contains('--enable-experiment'),
      );
    });
  });

  test('SeedKernel.environment: the file, then the defines', () {
    final Directory tmp = Directory.systemTemp.createTempSync('seed_test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final file = File('${tmp.path}/app.dart_defines')
      ..writeAsStringSync('-DA=1\n-DB=2=3\n\n-DC=x\n');
    expect(
      SeedKernel(
        path: 'k',
        trackWidgetCreation: true,
        defines: <String>['C=y', 'D='],
        definesFile: file.path,
      ).environment(),
      <String, String>{'A': '1', 'B': '2=3', 'C': 'y', 'D': ''},
    );
  });

  test(
    'seedUriMap: each package root to its stock root, the longest first',
    () {
      final String? Function(String) map = seedUriMap(
        _config(<String, String>{
          'app': 'org-dartlang-app:///',
          'flutter': 'org-dartlang-app:///external/hub__flutter',
          'inner': 'org-dartlang-app:///external/hub__flutter/inner/',
          'sky_engine': 'file:///sdk/sky_engine/',
          'gone': 'org-dartlang-app:///external/gone/',
        }),
        _config(<String, String>{
          'app': 'file:///ws/',
          'flutter': 'file:///ob/external/hub__flutter',
          'inner': 'file:///elsewhere/inner/',
          'sky_engine': 'file:///sdk/sky_engine/',
        }),
      );
      expect(
        map('org-dartlang-app:///lib/main.dart'),
        'file:///ws/lib/main.dart',
      );
      expect(
        map('org-dartlang-app:///external/hub__flutter/lib/widgets.dart'),
        'file:///ob/external/hub__flutter/lib/widgets.dart',
      );
      expect(
        map('org-dartlang-app:///external/hub__flutter/inner/lib/a.dart'),
        'file:///elsewhere/inner/lib/a.dart',
      );
      // A package the stock config lacks falls to the root around it: no file, so no text.
      expect(
        map('org-dartlang-app:///external/gone/lib/a.dart'),
        'file:///ws/external/gone/lib/a.dart',
      );
      expect(map('dart:core'), isNull);
      expect(map('file:///sdk/sky_engine/lib/ui.dart'), isNull);
    },
  );

  test('stockFileUri', () {
    final Map<String, Object?> config = _config(<String, String>{
      'flutter': 'file:///ob/external/hub__flutter',
    });
    expect(
      stockFileUri(config, registrantLookupLibrary),
      'file:///ob/external/hub__flutter/lib/src/dart_plugin_registrant.dart',
    );
    expect(stockFileUri(config, 'package:other/a.dart'), isNull);
  });

  test('markBuildStart: the marker file sets the build start', () {
    final Directory tmp = Directory.systemTemp.createTempSync('mark_test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final old = File('${tmp.path}/old.dart')..writeAsStringSync('');
    old.setLastModifiedSync(DateTime.utc(2020));
    final DateTime start = markBuildStart('${tmp.path}/tool');
    expect(File('${tmp.path}/tool/build_start').lastModifiedSync(), start);
    expect(old.lastModifiedSync().isBefore(start), isTrue);
    final edited = File('${tmp.path}/edited.dart')..writeAsStringSync('');
    edited.setLastModifiedSync(start.add(const Duration(seconds: 1)));
    expect(edited.lastModifiedSync().isBefore(start), isFalse);
  });

  group('writeSeed', () {
    late Directory tmp;
    late String ws;
    late String flutter;
    late Map<String, Object?> bazel;
    late Map<String, Object?> stock;
    late DateTime start;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('seed_test');
      ws = tmp.resolveSymbolicLinksSync();
      flutter = '$ws/flutter';
      bazel = _config(<String, String>{
        'app': 'org-dartlang-app:///',
        'flutter': 'org-dartlang-app:///external/hub__flutter/',
      });
      stock = _config(<String, String>{
        'app': Uri.directory('$ws/app').toString(),
        'flutter': Uri.directory(flutter).toString(),
      });
      start = DateTime.now().subtract(const Duration(minutes: 1));
      final DateTime before = start.subtract(const Duration(minutes: 1));
      for (final f in <String>[
        '$ws/app/lib/main.dart',
        '$ws/app/lib/old.dart',
        '$flutter/lib/src/dart_plugin_registrant.dart',
      ]) {
        File(f)
          ..createSync(recursive: true)
          ..writeAsStringSync('// $f\n')
          ..setLastModifiedSync(before);
      }
      // Edited during the build: not what Bazel compiled.
      File('$ws/app/lib/main.dart').setLastModifiedSync(DateTime.now());
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    SeedKernel kernel(List<Source> sources) {
      final path = '$ws/out/app.dill';
      File(path)
        ..createSync(recursive: true)
        ..writeAsBytesSync(writeComponent(Component(sources: sources)));
      return SeedKernel(
        path: path,
        trackWidgetCreation: true,
        defines: const <String>[],
        definesFile: null,
      );
    }

    ({String path, Object? stats}) write(SeedKernel k) => writeSeed(
      kernel: k,
      dir: '$ws/app/.dart_tool/flutter_dev',
      bazelConfig: bazel,
      stockConfig: stock,
      buildStart: start,
    );

    test(
      'text for the files older than the build, but not the registrant lookup',
      () {
        final SeedKernel k = kernel(<Source>[
          Source('org-dartlang-app:///lib/main.dart'),
          Source('org-dartlang-app:///lib/old.dart'),
          Source('org-dartlang-app:///lib/missing.dart'),
          Source(
            'org-dartlang-app:///external/hub__flutter/lib/src/dart_plugin_registrant.dart',
          ),
          Source(
            'org-dartlang-app:///_flutter_debug_agent/plugin_registrant.dart',
          ),
        ]);
        final ({String path, Object? stats}) seed = write(k);
        expect(seed.path, '$ws/app/.dart_tool/flutter_dev/seed.dill');
        final Component got = readComponent(File(seed.path).readAsBytesSync());
        expect(
          <String, String>{for (final s in got.sources) s.uri: s.text},
          <String, String>{
            'file://$ws/app/lib/main.dart': '',
            'file://$ws/app/lib/old.dart': '// $ws/app/lib/old.dart\n',
            'file://$ws/app/lib/missing.dart': '',
            'file://$flutter/lib/src/dart_plugin_registrant.dart': '',
            'file://$ws/app/_flutter_debug_agent/plugin_registrant.dart': '',
          },
        );
        expect(seed.stats.toString(), contains('sources=1'));
      },
    );

    test('kept while the kernel and the stock config are the same', () {
      final SeedKernel k = kernel(<Source>[
        Source('org-dartlang-app:///lib/old.dart'),
      ]);
      expect(write(k).stats, isNotNull);
      expect(write(k).stats, isNull);
      stock = jsonDecode(jsonEncode(stock)) as Map<String, Object?>
        ..['generator'] = 'other';
      expect(write(k).stats, isNotNull, reason: 'another stock config');
      expect(write(k).stats, isNull);
      File(k.path).writeAsBytesSync(
        writeComponent(
          Component(
            sources: <Source>[
              Source('org-dartlang-app:///lib/main.dart'),
              Source('b'),
            ],
          ),
        ),
      );
      expect(write(k).stats, isNotNull, reason: 'another kernel');
    });
  });
}
