// The `analyzer_summary` worker's cache between requests (`analysis_cache.dart`):
// a request served from it prints, exits and writes exactly what one without
// it does, and reads from the store what it did not change.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:analyzer/file_system/physical_file_system.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'analysis_cache.dart';
import 'analyzer_summary.dart';
import 'api_edit_variants.dart';
import 'lib/worker_timing.dart';

final Directory _sdkDir = File(Platform.resolvedExecutable).parent.parent;

/// One request's result.
typedef _Run = ({int code, String printed, Map<String, Uint8List?> files});

void main() {
  late Directory tmp;
  late File sdkSummary;

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('analysis_cache_test');
    sdkSummary = File(p.join(tmp.path, 'sdk.sum'));
    final err = StringBuffer();
    expect(
      await runSingleRequest(
        ['sdk', '--sdk', _sdkDir.path, '--out', sdkSummary.path],
        outSink: err,
        errSink: err,
        resourceProvider: PhysicalResourceProvider.INSTANCE,
      ),
      0,
      reason: '$err',
    );
  });

  tearDownAll(() => tmp.deleteSync(recursive: true));

  /// Runs [args], with [cache] when given, and reads the files it names as
  /// outputs.
  Future<_Run> run(
    List<String> args, {
    AnalysisCache? cache,
    WorkerTiming? timing,
    Map<String, Uint8List> digests = const {},
  }) async {
    final outputs = <String>[
      for (var i = 0; i + 1 < args.length; i++)
        if (const [
          '--stamp',
          '--out',
          '--digest-out',
          '--unused-inputs-out',
        ].contains(args[i]))
          args[i + 1],
    ];
    for (final o in outputs) {
      if (File(o).existsSync()) File(o).deleteSync();
    }
    final printed = StringBuffer();
    final int code = await runCachedRequest(
      args,
      outSink: printed,
      errSink: printed,
      resourceProvider: PhysicalResourceProvider.INSTANCE,
      analysisCache: cache,
      inputDigests: digests,
      timing: timing,
    );
    return (
      code: code,
      printed: printed.toString(),
      files: {
        for (final String o in outputs)
          o: File(o).existsSync() ? File(o).readAsBytesSync() : null,
      },
    );
  }

  void expectSame(_Run cached, _Run fresh) {
    expect(cached.code, fresh.code, reason: cached.printed);
    expect(cached.printed, fresh.printed);
    for (final String o in fresh.files.keys) {
      expect(cached.files[o], fresh.files[o], reason: o);
    }
  }

  /// Writes package [name]'s package config naming itself (rooted at [root])
  /// and [deps] (rooted beside it), at [configPath].
  void writeConfig(
    String configPath,
    String name,
    String root, {
    List<String> deps = const [],
  }) {
    File(configPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'configVersion': 2,
          'packages': [
            for (final (n, r) in [
              (name, root),
              for (final d in deps) (d, p.join(tmp.path, d)),
            ])
              {
                'name': n,
                'rootUri': p.toUri(r).toString(),
                'packageUri': 'lib/',
                'languageVersion': '3.0',
              },
          ],
        }),
      );
  }

  /// The `summarize` arguments of package [name] with [files] below `lib/`.
  List<String> summarizeArgs(
    String name,
    Map<String, String> files, {
    List<String> summaries = const [],
    List<String> deps = const [],
  }) {
    final dir = Directory(p.join(tmp.path, name))..createSync(recursive: true);
    for (final MapEntry(key: String rel, value: String text) in files.entries) {
      File(p.join(dir.path, 'lib', rel))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(text);
    }
    final String config = p.join(dir.path, 'package_config.json');
    writeConfig(config, name, dir.path, deps: deps);
    return [
      'summarize',
      '--sdk',
      _sdkDir.path,
      '--sdk-summary',
      sdkSummary.path,
      '--packages',
      config,
      for (final String rel in files.keys) ...[
        '--source',
        p.join(dir.path, 'lib', rel),
      ],
      for (final String rel in files.keys) ...['--uri', 'package:$name/$rel'],
      for (final String s in summaries) ...['--summary', s],
      '--out',
      p.join(dir.path, '$name.sum'),
      '--digest-out',
      p.join(dir.path, '$name.digest'),
      '--unused-inputs-out',
      p.join(dir.path, '$name.unused'),
    ];
  }

  /// The `analyze` arguments of project [name] with [files] below `lib/`,
  /// checked against [summaries] of the packages [deps].
  List<String> analyzeArgs(
    String name,
    Map<String, String> files, {
    List<String> summaries = const [],
    List<String> deps = const [],
  }) {
    final dir = Directory(p.join(tmp.path, name))..createSync(recursive: true);
    for (final MapEntry(key: String rel, value: String text) in files.entries) {
      File(p.join(dir.path, 'lib', rel))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(text);
    }
    File(p.join(dir.path, 'analysis_options.yaml'))
        .writeAsStringSync('linter:\n  rules:\n    - avoid_print\n');
    writeConfig(
      p.join(dir.path, '.dart_tool', 'package_config.json'),
      name,
      dir.path,
      deps: deps,
    );
    return [
      'analyze',
      '--sdk',
      _sdkDir.path,
      '--sdk-summary',
      sdkSummary.path,
      for (final String s in summaries) ...['--summary', s],
      '--project',
      dir.path,
      for (final String rel in files.keys) ...[
        '--source',
        p.join(dir.path, 'lib', rel),
      ],
      '--stamp',
      p.join(tmp.path, '$name.analyzed'),
    ];
  }

  /// The staged `summarize` request of package [name] with [files] below
  /// `lib/`, as the summary action makes it, and the digests of its inputs.
  ({List<String> args, Map<String, Uint8List> digests, String stage})
  stagedSummarize(
    String name,
    Map<String, String> files, {
    Map<String, String> summaries = const {},
  }) {
    final String dir = p.join(tmp.path, name);
    final String stage = p.join(dir, 'stage');
    final inputs = <String>[sdkSummary.path, ...summaries.values];
    for (final MapEntry(key: String rel, value: String text) in files.entries) {
      final String path = p.join(dir, 'in', 'lib', rel);
      File(path)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(text);
      inputs.add(path);
    }
    return (
      args: [
        'summarize',
        '--sdk',
        _sdkDir.path,
        '--stage-dir',
        stage,
        '--summary-root',
        stage,
        '--packages',
        p.join(stage, '$name.package_config.json'),
        '--out',
        p.join(dir, '$name.sum'),
        '--digest-out',
        p.join(dir, '$name.digest'),
        '--unused-inputs-out',
        p.join(dir, '$name.unused'),
        '--sdk-summary',
        sdkSummary.path,
        for (final String rel in files.keys) ...[
          '--source',
          p.join(stage, 'lib', rel),
          '--stage-from',
          p.join(dir, 'in', 'lib', rel),
          '--uri',
          'package:$name/$rel',
        ],
        '--package-record',
        '$name\t\t3.0',
        '--own-root',
        '$name\t$stage',
        for (final MapEntry(key: String dep, value: String sum)
            in summaries.entries) ...[
          '--summary',
          sum,
          '--package-record',
          '$dep\tlib\t3.0',
        ],
      ],
      digests: {
        for (final String path in inputs)
          p.normalize(path): Uint8List.fromList(
            sha256.convert(File(path).readAsBytesSync()).bytes,
          ),
      },
      stage: stage,
    );
  }

  /// A package of [n] libraries in a chain, each calling the one before.
  Map<String, String> chain(String prefix, int n, {String body = '1'}) => {
    for (var i = 0; i < n; i++)
      'f$i.dart': [
        if (i > 0) "import 'f${i - 1}.dart';",
        'int ${prefix}F$i() => ${i > 0 ? '${prefix}F${i - 1}() + ' : ''}$body;',
        if (i == n - 1) "void ${prefix}Log() { print('x'); }",
      ].join('\n'),
  };

  test('a repeated analysis reads everything from the store', () async {
    final cache = AnalysisCache(maxBytes: 256 << 20);
    final List<String> args = analyzeArgs('repeat', chain('r', 20));
    final _Run fresh = await run(args);
    expect(fresh.printed, contains('avoid_print'));
    final first = WorkerTiming('t');
    expectSame(await run(args, cache: cache, timing: first), fresh);
    final second = WorkerTiming('t');
    expectSame(await run(args, cache: cache, timing: second), fresh);
    expect(second.line(), contains('puts=0'));
    expect(second.line(), isNot(contains('hits=0')));
  });

  test('a body edit re-resolves only the edited library', () async {
    final cache = AnalysisCache(maxBytes: 256 << 20);
    final Map<String, String> files = chain('b', 20);
    await run(analyzeArgs('body', files), cache: cache);
    files['f3.dart'] = files['f3.dart']!.replaceFirst('+ 1;', '+ 2;');
    final List<String> edited = analyzeArgs('body', files);
    final timing = WorkerTiming('t');
    expectSame(
      await run(edited, cache: cache, timing: timing),
      await run(edited),
    );
    // The edited file's resolved unit, and nothing else's, is written again.
    final int puts = int.parse(
      RegExp(r'puts=(\d+)').firstMatch(timing.line())!.group(1)!,
    );
    expect(puts, lessThanOrEqualTo(3), reason: timing.line());
  });

  test('an analysis sees a changed dependency summary, which the analyzer keys do not', () async {
    final cache = AnalysisCache(maxBytes: 256 << 20);
    final List<String> depArgs = summarizeArgs('dep', {
      'd.dart': 'int answer() => 42;\n',
    });
    expect((await run(depArgs)).code, 0);
    final String depSum = p.join(tmp.path, 'dep', 'dep.sum');
    final List<String> userArgs = analyzeArgs(
      'user',
      {'u.dart': "import 'package:dep/d.dart';\nint use() => answer();\n"},
      summaries: [depSum],
      deps: ['dep'],
    );
    final _Run clean = await run(userArgs, cache: cache);
    expect(clean.code, 0, reason: clean.printed);

    // The dependency's API changes; the user's own files do not.
    final List<String> renamed = summarizeArgs('dep', {
      'd.dart': 'int question() => 42;\n',
    });
    expect((await run(renamed)).code, 0);
    final _Run cached = await run(userArgs, cache: cache);
    expectSame(cached, await run(userArgs));
    expect(cached.printed, contains('undefined_function'));
  });

  test(
    'a summary after a body edit reuses the linked bundles and the unused list',
    () async {
      final cache = AnalysisCache(maxBytes: 256 << 20);
      expect(
        (await run(summarizeArgs('lib0', {'a.dart': 'int a() => 1;\n'}))).code,
        0,
      );
      expect(
        (await run(summarizeArgs('lib1', {'b.dart': 'int b() => 1;\n'}))).code,
        0,
      );
      final List<String> sums = [
        p.join(tmp.path, 'lib0', 'lib0.sum'),
        p.join(tmp.path, 'lib1', 'lib1.sum'),
      ];
      final Map<String, String> files = chain('s', 20)
        ..['f0.dart'] = "import 'package:lib0/a.dart';\nint sF0() => a();\n";
      List<String> args() =>
          summarizeArgs('big', files, summaries: sums, deps: ['lib0', 'lib1']);

      final first = WorkerTiming('t');
      final _Run cold = await run(args(), cache: cache, timing: first);
      expect(first.line(), contains('memo=miss'));
      expect(cold.files.values.last, isNotNull);
      expect(utf8.decode(cold.files.values.last!), contains('lib1.sum'));

      files['f7.dart'] = files['f7.dart']!.replaceFirst('+ 1;', '+ 5;');
      final warm = WorkerTiming('t');
      final _Run cached = await run(args(), cache: cache, timing: warm);
      expect(warm.line(), contains('memo=hit'));
      expectSame(cached, await run(args()));

      // An API edit links from source again.
      files['f7.dart'] = '${files['f7.dart']!}\nint extra() => 0;';
      final api = WorkerTiming('t');
      final _Run apiRun = await run(args(), cache: cache, timing: api);
      expect(api.line(), contains('memo=miss'));
      expectSame(apiRun, await run(args()));
    },
  );

  test(
    '--verify-analysis-cache passes a request the cache serves right',
    () async {
      final cache = AnalysisCache(maxBytes: 256 << 20, verify: true);
      final List<String> args = analyzeArgs('verified', chain('v', 5));
      final timing = WorkerTiming('t');
      final _Run r = await run(args, cache: cache, timing: timing);
      expect(r.code, 0, reason: r.printed);
      expect(timing.line(), contains('verify=same'));
    },
  );

  test(
    'the worker flags set the budget, verification, or turn the store off',
    () {
      final args = ['--analysis-cache-mb=12', '--verify-analysis-cache', '--x'];
      final AnalysisCache? cache = takeAnalysisCacheFlags(args);
      expect(args, ['--x']);
      expect(cache!.store.maxBytes, 12 << 20);
      expect(cache.verify, isTrue);
      expect(takeAnalysisCacheFlags(['--analysis-cache-mb=0']), isNull);
      expect(
        takeAnalysisCacheFlags([])!.store.maxBytes,
        defaultAnalysisCacheMb << 20,
      );
      expect(
        () => takeAnalysisCacheFlags(['--analysis-cache-mb=x']),
        throwsFormatException,
      );
    },
  );

  test('the store evicts least recently used entries past its budget', () {
    final store = AnalysisByteCache(maxBytes: 10);
    store.put('a', Uint8List(4));
    store.put('b', Uint8List(4));
    expect(store.get('a'), isNotNull);
    store.put('c', Uint8List(4));
    expect(store.get('b'), isNull);
    expect(store.get('a'), isNotNull);
    expect(store.bytes, 8);
    store.put('huge', Uint8List(11));
    expect(store.get('huge'), isNull);
  });

  test('parsed units are shared across salts, nothing else is', () {
    final store = AnalysisByteCache(maxBytes: 1 << 20);
    final one = SaltedByteStore(store, 'one');
    final two = SaltedByteStore(store, 'two');
    one.putGet('k.unlinked2', Uint8List(1));
    one.putGet('k.linked', Uint8List(1));
    expect(two.get('k.unlinked2'), isNotNull);
    expect(two.get('k.linked'), isNull);
    expect(one.get('k.linked'), isNotNull);
    final unlinkedOnly = SaltedByteStore(
      store,
      'one',
      reads: CacheReads.unlinkedOnly,
    );
    expect(unlinkedOnly.get('k.linked'), isNull);
    expect(unlinkedOnly.get('k.unlinked2'), isNotNull);
  });

  group('summary replay', () {
    /// Runs [files] of [name] with [cache] and without, expects the two to
    /// agree and the stage directory to be left empty, and returns the
    /// cached run's timing line.
    Future<String> both(
      String name,
      Map<String, String> files,
      AnalysisCache cache,
    ) async {
      final ({List<String> args, Map<String, Uint8List> digests, String stage})
      r = stagedSummarize(name, files);
      final timing = WorkerTiming('t');
      final _Run cached = await run(
        r.args,
        cache: cache,
        timing: timing,
        digests: r.digests,
      );
      expect(Directory(r.stage).listSync(), isEmpty);
      final _Run fresh = await run(r.args);
      expectSame(cached, fresh);
      expect(cached.code, 0, reason: cached.printed);
      return timing.line();
    }

    test('a body edit writes the recorded outputs', () async {
      final cache = AnalysisCache(maxBytes: 256 << 20);
      final Map<String, String> files = chain('s', 10);
      expect(await both('replay', files, cache), contains('replay=miss'));
      files['f4.dart'] = files['f4.dart']!.replaceFirst('+ 1;', '+ 2;');
      final String line = await both('replay', files, cache);
      expect(line, contains('replay=hit'));
      expect(line, contains('changed=1'));
      // The record follows the edit: the same edit again changes nothing.
      expect(await both('replay', files, cache), contains('changed=0'));
    });

    test('an API edit summarizes again', () async {
      final cache = AnalysisCache(maxBytes: 256 << 20);
      final Map<String, String> files = chain('a', 10);
      await both('api', files, cache);
      files['f4.dart'] = '${files['f4.dart']!}\nint added() => 1;\n';
      expect(await both('api', files, cache), contains('replay=miss'));
      // The record is now the edited API's.
      files['f4.dart'] = files['f4.dart']!.replaceFirst('+ 1;', '+ 3;');
      expect(await both('api', files, cache), contains('replay=hit'));
    });

    test('a language version comment summarizes again', () async {
      final cache = AnalysisCache(maxBytes: 256 << 20);
      final Map<String, String> files = chain('v', 3);
      await both('version', files, cache);
      files['f1.dart'] = '// @dart=2.19\n${files['f1.dart']!}';
      expect(await both('version', files, cache), contains('replay=miss'));
    });

    test('a request without input digests is not recorded', () async {
      final cache = AnalysisCache(maxBytes: 256 << 20);
      final ({List<String> args, Map<String, Uint8List> digests, String stage})
      r = stagedSummarize('nodigest', chain('n', 3));
      final timing = WorkerTiming('t');
      expect((await run(r.args, cache: cache, timing: timing)).code, 0);
      expect(timing.line(), isNot(contains('replay=')));
      expect(cache.summaryRecords.length, 0);
    });
  });

  test('a part edit is seen in its library across requests', () async {
    final cache = AnalysisCache(maxBytes: 256 << 20, sessionFiles: 0);
    final files = <String, String>{
      'lib.dart':
          "part 'part.dart';\n\nint _helper() => 1;\n\nint pub() => 2;\n",
      'part.dart': "part of 'lib.dart';\n\nint usePart() => _helper();\n",
    };
    expectSame(
      await run(analyzeArgs('parts', files), cache: cache),
      await run(analyzeArgs('parts', files)),
    );
    files['part.dart'] = "part of 'lib.dart';\n\nint usePart() => 3;\n";
    final _Run fresh = await run(analyzeArgs('parts', files));
    expect(fresh.printed, contains('unused_element'));
    expectSame(await run(analyzeArgs('parts', files), cache: cache), fresh);
    // Back: the library file's diagnostics of the first version again.
    files['part.dart'] = "part of 'lib.dart';\n\nint usePart() => _helper();\n";
    expectSame(
      await run(analyzeArgs('parts', files), cache: cache),
      await run(analyzeArgs('parts', files)),
    );
  });

  // Summary sessions are off on Windows (see _summarizeInSession).
  for (final fine in [false, true]) {
    group('summary sessions (fine-grained dependencies: $fine)', () {
      AnalysisCache sessionCache() => AnalysisCache(
        maxBytes: 256 << 20,
        sessionMinFiles: 1,
        fineDependencies: fine,
      );

      /// Runs [files] of [name] with [cache] and without, expects the two to
      /// agree (outputs included) and the stage directory to be left empty,
      /// and returns the cached run's timing line.
      Future<String> both(
        String name,
        Map<String, String> files,
        AnalysisCache cache, {
        int code = 0,
      }) async {
        final ({
          List<String> args,
          Map<String, Uint8List> digests,
          String stage,
        })
        r = stagedSummarize(name, files);
        final String dir = p.join(tmp.path, name);
        List<String?> outputs() => [
          for (final ext in ['sum', 'digest', 'unused'])
            if (File(p.join(dir, '$name.$ext')).existsSync())
              base64.encode(File(p.join(dir, '$name.$ext')).readAsBytesSync())
            else
              null,
        ];
        final timing = WorkerTiming('t');
        final _Run cached = await run(
          r.args,
          cache: cache,
          timing: timing,
          digests: r.digests,
        );
        expect(Directory(r.stage).listSync(), isEmpty);
        final List<String?> written = outputs();
        final _Run fresh = await run(r.args);
        expectSame(cached, fresh);
        expect(written, outputs());
        expect(cached.code, code, reason: cached.printed);
        return timing.line();
      }

      test('an API edit links again in the session', () async {
        final AnalysisCache cache = sessionCache();
        final Map<String, String> files = chain('s', 10);
        expect(await both('sess', files, cache), contains('session=new'));
        files['f4.dart'] = '${files['f4.dart']!}\nint added() => 1;\n';
        String line = await both('sess', files, cache);
        expect(line, contains('session=hit'));
        expect(line, contains('changed=1'));
        // An import of a new library, then its removal.
        files['f2.dart'] = "import 'f9.dart';\n${files['f2.dart']!}";
        line = await both('sess', files, cache);
        expect(line, contains('session=hit'));
        files['f2.dart'] = files['f2.dart']!.replaceFirst(
          "import 'f9.dart';\n",
          '',
        );
        expect(await both('sess', files, cache), contains('session=hit'));
        expect(cache.sessions!.length, 1);
        await cache.clear();
      });

      test('lists as used a summary its package stopped using', () async {
        final String depSum = p.join(tmp.path, 'sdep', 'sdep.sum');
        expect(
          (await run(summarizeArgs('sdep', {'a.dart': 'int a() => 1;\n'})))
              .code,
          0,
        );
        final AnalysisCache cache = sessionCache();
        final Map<String, String> files = chain('u', 3);
        files['f0.dart'] = "import 'package:sdep/a.dart';\nint uF0() => a();\n";
        ({List<String> args, Map<String, Uint8List> digests, String stage})
        request() =>
            stagedSummarize('user', files, summaries: {'sdep': depSum});
        final String unusedOut = p.join(tmp.path, 'user', 'user.unused');
        ({List<String> args, Map<String, Uint8List> digests, String stage}) r =
            request();
        expect((await run(r.args, cache: cache, digests: r.digests)).code, 0);
        expect(File(unusedOut).readAsStringSync(), isEmpty);

        // The import goes: a new collection lists the summary as unused, the
        // session as used, and the verifying worker takes that as the same.
        files['f0.dart'] = 'int uF0() => 1;\n';
        r = request();
        final timing = WorkerTiming('t');
        expect(
          (await run(
            r.args,
            cache: cache,
            digests: r.digests,
            timing: timing,
          )).code,
          0,
        );
        expect(timing.line(), contains('session=hit'));
        expect(File(unusedOut).readAsStringSync(), isEmpty);
        expect((await run(r.args)).code, 0);
        expect(File(unusedOut).readAsStringSync(), '$depSum\n');
        await cache.clear();

        final verifying = AnalysisCache(
          maxBytes: 256 << 20,
          sessionMinFiles: 1,
          verify: true,
          fineDependencies: fine,
        );
        files['f0.dart'] = "import 'package:sdep/a.dart';\nint uF0() => a();\n";
        r = request();
        expect(
          (await run(r.args, cache: verifying, digests: r.digests)).code,
          0,
        );
        files['f0.dart'] = 'int uF0() => 1;\n';
        r = request();
        final _Run checked = await run(
          r.args,
          cache: verifying,
          digests: r.digests,
        );
        expect(checked.code, 0, reason: checked.printed);
        await verifying.clear();
      });

      test('names no summary a link it kept read, and one none read', () async {
        for (final dep in ['kdep', 'odep']) {
          final List<String> args = summarizeArgs(dep, {
            'a.dart': 'class A {\n  int get v => 1;\n}\nA a() => A();\n',
          });
          expect((await run(args)).code, 0);
        }
        final Map<String, String> sums = {
          for (final dep in ['kdep', 'odep'])
            dep: p.join(tmp.path, dep, '$dep.sum'),
        };
        final AnalysisCache cache = sessionCache();
        // The type of f1.dart's variable takes kdep to infer, and its summary
        // does not name it.
        final files = <String, String>{
          'f0.dart': 'class F {}\n',
          'f1.dart':
              "import 'f0.dart';\nimport 'package:kdep/a.dart';\n"
              'F? f;\nfinal v = a().v;\n',
          'f2.dart': "import 'f1.dart';\nfinal w = v;\n",
        };
        final String unusedOut = p.join(tmp.path, 'keeper', 'keeper.unused');
        for (final edit in ['', 'int one() => 1;\n', 'int two() => 2;\n']) {
          files['f0.dart'] = 'class F {}\n$edit';
          final ({
            List<String> args,
            Map<String, Uint8List> digests,
            String stage,
          })
          r = stagedSummarize('keeper', files, summaries: sums);
          final timing = WorkerTiming('t');
          expect(
            (await run(
              r.args,
              cache: cache,
              digests: r.digests,
              timing: timing,
            )).code,
            0,
          );
          expect(File(unusedOut).readAsStringSync(), '${sums['odep']}\n');
          if (edit.isNotEmpty) {
            expect(timing.line(), contains('session=hit'));
            if (fine) expect(timing.line(), isNot(contains(' hits=0')));
          }
        }
        await cache.clear();
      });

      for (final seed in [1, 2]) {
        test(
          'writes after each edit what a new link does (seed $seed)',
          () async {
            final AnalysisCache cache = sessionCache();
            final random = Random(seed);
            final files = <String, String>{
              for (final MapEntry(:key, :value) in apiEditVariants.entries)
                key: value[0],
            };
            final name = 'edits$seed';
            await both(name, files, cache);
            final List<String> names = apiEditVariants.keys.toList();
            for (var step = 0; step < 25; step++) {
              final String file = names[random.nextInt(names.length)];
              final List<String> variants = apiEditVariants[file]!;
              files[file] = variants[random.nextInt(variants.length)];
              printOnFailure('step $step\n$file: ${files[file]}');
              await both(name, files, cache);
            }
            await cache.clear();
          },
        );
      }

      test('a directive that reads off the tree fails and drops it', () async {
        final AnalysisCache cache = sessionCache();
        final Map<String, String> files = chain('g', 4);
        await both('guard', files, cache);
        files['f1.dart'] = "import 'file:///etc/hosts';\n${files['f1.dart']!}";
        await both('guard', files, cache, code: 1);
        expect(cache.sessions!.length, 0);
        files['f1.dart'] = files['f1.dart']!.replaceFirst(
          "import 'file:///etc/hosts';\n",
          'int more() => 2;\n',
        );
        expect(await both('guard', files, cache), contains('session=new'));
        await cache.clear();
      });

      test('another input set opens a new one', () async {
        final AnalysisCache cache = sessionCache();
        final Map<String, String> files = chain('o', 4);
        await both('other', files, cache);
        files['extra.dart'] = 'int extra() => 1;\n';
        final String line = await both('other', files, cache);
        expect(line, contains('reopen='));
        expect(line, contains('session=new'));
        await cache.clear();
      });

      test('a package under the threshold keeps none', () async {
        final cache = AnalysisCache(maxBytes: 256 << 20);
        final String line = await both('small', chain('m', 4), cache);
        expect(line, isNot(contains('session=')));
        expect(cache.sessions!.length, 0);
      });
    }, testOn: '!windows');

    group('disk tier', () {
      test('keeps entries for a new store, and drops a corrupt one', () async {
        final String dir = p.join(tmp.path, 'disk-roundtrip');
        final first = AnalysisByteCache(
          maxBytes: 1 << 20,
          disk: DiskTier(dir, maxBytes: 1 << 20),
        );
        first.put('a/key', Uint8List.fromList([1, 2, 3]));
        await first.disk!.flush();
        final second = AnalysisByteCache(
          maxBytes: 1 << 20,
          disk: DiskTier(dir, maxBytes: 1 << 20),
        );
        expect(second.get('a/key'), [1, 2, 3]);
        expect(second.get('other'), isNull);

        final List<File> files = [
          for (final FileSystemEntity e in Directory(
            dir,
          ).listSync(recursive: true))
            if (e is File) e,
        ];
        expect(files, hasLength(1));
        final Uint8List bytes = files.single.readAsBytesSync();
        files.single.writeAsBytesSync([...bytes.sublist(0, 32), 9, 9, 9]);
        final third = AnalysisByteCache(
          maxBytes: 1 << 20,
          disk: DiskTier(dir, maxBytes: 1 << 20),
        );
        expect(third.get('a/key'), isNull);
        expect(files.single.existsSync(), isFalse);
      });

      test('trims the least recently written entries', () async {
        final String dir = p.join(tmp.path, 'disk-trim');
        final disk = DiskTier(dir, maxBytes: 1000);
        for (var i = 0; i < 10; i++) {
          disk.put('k$i', Uint8List(100));
        }
        await disk.flush();
        // Reopening trims to 80 % of the budget.
        DiskTier(dir, maxBytes: 1000);
        var total = 0;
        for (final FileSystemEntity e in Directory(
          dir,
        ).listSync(recursive: true)) {
          if (e is File) total += e.lengthSync();
        }
        expect(total, lessThanOrEqualTo(800));
      });

      test('takes its flags', () {
        final String dir = p.join(tmp.path, 'disk-flags');
        final args = ['--analysis-cache-dir=$dir', '--analysis-cache-dir-mb=8'];
        expect(takeAnalysisCacheFlags(args)!.store.disk!.maxBytes, 8 << 20);
        expect(args, isEmpty);
        expect(
          () => takeAnalysisCacheFlags(['--analysis-cache-dir=relative']),
          throwsFormatException,
        );
        expect(
          () => takeAnalysisCacheFlags([
            '--analysis-cache-dir=$dir',
            '--analysis-cache-dir-mb=0',
          ]),
          throwsFormatException,
        );
      });

      test('a new worker reads an earlier analysis from disk', () async {
        final String dir = p.join(tmp.path, 'disk-analysis');
        final List<String> args = analyzeArgs('ondisk', chain('d', 10));
        AnalysisCache worker() => AnalysisCache(
          maxBytes: 256 << 20,
          disk: DiskTier(dir, maxBytes: 64 << 20),
        );
        final _Run fresh = await run(args);
        final AnalysisCache first = worker();
        expectSame(await run(args, cache: first), fresh);
        await first.store.disk!.flush();
        final timing = WorkerTiming('t');
        expectSame(await run(args, cache: worker(), timing: timing), fresh);
        expect(timing.line(), contains('puts=0'));
      });
    });
  }
}
