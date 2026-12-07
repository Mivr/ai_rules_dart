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

  group('generate --structure', () {
    late Directory dir;
    late String repo;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('benchstruct');
      repo = '${dir.path}/repo';
      File('$repo/rules_dart/tools/perf/data/app61k.pubspec.lock')
        ..createSync(recursive: true)
        ..writeAsStringSync('packages:\n');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<int> generate(List<String> extra) => bench([
      'generate',
      '--profile=app61k-tiny',
      '--out=${dir.path}/out',
      '--repo=$repo',
      ...extra,
    ]);

    test(
      'real with its defaults writes a workspace, and knobs change it',
      () async {
        expect(await generate(['--structure=real']), 0);
        expect(File('${dir.path}/out/app/BUILD.bazel').existsSync(), isTrue);
        expect(
          await generate(['--structure=real', '--part-every=20', '--layers=4']),
          0,
        );
      },
    );

    test('rejects a knob that is not a number or is out of range', () async {
      for (final bad in [
        '--part-every=abc',
        '--part-every=0',
        '--part-every=1',
        '--part-every=-5',
        '--part-every=2.5',
        '--layers=0',
        '--layers=',
        '--scc-share-big=1.5',
        '--scc-share-small=-0.1',
        '--scc-share-big=nan',
        '--mean-imports=inf',
        '--mean-imports=abc',
        '--hub-share=2',
        '--back-edges=-1',
        '--export-share=x',
        '--small-cycles=0.7',
      ]) {
        expect(
          await generate([
            '--structure=real',
            if (bad == '--small-cycles=0.7') '--medium-cycles=0.5',
            bad,
          ]),
          2,
          reason: bad,
        );
      }
    });

    test('rejects a knob without real, and an unknown structure', () async {
      expect(await generate(['--part-every=20']), 2);
      expect(await generate(['--structure=flat', '--layers=4']), 2);
      expect(await generate(['--structure=tangled']), 2);
    });

    test(
      '--names: v1 and v2 write their own workspaces, bad knobs are errors',
      () async {
        expect(await generate(['--names=v1']), 0);
        expect(Directory('${dir.path}/out').existsSync(), isTrue);
        expect(
          await generate([
            '--names=v2',
            '--shared-rate=0.2',
            '--shared-pool=5',
            '--seed=3',
          ]),
          0,
        );
        // The shared knobs are v2's: v1 rejects them, and nothing falls back to a default.
        expect(await generate(['--names=v1', '--shared-rate=0.2']), 2);
        expect(await generate(['--names=v1', '--shared-pool=5']), 2);
        for (final bad in [
          '--shared-rate=x',
          '--shared-rate=1.5',
          '--shared-rate=-0.1',
          '--shared-pool=0',
          '--shared-pool=61',
          '--shared-pool=2.5',
          '--seed=abc',
          '--seed=-1',
          '--names=v3',
        ]) {
          expect(await generate([bad]), 2, reason: bad);
        }
      },
    );
  });
}
