// Fakes and summary-cache / tear-down test helpers for `analyzer_summary_test`.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:analyzer/dart/analysis/analysis_context.dart';
import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/file_system/physical_file_system.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'analyzer_summary.dart'
    show
        SummaryByteCache,
        SummaryCachingResourceProvider,
        decodeAnalyzerWorkRequestInputs,
        disposeContextCollection,
        disposedContextCollectionsCount,
        onContextCollectionDisposed,
        runSingleRequest;
import 'worker_test_encode.dart' show encodeWorkRequestForTest;

export 'worker_test_encode.dart' show encodeWorkRequestForTest;

/// A collection whose tear-down raises a trappable failure.
final class _ThrowingCollection implements AnalysisContextCollection {
  @override
  List<AnalysisContext> get contexts => const [];

  @override
  AnalysisContext contextFor(String path) =>
      throw UnsupportedError('contextFor is not used by tear-down tests');

  @override
  Future<void> dispose() async {
    throw const FormatException('simulated tear-down failure');
  }
}

/// A collection whose tear-down raises a programming error.
final class _ErroringCollection implements AnalysisContextCollection {
  @override
  List<AnalysisContext> get contexts => const [];

  @override
  AnalysisContext contextFor(String path) =>
      throw UnsupportedError('contextFor is not used by tear-down tests');

  @override
  Future<void> dispose() async {
    throw StateError('simulated programming error');
  }
}

/// Registers the `SummaryByteCache` unit test group.
void defineSummaryByteCacheTests(Directory Function() currentTmp) {
  group('SummaryByteCache', () {
    _defineMutationWithoutDigestTest(currentTmp);
    _defineBudgetAndEvictionTest(currentTmp);
  });
}

void _defineMutationWithoutDigestTest(Directory Function() currentTmp) {
  test('detects in-place .sum mutation with identical size and mtime when digest is absent', () {
    final sumFile = File(p.join(currentTmp().path, 'dep.sum'));
    final fixedTime = DateTime.fromMillisecondsSinceEpoch(1700000000000);

    sumFile.writeAsBytesSync([1, 2, 3, 4, 5, 6, 7, 8]);
    sumFile.setLastModifiedSync(fixedTime);

    final cache = SummaryByteCache();
    final provider = SummaryCachingResourceProvider(
      PhysicalResourceProvider.INSTANCE,
      cache,
    );

    // Request 1 with no digest in WorkRequest.inputs.
    cache.beginRequest(const {});
    expect(provider.getFile(sumFile.path).readAsBytesSync(), [
      1,
      2,
      3,
      4,
      5,
      6,
      7,
      8,
    ]);

    // Mutate `dep.sum` in-place to different bytes of the exact same length
    // and restore the exact same modification timestamp.
    sumFile.writeAsBytesSync([8, 7, 6, 5, 4, 3, 2, 1]);
    sumFile.setLastModifiedSync(fixedTime);
    expect(sumFile.statSync().size, 8);
    expect(sumFile.statSync().modified, fixedTime);

    // Request 2 with no digest in WorkRequest.inputs must NOT return stale bytes.
    cache.beginRequest(const {});
    expect(provider.getFile(sumFile.path).readAsBytesSync(), [
      8,
      7,
      6,
      5,
      4,
      3,
      2,
      1,
    ]);
  });
}

