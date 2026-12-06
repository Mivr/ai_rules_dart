import 'dart:io';

import 'package:perf/bench.dart';
import 'package:perf/src/flows/catalogue.dart';
import 'package:test/test.dart';

void main() {
  group('flow selection', () {
    final flows = catalogue();
    List<String> ids(String spec) => [
      for (final f in selectFlows(flows, spec)) f.id,
    ];

    test('a plain prefix selects every flow it starts', () {
      final got = ids('dart.bin_');
      expect(got, isNotEmpty);
      expect(got, everyElement(startsWith('dart.bin_')));
      expect(
        got.length,
        flows.where((f) => f.id.startsWith('dart.bin_')).length,
      );
    });

    test('a prefix ending in a dot still works', () {
      expect(ids('analysis.'), everyElement(startsWith('analysis.')));
    });

    test('an exact id selects only itself', () {
      expect(ids('dart.bin_exe.body.rules'), ['dart.bin_exe.body.rules']);
    });

    test('tag: and removal still work', () {
      final cheap = ids('tag:cheap');
      expect(cheap, isNotEmpty);
      expect(
        ids('tag:cheap,-actions_per_source.'),
        isNot(contains('actions_per_source.library.rules')),
      );
    });

    test('a spec matching nothing names itself', () {
      expect(() => selectFlows(flows, 'no.such_'), throwsA(isA<UsageError>()));
    });
  });

  test('generate --binary=true writes the bin package', () async {
    final dir = Directory.systemTemp.createTempSync('benchgen');
    addTearDown(() => dir.deleteSync(recursive: true));
    for (final binary in [false, true]) {
      final out = '${dir.path}/out$binary';
      final code = await bench([
        'generate',
        '--libraries=60',
        '--out=$out',
        '--repo=/repo',
        if (binary) '--binary=true',
      ]);
      expect(code, 0);
      expect(File('$out/bin/BUILD.bazel').existsSync(), binary);
    }
  });

  test('generate --profile=app61k-tiny writes the app workspace', () async {
    final dir = Directory.systemTemp.createTempSync('benchprof');
    addTearDown(() => dir.deleteSync(recursive: true));
    final out = '${dir.path}/out';
    File('${dir.path}/repo/rules_dart/tools/perf/data/app61k.pubspec.lock')
      ..createSync(recursive: true)
      ..writeAsStringSync('packages:\n');
    final code = await bench([
      'generate',
      '--profile=app61k-tiny',
      '--out=$out',
      '--repo=${dir.path}/repo',
    ]);
    expect(code, 0);
    expect(File('$out/app/BUILD.bazel').existsSync(), isTrue);
    expect(File('$out/pubspec.lock').existsSync(), isTrue);
    expect(
      await bench(['generate', '--profile=nope', '--out=$out', '--repo=/r']),
      2,
    );
  });
}