void _defineBudgetAndEvictionTest(Directory Function() currentTmp) {
  test('scales 256 MB total budget across worker instances, enforces strict byte bounds, and unpins WorkRequest buffers', () {
    final defaultCache = SummaryByteCache();
    expect(SummaryByteCache.defaultTotalBudgetBytes, 256 * 1024 * 1024);
    expect(SummaryByteCache.defaultWorkerInstances, 4);
    expect(defaultCache.maxCacheBytes, 64 * 1024 * 1024);

    final customScaled = SummaryByteCache(
      totalBudgetBytes: 256 * 1024 * 1024,
      workerInstances: 8,
    );
    expect(customScaled.maxCacheBytes, 32 * 1024 * 1024);

    final Uint8List rawReq = encodeWorkRequestForTest(
      arguments: ['summarize'],
      inputs: {
        'dep.sum': Uint8List.fromList([1, 2, 3, 4]),
      },
    );
    final bigFrame = Uint8List(64 * 1024)
      ..setRange(100, 100 + rawReq.length, rawReq);
    final slice = Uint8List.sublistView(bigFrame, 100, 100 + rawReq.length);
    expect(slice.buffer.lengthInBytes, 64 * 1024);

    final Map<String, Uint8List> dec = decodeAnalyzerWorkRequestInputs(slice);
    expect(
      dec['dep.sum']!.buffer.lengthInBytes,
      dec['dep.sum']!.lengthInBytes,
      reason: 'decoded digest must not pin the 64 KB WorkRequest buffer',
    );

    final boundedCache = SummaryByteCache(maxCacheBytes: 100);
    final provider = SummaryCachingResourceProvider(
      PhysicalResourceProvider.INSTANCE,
      boundedCache,
    );

    final String tmpPath = currentTmp().path;
    final s1 = File(p.join(tmpPath, 's1.sum'))
      ..writeAsBytesSync(List<int>.filled(40, 1));
    final s2 = File(p.join(tmpPath, 's2.sum'))
      ..writeAsBytesSync(List<int>.filled(40, 2));
    final s3 = File(p.join(tmpPath, 's3.sum'))
      ..writeAsBytesSync(List<int>.filled(40, 3));
    final oversized = File(p.join(tmpPath, 'oversized.sum'))
      ..writeAsBytesSync(List<int>.filled(120, 9));

    boundedCache.beginRequest({
      s1.path: Uint8List.fromList([1]),
      s2.path: Uint8List.fromList([2]),
      s3.path: Uint8List.fromList([3]),
      oversized.path: Uint8List.fromList([9]),
    });

    expect(provider.getFile(s1.path).readAsBytesSync().length, 40);
    expect(provider.getFile(s2.path).readAsBytesSync().length, 40);
    expect(boundedCache.totalBytes, 80);
    expect(boundedCache.entryCount, 2);

    expect(provider.getFile(oversized.path).readAsBytesSync().length, 120);
    expect(boundedCache.totalBytes, 80);
    expect(boundedCache.entryCount, 2);

    expect(provider.getFile(s1.path).readAsBytesSync().first, 1);
    expect(provider.getFile(s3.path).readAsBytesSync().first, 3);
    expect(boundedCache.totalBytes, 80);
    expect(boundedCache.entryCount, 2);
  });
}

/// Registers tear-down failure handling tests for `disposeContextCollection`.
void defineDisposeTearDownTests() {
  group('disposeContextCollection tear-down failures', () {
    test('still releases a collection whose dispose throws', () async {
      final int beforeCount = disposedContextCollectionsCount;
      final released = <AnalysisContextCollection>[];
      final void Function(AnalysisContextCollection)? prevHook =
          onContextCollectionDisposed;
      onContextCollectionDisposed = released.add;
      try {
        await disposeContextCollection(_ThrowingCollection());
        expect(disposedContextCollectionsCount, beforeCount + 1);
        expect(released, hasLength(1));
      } finally {
        onContextCollectionDisposed = prevHook;
      }
    });

    test('lets a programming error from dispose propagate', () {
      expect(disposeContextCollection(_ErroringCollection()), throwsStateError);
    });
  });
}

/// Registers the staged triple-quoted directive guard test on `analyze`.
void defineSummaryTripleQuotedImportGuardTest(Directory Function() currentTmp) {
  test('refuses a triple-quoted import before analyzing', () async {
    // A multi-line first line the guard keeps but the front end drops
    // would read an undeclared host file through the analyzer's working
    // directory. The staged check refuses it before any SDK or summary is
    // read, so this needs no summaries.
    final String tmpPath = currentTmp().path;
    final stageAnalyze = Directory(p.join(tmpPath, 'tq.analyze'))
      ..createSync(recursive: true);
    final stagedMain =
        File(p.join(stageAnalyze.path, 'src', 'pkg', 'main.dart'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(
            "import '''   \n/secret/s.dart''';\n"
            'void main() => print(hostSecret);\n',
          );
    File(p.join(stageAnalyze.path, 'src', 'pkg', 'ok.dart'))
        .writeAsStringSync('const ok = 1;\n');
    final stamp = File(p.join(tmpPath, 'tq.analyzed'));
    final outSink = StringBuffer();
    final errSink = StringBuffer();
    expect(
      await runSingleRequest(
        [
          'analyze',
          '--project',
          stageAnalyze.path,
          '--source',
          stagedMain.path,
          '--stamp',
          stamp.path,
        ],
        outSink: outSink,
        errSink: errSink,
        resourceProvider: PhysicalResourceProvider.INSTANCE,
      ),
      1,
      reason: '${outSink.toString()}\n${errSink.toString()}',
    );
    expect(stamp.existsSync(), isFalse);
    expect(
      errSink.toString(),
      contains("import '   \n/secret/s.dart' is not a declared input"),
    );
  });
}

/// What one `summarize` request wrote: the `.sum` bytes and each library's digest.
typedef _Summarized = ({
  Uint8List sum,
  Map<String, String> digests,
  // The `--summary` arguments the request's unused-inputs list names.
  List<String> unused,
});

/// Summarizes package [name] with the library [files] (path below `lib/` to
/// text) against the summaries [deps], and returns its `.sum` bytes and its
/// digests by library URI. [dir] is a fresh directory for this request.
Future<_Summarized> _summarizeWithDigests(
  Directory dir,
  String name,
  Map<String, String> files, {
  required File sdkSummary,
  List<File> deps = const [],
  List<String> depPackages = const [],
}) async {
  final Directory sdkDir = File(Platform.resolvedExecutable).parent.parent;
  final srcs = <File>[];
  final uris = <String>[];
  for (final MapEntry(key: String rel, value: String text) in files.entries) {
    srcs.add(
      File(p.join(dir.path, 'lib', rel))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(text),
    );
    uris.add('package:$name/$rel');
  }
  final config = File(p.join(dir.path, 'package_config.json'))
    ..writeAsStringSync(
      jsonEncode({
        'configVersion': 2,
        'packages': [
          for (final (n, root) in [
            (name, dir.path),
            for (final d in depPackages) (d, p.join(dir.parent.path, d)),
          ])
            {
              'name': n,
              'rootUri': p.toUri(root).toString(),
              'packageUri': 'lib/',
              'languageVersion': '3.0',
            },
        ],
      }),
    );
  final sum = File(p.join(dir.path, '$name.sum'));
  final digest = File(p.join(dir.path, '$name.summary.digest'));
  final unusedFile = File(p.join(dir.path, '$name.summary.unused_inputs'));
  final errSink = StringBuffer();
  final int code = await runSingleRequest(
    [
      'summarize',
      '--sdk',
      sdkDir.path,
      '--sdk-summary',
      sdkSummary.path,
      '--packages',
      config.path,
      for (final f in srcs) ...['--source', f.path],
      for (final u in uris) ...['--uri', u],
      for (final d in deps) ...['--summary', d.path],
      '--out',
      sum.path,
      '--digest-out',
      digest.path,
      '--unused-inputs-out',
      unusedFile.path,
    ],
    outSink: StringBuffer(),
    errSink: errSink,
    resourceProvider: PhysicalResourceProvider.INSTANCE,
  );
  expect(code, 0, reason: errSink.toString());
  return (
    sum: sum.readAsBytesSync(),
    digests: {
      for (final line in digest.readAsLinesSync())
        line.split('\t')[0]: line.split('\t')[1],
    },
    unused: unusedFile.readAsLinesSync(),
  );
}

/// Registers the per-library digest tests of `summarize --digest-out`.
void defineSummaryDigestTests(Directory Function() currentTmp) {
  group('summarize --digest-out', () {
    late File sdkSummary;

    setUp(() async {
      final Directory sdkDir = File(Platform.resolvedExecutable).parent.parent;
      sdkSummary = File(p.join(currentTmp().path, 'sdk.sum'));
      final errSink = StringBuffer();
      expect(
        await runSingleRequest(
          ['sdk', '--sdk', sdkDir.path, '--out', sdkSummary.path],
          outSink: StringBuffer(),
          errSink: errSink,
          resourceProvider: PhysicalResourceProvider.INSTANCE,
        ),
        0,
        reason: errSink.toString(),
      );
    });

    Future<_Summarized> run(String dirName, Map<String, String> files) =>
        _summarizeWithDigests(
          Directory(p.join(currentTmp().path, dirName))..createSync(),
          'dg',
          files,
          sdkSummary: sdkSummary,
        );

    const base = {
      'a.dart': 'int a() => 1;\n',
      'b.dart': "import 'a.dart';\nint b() => a() + 1;\n",
    };

    test('writes one sorted line per library', () async {
      final _Summarized r = await run('one', base);
      expect(
        <String>[...r.digests.keys],
        ['package:dg/a.dart', 'package:dg/b.dart'],
      );
      for (final String v in r.digests.values) {
        expect(v, matches(RegExp(r'^[0-9a-f]{64}$')));
      }
    });

    test('is stable across runs and under a body edit', () async {
      final _Summarized first = await run('first', base);
      final _Summarized again = await run('again', base);
      expect(again.digests, first.digests);
      expect(again.sum, first.sum);
      final _Summarized edited = await run('edited', {
        ...base,
        'a.dart': 'int a() => 12345 + 6;\n',
      });
      expect(edited.digests, first.digests);
      expect(edited.sum, first.sum);
    });

    test(
      'changes for the library whose API changed, and only for it',
      () async {
        final _Summarized first = await run('api_first', base);
        final _Summarized edited = await run('api_edited', {
          ...base,
          'a.dart': 'int a() => 1;\nint extra() => 2;\n',
        });
        expect(
          edited.digests['package:dg/a.dart'],
          isNot(first.digests['package:dg/a.dart']),
        );
        expect(
          edited.digests['package:dg/b.dart'],
          first.digests['package:dg/b.dart'],
        );
      },
    );

    test(
      'a dependent package digest follows its own API, not a dep body',
      () async {
        final root = Directory(p.join(currentTmp().path, 'two'))..createSync();
        Future<_Summarized> pair(String depSrc, String tag) async {
          final _Summarized dep = await _summarizeWithDigests(
            Directory(p.join(root.path, 'dep'))..createSync(recursive: true),
            'dep',
            {'dep.dart': depSrc},
            sdkSummary: sdkSummary,
          );
          expect(dep.digests, isNotEmpty, reason: tag);
          return await _summarizeWithDigests(
            Directory(p.join(root.path, 'app'))..createSync(recursive: true),
            'app',
            {'app.dart': "import 'package:dep/dep.dart';\nint f() => d();\n"},
            sdkSummary: sdkSummary,
            deps: [File(p.join(root.path, 'dep', 'dep.sum'))],
            depPackages: ['dep'],
          );
        }

        final _Summarized first = await pair('int d() => 1;\n', 'first');
        final _Summarized bodyEdit = await pair('int d() => 99;\n', 'body');
        expect(bodyEdit.digests, first.digests);
        expect(bodyEdit.sum, first.sum);
        final _Summarized apiEdit = await pair(
          'int d() => 1;\nint more() => 2;\n',
          'api',
        );
        // The dependent's own summary does not carry the dependency's new name,
        // which is why a cut-off on these digests can stop an API edit.
        expect(apiEdit.digests, first.digests);
        expect(apiEdit.sum, first.sum);
      },
    );
  });
}

/// Registers the tests of `summarize --unused-inputs-out`: a dependency summary
/// the package did not resolve against is listed as unused, one it did is not,
/// and an edit of a listed summary leaves the package's own summary alone.
void defineSummaryUnusedInputsTests(Directory Function() currentTmp) {
  group('summarize --unused-inputs-out', () {
    late File sdkSummary;
    late Directory root;
    var n = 0;

    setUp(() async {
      final Directory sdkDir = File(Platform.resolvedExecutable).parent.parent;
      root = Directory(p.join(currentTmp().path, 'unused${n++}'))..createSync();
      sdkSummary = File(p.join(root.path, 'sdk.sum'));
      final errSink = StringBuffer();
      expect(
        await runSingleRequest(
          ['sdk', '--sdk', sdkDir.path, '--out', sdkSummary.path],
          outSink: StringBuffer(),
          errSink: errSink,
          resourceProvider: PhysicalResourceProvider.INSTANCE,
        ),
        0,
        reason: errSink.toString(),
      );
    });

    /// Summarizes package [name] (`lib/<name>.dart` is [text]) against the
    /// summaries of [deps] (package name to source), written in order.
    Future<_Summarized> summarize(
      String name,
      String text,
      Map<String, String> deps, {
      String tag = '',
    }) async {
      final sums = <File>[];
      for (final MapEntry(key: String d, value: String src) in deps.entries) {
        await _summarizeWithDigests(
          Directory(p.join(root.path, tag, d))..createSync(recursive: true),
          d,
          {'$d.dart': src},
          sdkSummary: sdkSummary,
          deps: [
            for (final String other in deps.keys)
              if (other == 'base' && d == 'mid')
                File(p.join(root.path, tag, other, '$other.sum')),
          ],
          depPackages: [
            for (final String other in deps.keys)
              if (other == 'base' && d == 'mid') other,
          ],
        );
        sums.add(File(p.join(root.path, tag, d, '$d.sum')));
      }
      return await _summarizeWithDigests(
        Directory(p.join(root.path, tag, name))..createSync(recursive: true),
        name,
        {'$name.dart': text},
        sdkSummary: sdkSummary,
        deps: sums,
        depPackages: deps.keys.toList(),
      );
    }

    List<String> names(_Summarized r) => [
      for (final String line in r.unused) p.basename(line),
    ];

    const used = {'used': 'int u() => 1;\n'};
    const other = {'other': 'int o() => 1;\n'};
    const app = "import 'package:used/used.dart';\nfinal x = u();\n";

    test('lists a dependency summary no import resolves to', () async {
      final _Summarized r = await summarize('app', app, {...used, ...other});
      expect(names(r), ['other.sum']);
    });

    test('keeps a dependency summary the package imports', () async {
      final _Summarized r = await summarize('app', app, used);
      expect(r.unused, isEmpty);
    });

    test(
      'an API edit of a listed summary leaves the summary unchanged',
      () async {
        final _Summarized before = await summarize('app', app, {
          ...used,
          ...other,
        }, tag: 'before');
        final _Summarized after = await summarize('app', app, {
          ...used,
          'other': 'int o() => 1;\nclass Added {}\nint o2(Added a) => 2;\n',
        }, tag: 'after');
        expect(names(before), ['other.sum']);
        expect(after.sum, before.sum);
        expect(after.digests, before.digests);
      },
    );

    test('an API edit of a used summary changes the summary', () async {
      final _Summarized before = await summarize('app', app, {
        ...used,
        ...other,
      }, tag: 'before');
      final _Summarized after = await summarize('app', app, {
        'used': "String u() => '';\n",
        ...other,
      }, tag: 'after');
      expect(names(after), ['other.sum']);
      expect(after.sum, isNot(before.sum));
    });

    test('a library reached only through a dependency stays used', () async {
      // `App` extends `Mid`, which extends `Base`, and `App.f` takes its
      // return type from `Base.f`: a change of base's summary changes app's.
      const mid =
          "import 'package:base/base.dart';\nclass Mid extends Base {}\n";
      const appText =
          "import 'package:mid/mid.dart';\nclass App extends Mid {\n  f() => throw 0;\n}\n";
      Future<_Summarized> run(String baseSrc, String tag) =>
          summarize('app', appText, {'base': baseSrc, 'mid': mid}, tag: tag);
      final List<_Summarized> both = [
        await run('class Base { int f() => 1; }\n', 'a'),
        await run("class Base { String f() => ''; }\n", 'b'),
      ];
      final _Summarized before = both[0];
      final _Summarized after = both[1];
      expect(after.sum, isNot(before.sum));
      expect(names(before), isNot(contains('base.sum')));
      expect(names(after), isNot(contains('base.sum')));
    });

    test('an unresolved import leaves every summary used', () async {
      final _Summarized r = await summarize(
        'app',
        "import 'package:used/missing.dart';\n",
        {...used, ...other},
      );
      expect(r.unused, isEmpty);
    });
  });
}
