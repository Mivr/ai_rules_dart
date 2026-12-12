// The `analyzer_summary` worker's analyze sessions (`analysis_cache.dart`): a
// request a session answers prints, exits and writes exactly what one without
// it does, and a change the session cannot follow opens a new one.
//
// It sets a hook of the analyzer meant for tests, which the analyzer knows by
// their directory.
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:analyzer/file_system/physical_file_system.dart';
import 'package:analyzer/src/binary/binary_reader.dart' show BinaryReader;
import 'package:analyzer/src/binary/binary_writer.dart' show BinaryWriter;
import 'package:analyzer/src/dart/analysis/driver.dart'
    show AnalysisDriver, testFineAfterLibraryAnalyzerHook;
import 'package:analyzer/src/dart/element/element.dart' show LibraryImportImpl;
import 'package:analyzer/src/fine/library_manifest.dart' show LibraryManifest;
import 'package:analyzer/src/fine/manifest_id.dart'
    show ManifestIdTableBuilder, ManifestItemId;
import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'analysis_cache.dart';
import 'analyzer_summary.dart';
import 'api_edit_variants.dart';
import 'bundle_manifests.dart';
import 'lib/worker_timing.dart';

final Directory _sdkDir = File(Platform.resolvedExecutable).parent.parent;

/// One request's result.
typedef _Run = ({int code, String printed, Uint8List? stamp, String timing});

/// A request after edits of some libraries of its dependency and [files].
typedef _Ask = Future<_Run> Function({
  String? libP,
  String? libQ,
  String? libX,
  Map<String, String> files,
});

void main() {
  late Directory tmp;
  late File sdkSummary;

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('analysis_session_test').absolute;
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

  _Target target(String name) =>
      _Target(name, p.join(tmp.path, name), sdkSummary.path);

  /// Runs [t]'s request, with [cache] when given.
  Future<_Run> run(_Target t, {AnalysisCache? cache}) async {
    final ({List<String> args, Map<String, Uint8List> digests}) r = t.write();
    if (File(t.stamp).existsSync()) File(t.stamp).deleteSync();
    final printed = StringBuffer();
    final timing = WorkerTiming('t');
    final int code = await runCachedRequest(
      r.args,
      outSink: printed,
      errSink: printed,
      resourceProvider: PhysicalResourceProvider.INSTANCE,
      analysisCache: cache,
      inputDigests: r.digests,
      timing: timing,
    );
    return (
      code: code,
      printed: printed.toString(),
      stamp: File(t.stamp).existsSync()
          ? File(t.stamp).readAsBytesSync()
          : null,
      timing: timing.line(),
    );
  }

  /// Runs [t] with [cache] and without, and expects the two to agree.
  Future<_Run> runBoth(_Target t, AnalysisCache cache) async {
    final _Run cached = await run(t, cache: cache);
    // Nothing is left in the action's output directory.
    expect(Directory(t.project).existsSync(), isFalse);
    final _Run fresh = await run(t);
    expect(cached.code, fresh.code, reason: cached.printed);
    expect(cached.printed, fresh.printed);
    expect(cached.stamp, fresh.stamp);
    return cached;
  }

  /// A package of [n] libraries in a chain, each calling the one before.
  Map<String, String> chain(String prefix, int n, {String body = '1'}) => {
    for (var i = 0; i < n; i++)
      'f$i.dart': [
        if (i > 0) "import 'f${i - 1}.dart';",
        'int ${prefix}F$i() => ${i > 0 ? '${prefix}F${i - 1}() + ' : ''}$body;',
      ].join('\n'),
  };

  /// Writes [libraries], by file name, as package `dep`'s in [dep], and
  /// summarizes them to `dep.sum` and `dep.digest` there.
  Future<void> summarizeLibraries(
    Directory dep,
    Map<String, String> libraries,
  ) async {
    for (final MapEntry(:key, :value) in libraries.entries) {
      File(p.join(dep.path, 'lib', key))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(value);
    }
    File(p.join(dep.path, 'package_config.json')).writeAsStringSync(
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'dep',
            'rootUri': p.toUri(dep.path).toString(),
            'packageUri': 'lib/',
            'languageVersion': '3.3',
          },
        ],
      }),
    );
    final out = StringBuffer();
    final int code = await runSingleRequest(
      [
        'summarize',
        '--sdk',
        _sdkDir.path,
        '--sdk-summary',
        sdkSummary.path,
        '--packages',
        p.join(dep.path, 'package_config.json'),
        for (final String name in libraries.keys) ...[
          '--source',
          p.join(dep.path, 'lib', name),
          '--uri',
          'package:dep/$name',
        ],
        '--out',
        p.join(dep.path, 'dep.sum'),
        '--digest-out',
        p.join(dep.path, 'dep.digest'),
      ],
      outSink: out,
      errSink: out,
      resourceProvider: PhysicalResourceProvider.INSTANCE,
    );
    expect(code, 0, reason: '$out');
  }

  /// Writes [text] as package `dep`'s library in [dep], and [extra], if
  /// any, as a second, and summarizes them to `dep.sum` there.
  Future<void> summarizeDep(Directory dep, String text, {String? extra}) async {
    File(p.join(dep.path, 'lib', 'd.dart'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(text);
    if (extra != null) {
      File(p.join(dep.path, 'lib', 'e.dart')).writeAsStringSync(extra);
    }
    File(p.join(dep.path, 'package_config.json')).writeAsStringSync(
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'dep',
            'rootUri': p.toUri(dep.path).toString(),
            'packageUri': 'lib/',
            'languageVersion': '3.0',
          },
        ],
      }),
    );
    final out = StringBuffer();
    final int code = await runSingleRequest(
      [
        'summarize',
        '--sdk',
        _sdkDir.path,
        '--sdk-summary',
        sdkSummary.path,
        '--packages',
        p.join(dep.path, 'package_config.json'),
        '--source',
        p.join(dep.path, 'lib', 'd.dart'),
        '--uri',
        'package:dep/d.dart',
        if (extra != null) ...[
          '--source',
          p.join(dep.path, 'lib', 'e.dart'),
          '--uri',
          'package:dep/e.dart',
        ],
        '--out',
        p.join(dep.path, 'dep.sum'),
      ],
      outSink: out,
      errSink: out,
      resourceProvider: PhysicalResourceProvider.INSTANCE,
    );
    expect(code, 0, reason: '$out');
  }

  AnalysisCache newCache() =>
      AnalysisCache(maxBytes: 256 << 20, sessionMinFiles: 1);

  test('absoluteInputPath is p.normalize(p.absolute(path))', () {
    for (final path in [
      'a',
      'a/b.dart',
      'bazel-out/k8-fastbuild/bin/x.sum',
      '/abs/x.dart',
      '/',
      '//x',
      'a//b',
      'a/./b',
      './a',
      '../a',
      'a/../b',
      'a/',
      'a/.',
      'a/..',
      '.',
      '..',
      '/a/../b',
      '/a/',
      '.hidden/x',
      'a/.b/c',
      'a/..b',
      'a...',
    ]) {
      for (final cwd in ['/', '/work/root']) {
        // The platform's style: off posix it takes the slow path.
        final ctx = p.Context(current: cwd);
        expect(
          absoluteInputPath(path, cwd),
          ctx.normalize(ctx.absolute(path)),
          reason: '$path in $cwd',
        );
      }
    }
  });

  test('a session answers a body edit, re-resolving only that file', () async {
    final AnalysisCache cache = newCache();
    addTearDown(cache.clear);
    final _Target t = target('body')..files.addAll(chain('b', 20));
    final _Run first = await runBoth(t, cache);
    expect(first.code, 0, reason: first.printed);
    expect(first.timing, contains('session=new'));

    t.files['f3.dart'] = t.files['f3.dart']!.replaceFirst('+ 1;', '+ 2;');
    final _Run second = await runBoth(t, cache);
    expect(second.timing, contains('session=hit'));
    expect(second.timing, contains('changed=1'));
    expect(second.timing, contains('puts=1'));

    // Nothing changed: nothing is resolved again.
    final _Run third = await runBoth(t, cache);
    expect(third.timing, contains('session=hit'));
    expect(third.timing, contains('changed=0'));
    expect(third.timing, contains('puts=0'));
  });

  test('a session reports a new error and its fix', () async {
    final AnalysisCache cache = newCache();
    addTearDown(cache.clear);
    final _Target t = target('error')..files.addAll(chain('e', 5));
    expect((await runBoth(t, cache)).code, 0);

    final String clean = t.files['f2.dart']!;
    t.files['f2.dart'] = '$clean\nint broken() => "text";\n';
    final _Run broken = await runBoth(t, cache);
    expect(broken.code, isNot(0));
    expect(broken.printed, contains('return_of_invalid_type'));
    expect(broken.timing, contains('session=hit'));

    // An API edit elsewhere: the error stays.
    t.files['f4.dart'] = '${t.files['f4.dart']!}\nint more() => 1;\n';
    expect((await runBoth(t, cache)).code, isNot(0));

    t.files['f2.dart'] = clean;
    final _Run fixed = await runBoth(t, cache);
    expect(fixed.code, 0, reason: fixed.printed);
    expect(fixed.timing, contains('session=hit'));
  });

  test('with fine-grained dependencies, a session answers API edits as an '
      'uncached run does', () async {
    final cache = AnalysisCache(
      maxBytes: 256 << 20,
      sessionMinFiles: 1,
      fineDependencies: true,
    );
    addTearDown(cache.clear);
    final _Target t = target('fine')
      ..files.addAll(chain('d', 6))
      ..files['f6.dart'] =
          "import 'f0.dart';\nimport 'f1.dart';\n"
          'int dF6() => dF1() + dF0();\n';
    expect((await runBoth(t, cache)).code, 0);
    final String first = t.files['f0.dart']!;

    // An added declaration no other library uses.
    t.files['f0.dart'] = '$first\nint unused() => 1;\n';
    final _Run added = await runBoth(t, cache);
    expect(added.code, 0, reason: added.printed);
    expect(added.timing, contains('session=hit'));

    // A changed return type the others use.
    t.files['f0.dart'] = first.replaceFirst(
      'int dF0()',
      "String dF0() => '1';\nint dG0()",
    );
    final _Run retyped = await runBoth(t, cache);
    expect(retyped.code, isNot(0));
    expect(retyped.printed, contains('f1.dart'));

    // A renamed declaration the others use.
    t.files['f0.dart'] = first.replaceFirst('dF0()', 'dH0()');
    final _Run renamed = await runBoth(t, cache);
    expect(renamed.code, isNot(0));
    expect(renamed.printed, contains('f6.dart'));

    // An added declaration that makes another library's import ambiguous.
    t.files['f0.dart'] = '$first\nint dF1() => 0;\n';
    final _Run ambiguous = await runBoth(t, cache);
    expect(ambiguous.code, isNot(0));
    expect(ambiguous.printed, contains('ambiguous_import'));

    t.files['f0.dart'] = first;
    final _Run back = await runBoth(t, cache);
    expect(back.code, 0, reason: back.printed);
    expect(back.timing, contains('session=hit'));
  });

  test("with fine-grained dependencies, a session answers a dependency's "
      'API edits as an uncached run does, and keeps what they did not '
      'reach', () async {
    final cache = AnalysisCache(
      maxBytes: 256 << 20,
      sessionMinFiles: 1,
      fineDependencies: true,
    );
    addTearDown(cache.clear);
    final dep = Directory(p.join(tmp.path, 'fdep'))
      ..createSync(recursive: true);
    const first =
        'int answer() => 42;\n'
        'class Box {\n  int get v => 1;\n}\n';
    await summarizeDep(dep, first);
    final _Target t = target('fuser')
      ..files.addAll(chain('n', 12))
      ..files['u0.dart'] =
          "import 'package:dep/d.dart';\nint uAnswer() => answer();\n"
      ..files['u1.dart'] =
          "import 'package:dep/d.dart';\nint uBox() => Box().v;\n"
      ..files['own.dart'] = 'int other() => 0;\n'
      ..files['u2.dart'] =
          "import 'package:dep/d.dart';\nimport 'own.dart';\n"
          'int uOther() => other() + answer();\n'
      ..summaries.add(p.join(dep.path, 'dep.sum'));
    expect((await runBoth(t, cache)).code, 0);

    // An added declaration no library uses: no library is linked or
    // analyzed again, those that import the dependency included.
    await summarizeDep(dep, '${first}int unused() => 1;\n');
    final _Run added = await runBoth(t, cache);
    expect(added.code, 0, reason: added.printed);
    expect(added.timing, contains('session=swapped'));
    expect(_count(added.timing, 'misses'), 0, reason: added.timing);

    // A changed return type a library uses.
    await summarizeDep(
      dep,
      first.replaceFirst('int answer() => 42', "String answer() => '42'"),
    );
    final _Run retyped = await runBoth(t, cache);
    expect(retyped.code, isNot(0));
    expect(retyped.printed, contains('u0.dart'));

    // A renamed member a library uses.
    await summarizeDep(dep, first.replaceFirst('get v', 'get w'));
    final _Run renamed = await runBoth(t, cache);
    expect(renamed.code, isNot(0));
    expect(renamed.printed, contains('u1.dart'));

    // An added declaration that makes a library's imports ambiguous.
    await summarizeDep(dep, '${first}int other() => 1;\n');
    final _Run ambiguous = await runBoth(t, cache);
    expect(ambiguous.code, isNot(0));
    expect(ambiguous.printed, contains('ambiguous_import'));

    await summarizeDep(dep, first);
    final _Run back = await runBoth(t, cache);
    expect(back.code, 0, reason: back.printed);
  });

  for (final seed in [1, 2, 3]) {
    test('after a dependency edit, the manifests built again and those kept '
        'are the ones building all gives (seed $seed)', () async {
      final cache = AnalysisCache(
        maxBytes: 256 << 20,
        sessionMinFiles: 1,
        fineDependencies: true,
      );
      addTearDown(cache.clear);
      final dep = Directory(p.join(tmp.path, 'mdep$seed'))
        ..createSync(recursive: true);
      final Map<String, String> now = {
        for (final MapEntry(:key, :value) in apiEditVariants.entries)
          key: value[0],
        // Libraries no edit reaches, so that few of all are.
        for (var i = 0; i < 24; i++) 'z$i.dart': 'class Z$i {}\n',
      };
      await summarizeLibraries(dep, now);
      final _Target t = target('muser$seed')
        ..files['u.dart'] = _variantsUser
        ..summaries.add(p.join(dep.path, 'dep.sum'))
        ..digests.add(p.join(dep.path, 'dep.digest'));

      Map<Uri, Uint8List>? before;
      var digestBefore = '';
      var partial = 0;
      var full = 0;
      beforeSwapCheckForTesting = (AnalysisDriver driver) {
        final BundleManifests? manifests = bundleManifestsOf[driver];
        if (manifests == null) return;
        final Map<Uri, Uint8List> after = manifests.bytesForTesting;
        final String digest = File(t.digests.single).readAsStringSync();
        if (before case final Map<Uri, Uint8List> from?) {
          if (digest == digestBefore) {
            expect(after, from);
            return;
          }
          final int built = manifests.lastBuilt;
          built < apiEditVariants.length + 24 ? partial++ : full++;
          _expectSameManifests(
            from,
            after,
            manifests.buildAllForTesting(
              driver.libraryContext.elementFactory,
              from,
            ),
          );
        }
        before = after;
        digestBefore = digest;
      };
      addTearDown(() => beforeSwapCheckForTesting = null);
      await runBoth(t, cache);

      final random = Random(seed);
      final List<String> names = apiEditVariants.keys.toList();
      for (var step = 0; step < 30; step++) {
        final edits = <String>[];
        for (var n = random.nextInt(4) == 0 ? 2 : 1; n > 0; n--) {
          final String name = names[random.nextInt(names.length)];
          final List<String> variants = apiEditVariants[name]!;
          now[name] = variants[random.nextInt(variants.length)];
          edits.add('$name: ${now[name]}');
        }
        await summarizeLibraries(dep, now);
        printOnFailure('step $step\n${edits.join('\n')}');
        await runBoth(t, cache);
      }
      expect(partial, greaterThan(5));
      expect(full, greaterThan(0));
    });
  }

  for (final fine in [false, true]) {
    for (final seed in [1, 2]) {
      test('after edits of a dependency and of the sources, a session finds '
          'what an uncached run does (fine-grained dependencies: $fine, '
          'seed $seed)', () async {
        final cache = AnalysisCache(
          maxBytes: 256 << 20,
          sessionMinFiles: 1,
          fineDependencies: fine,
        );
        addTearDown(cache.clear);
        final dep = Directory(p.join(tmp.path, 'sdep$fine$seed'))
          ..createSync(recursive: true);
        final Map<String, String> now = {
          for (final MapEntry(:key, :value) in apiEditVariants.entries)
            key: value[0],
          for (var i = 0; i < 24; i++) 'z$i.dart': 'class Z$i {}\n',
        };
        await summarizeLibraries(dep, now);
        final _Target t = target('suser$fine$seed')
          ..files.addAll({
            for (final MapEntry(:key, :value) in userEditVariants.entries)
              key: value[0],
            for (var i = 0; i < 12; i++)
              'z$i.dart': "import 'package:dep/z$i.dart';\nZ$i z = Z$i();\n",
          })
          ..summaries.add(p.join(dep.path, 'dep.sum'))
          ..digests.add(p.join(dep.path, 'dep.digest'));
        await runBoth(t, cache);

        final random = Random(seed);
        String edit(
          Map<String, List<String>> variants,
          Map<String, String> of,
        ) {
          final String name = variants.keys.elementAt(
            random.nextInt(variants.length),
          );
          final List<String> texts = variants[name]!;
          of[name] = texts[random.nextInt(texts.length)];
          return '$name: ${of[name]}';
        }

        var few = 0;
        for (var step = 0; step < 30; step++) {
          final edits = <String>[];
          final int kind = random.nextInt(5);
          if (kind < 3) {
            edits.add(edit(apiEditVariants, now));
            await summarizeLibraries(dep, now);
          }
          if (kind > 1) edits.add(edit(userEditVariants, t.files));
          if (kind == 4) edits.add(edit(userEditVariants, t.files));
          printOnFailure('step $step\n${edits.join('\n')}');
          final _Run r = await runBoth(t, cache);
          if (RegExp(r'\bloaded=(\d+)').firstMatch(r.timing)
              case final RegExpMatch loaded?
              when int.parse(loaded.group(1)!) < t.files.length ~/ 2) {
            few++;
          }
        }
        expect(few, fine ? greaterThan(10) : 0);
      });
    }
  }

  for (final fine in [false, true]) {
    test("the class hierarchy kept by library answers as the analyzer's "
        '(fine-grained dependencies: $fine)', () async {
      final cache = AnalysisCache(
        maxBytes: 256 << 20,
        sessionMinFiles: 1,
        fineDependencies: fine,
      );
      addTearDown(cache.clear);
      addTearDown(() => classHierarchyByLibrary = true);
      final _Target t = target('hierarchy$fine')
        ..options = ''
        ..files['i.dart'] =
            'abstract class I<T> {}\n'
            'abstract class J implements I<String> {}\n'
            'mixin M on I<int> {}\n'
        ..files['a.dart'] =
            "import 'i.dart';\nabstract class A implements I<int> {}\n"
        ..files['b.dart'] =
            "import 'a.dart';\nimport 'i.dart';\n"
            'abstract class B extends A implements J {}\n'
        ..files['c.dart'] =
            "import 'a.dart';\nimport 'i.dart';\n"
            'abstract class C extends A with M {}\n'
            'abstract class D extends C implements J {}\n';
      Future<_Run> compare() async {
        classHierarchyByLibrary = true;
        final _Run indexed = await run(t, cache: cache);
        classHierarchyByLibrary = false;
        final _Run analyzers = await run(t);
        classHierarchyByLibrary = true;
        expect(indexed.code, analyzers.code, reason: indexed.printed);
        expect(indexed.printed, analyzers.printed);
        expect(indexed.stamp, analyzers.stamp);
        return indexed;
      }

      final _Run conflicting = await compare();
      expect(conflicting.printed, contains('conflicting_generic_interfaces'));

      // Supertypes change in the library the others extend: the session
      // forgets its classes' hierarchies and computes them again.
      t.files['i.dart'] = t.files['i.dart']!.replaceFirst(
        'J implements I<String>',
        'J implements I<int>',
      );
      final _Run consistent = await compare();
      expect(consistent.code, 0, reason: consistent.printed);
      expect(consistent.timing, contains('session=hit'));

      t.files['a.dart'] = t.files['a.dart']!.replaceFirst('I<int>', 'I<num>');
      final _Run moved = await compare();
      expect(moved.code, isNot(0));
      expect(moved.timing, contains('session=hit'));

      t.files['a.dart'] = t.files['a.dart']!.replaceFirst('I<num>', 'I<int>');
      expect((await compare()).code, 0);
    });
  }

  test('a session reuses the findings of libraries an edit did not reach, '
      'and only those', () async {
    final AnalysisCache cache = newCache();
    addTearDown(cache.clear);
    final _Target t = target('reuse')..files.addAll(chain('r', 6));
    expect((await runBoth(t, cache)).code, 0);

    // A body edit of the last library: the others are reused.
    t.files['f5.dart'] = t.files['f5.dart']!.replaceFirst('+ 1;', '+ 2;');
    final _Run body = await runBoth(t, cache);
    expect(body.timing, contains('reused=5'));

    // An API edit of the first breaks the second, which is asked again.
    final String first = t.files['f0.dart']!;
    t.files['f0.dart'] = first.replaceFirst('rF0()', 'rG0()');
    final _Run broken = await runBoth(t, cache);
    expect(broken.code, isNot(0));
    expect(broken.printed, contains('f1.dart'));

    // A body edit of the first, the second still broken.
    t.files['f0.dart'] = t.files['f0.dart']!.replaceFirst('=> 1;', '=> 2;');
    expect((await runBoth(t, cache)).code, isNot(0));

    t.files['f0.dart'] = first;
    expect((await runBoth(t, cache)).code, 0);
  });

  test('a session asks again for what an edit refused by the guard '
      'reached', () async {
    final AnalysisCache cache = newCache();
    addTearDown(cache.clear);
    final _Target t = target('refused')..files.addAll(chain('q', 4));
    expect((await runBoth(t, cache)).code, 0);

    final String third = t.files['f3.dart']!;
    t.files['f0.dart'] = t.files['f0.dart']!.replaceFirst('qF0()', 'qG0()');
    t.files['f3.dart'] = "import 'file:///etc/hosts';\n$third";
    expect((await runBoth(t, cache)).code, isNot(0));

    // Only the refused file changes back: the first's API edit still breaks
    // the second.
    t.files['f3.dart'] = third;
    final _Run broken = await runBoth(t, cache);
    expect(broken.code, isNot(0));
    expect(broken.printed, contains('f1.dart'));
  });

  test("a body edit of a part asks again for its library's files", () async {
    final AnalysisCache cache = newCache();
    addTearDown(cache.clear);
    final _Target t = target('part')
      ..files.addAll({
        'lib.dart':
            "part 'part.dart';\n\nint _helper() => 1;\n\nint pub() => 2;\n",
        'part.dart': "part of 'lib.dart';\n\nint usePart() => _helper();\n",
      });
    expect((await runBoth(t, cache)).code, 0);

    t.files['part.dart'] = "part of 'lib.dart';\n\nint usePart() => 3;\n";
    final _Run unused = await runBoth(t, cache);
    expect(unused.printed, contains('unused_element'));
    expect(unused.timing, contains('session=hit'));
  });

  /// Runs a target of [files] in a session with fine-grained dependencies,
  /// after the edits each call gives: of them, or of package `dep`'s `p.dart`
  /// and `q.dart`, each a class with a method `m`, and `x.dart`, whose getter
  /// `o` gives one of the two.
  _Ask indirect(String name, Map<String, String> files) {
    final cache = AnalysisCache(
      maxBytes: 256 << 20,
      sessionMinFiles: 1,
      fineDependencies: true,
    );
    addTearDown(cache.clear);
    final dep = Directory(p.join(tmp.path, '${name}dep'))
      ..createSync(recursive: true);
    final Map<String, String> libraries = {
      'p.dart': 'class P {\n  int m() => 1;\n}\n',
      'q.dart': 'class Q {\n  int m() => 1;\n}\n',
      'x.dart': _getterOf('P'),
    };
    final _Target t = target(name)
      ..files.addAll(files)
      ..summaries.add(p.join(dep.path, 'dep.sum'))
      ..digests.add(p.join(dep.path, 'dep.digest'));
    return ({libP, libQ, libX, files = const {}}) async {
      libraries.addAll({'p.dart': ?libP, 'q.dart': ?libQ, 'x.dart': ?libX});
      t.files.addAll(files);
      await summarizeLibraries(dep, libraries);
      return await runBoth(t, cache);
    };
  }

  test('a session asks again for findings made from what requirements do '
      'not say', () async {
    final _Ask ask = indirect('opaque', {
      'u.dart': "import 'package:dep/x.dart';\nint u() => o.m();\n",
    });
    expect((await ask()).code, 0);
    const unused = 'class P {\n  int m() => 1;\n}\nint unused() => 1;\n';
    // What it uses is the same, so it is not asked.
    expect(_count((await ask(libP: unused)).timing, 'affected'), 0);

    // As a lint would that reads the fragments of a declaration.
    testFineAfterLibraryAnalyzerHook = (units) {
      for (final unit in units) {
        for (final LibraryImportImpl import
            in unit.declaredFragment!.libraryImports) {
          import.importedLibrary!.getGetter('o')?.firstFragment;
        }
      }
    };
    addTearDown(() => testFineAfterLibraryAnalyzerHook = null);
    const user = "import 'package:dep/x.dart';\nint u() => o.m() + 1;\n";
    await ask(files: {'u.dart': user});
    final _Run asked = await ask(libP: 'class P {\n  int m() => 1;\n}\n');
    expect(_count(asked.timing, 'affected'), 1);
  });

  test('a session asks again for findings the analyzer gave back from an '
      'earlier state of the dependency', () async {
    final _Ask ask = indirect('again', {
      'u.dart': "import 'package:dep/x.dart';\nint u() => o.m();\n",
    });
    expect((await ask()).code, 0);
    expect((await ask(libX: _getterOf('Q'))).code, 0);
    // The findings of the first request, by their old key, while the
    // requirements stored last are those of the second.
    expect((await ask(libX: _getterOf('P'))).code, 0);
    final _Run broken = await ask(libP: 'class P {\n  num m() => 1;\n}\n');
    expect(broken.printed, contains('return_of_invalid_type'));
  });

  test('a session links again a cycle that an edit made what it was before a '
      "dependency's", () async {
    const alone = 'int a() => 1;\n';
    final _Ask ask = indirect('ring', {
      'a.dart': alone,
      'b.dart':
          // Without using it, or b.dart would be asked after a.dart's edits.
          "import 'package:dep/x.dart';\n"
          '// ignore: unused_import\n'
          "import 'a.dart' as a;\n"
          'final v = o.m();\nint b() => 1;\n',
      'u.dart': "import 'b.dart';\nint u() => v;\n",
    });
    expect((await ask()).code, 0);
    const ring = "import 'b.dart';\nint a() => 1;\nint c() => b();\n";
    expect((await ask(files: {'a.dart': ring})).code, 0);
    expect((await ask(libX: _getterOf('Q'))).code, 0);
    expect((await ask(files: {'a.dart': alone})).code, 0);
    final _Run broken = await ask(libQ: 'class Q {\n  num m() => 1;\n}\n');
    expect(broken.printed, contains('return_of_invalid_type'));
  });

  for (final fine in [false, true]) {
    test('a part is asked again when an edit reaches its library '
        '(fine-grained dependencies: $fine)', () async {
      final cache = AnalysisCache(
        maxBytes: 256 << 20,
        sessionMinFiles: 1,
        fineDependencies: fine,
      );
      addTearDown(cache.clear);
      final _Target t = target('reached$fine')
        ..files.addAll({
          'used.dart': 'int used() => 1;\n',
          'lib.dart': "import 'used.dart';\n\npart 'part.dart';\n",
          'part.dart': "part of 'lib.dart';\n\nint use() => used();\n",
        });
      expect((await runBoth(t, cache)).code, 0);
      t.files['used.dart'] = 'num used() => 1;\n';
      final _Run broken = await runBoth(t, cache);
      expect(broken.printed, contains('part.dart:3:14'));
      expect(broken.timing, contains('session=hit'));
    });
  }

  for (final fine in [false, true]) {
    test('a library that includes a file that is no part of it is asked again '
        'when that file changes what it is (fine-grained dependencies: '
        '$fine)', () async {
      final cache = AnalysisCache(
        maxBytes: 256 << 20,
        sessionMinFiles: 1,
        fineDependencies: fine,
      );
      addTearDown(cache.clear);
      const other = "part of 'own.dart';\n\nint f() => 1;\n";
      final _Target t = target('included$fine')
        ..files.addAll({
          'own.dart': 'int own() => 1;\n',
          'lib.dart': "part 'file.dart';\n\nint g() => 1;\n",
          'file.dart': other,
        });
      expect(
        (await runBoth(t, cache)).printed,
        contains('part_of_different_library'),
      );
      t.files['file.dart'] = 'int f() => 1;\n';
      final _Run library = await runBoth(t, cache);
      expect(library.printed, contains('part_of_non_part'));
      expect(library.timing, contains('session=hit'));
      t.files['file.dart'] = other;
      expect(
        (await runBoth(t, cache)).printed,
        contains('part_of_different_library'),
      );
    });
  }

  test('a session checks a changed file against the guard again, and keeps '
      'failing until it is fixed', () async {
    final AnalysisCache cache = newCache();
    addTearDown(cache.clear);
    final _Target t = target('guard')..files.addAll(chain('g', 5));
    expect((await runBoth(t, cache)).code, 0);

    final String clean = t.files['f1.dart']!;
    t.files['f1.dart'] = "import '../../../../../../host.dart';\n$clean";
    final _Run refused = await runBoth(t, cache);
    expect(refused.code, isNot(0));
    expect(refused.printed, contains('is not a declared input'));
    // The message names the request's project, not the session's, spelled
    // with `/` as guard findings are on every platform.
    expect(refused.printed, contains(t.project.replaceAll(r'\', '/')));

    // Another file changes; the refused one did not.
    t.files['f3.dart'] = t.files['f3.dart']!.replaceFirst('+ 1;', '+ 3;');
    final _Run still = await runBoth(t, cache);
    expect(still.code, isNot(0));
    expect(still.timing, contains('session=hit'));

    t.files['f1.dart'] = clean;
    expect((await runBoth(t, cache)).code, 0);
  });

  test(
    'a changed input that is not a staged Dart file opens a new session',
    () async {
      final AnalysisCache cache = newCache();
      addTearDown(cache.clear);
      final _Target t = target('options')..files.addAll(chain('o', 3));
      t.files['f0.dart'] = "void log() { print('x'); }\n";
      final _Run linted = await runBoth(t, cache);
      expect(linted.printed, contains('avoid_print'));

      t.options = 'linter:\n  rules: []\n';
      final _Run unlinted = await runBoth(t, cache);
      expect(unlinted.printed, isNot(contains('avoid_print')));
      expect(unlinted.timing, contains('reopen=changed:analysis_options.yaml'));
      expect(unlinted.timing, contains('session=new'));
    },
  );

  test('a changed dependency summary is swapped into the session, or opens a '
      'new context on the same tree when its libraries changed', () async {
    final AnalysisCache cache = newCache();
    addTearDown(cache.clear);
    final dep = Directory(p.join(tmp.path, 'dep'))..createSync(recursive: true);
    Future<void> summarize(String text) => summarizeDep(dep, text);

    await summarize('int answer() => 42;\n');
    final _Target t = target('user')
      ..files['u.dart'] =
          "import 'package:dep/d.dart';\nint use() => answer();\n"
      ..summaries.add(p.join(dep.path, 'dep.sum'));
    expect((await runBoth(t, cache)).code, 0);

    await summarize('int question() => 42;\n');
    final _Run after = await runBoth(t, cache);
    expect(after.code, isNot(0));
    expect(after.printed, contains('undefined_function'));
    expect(after.timing, contains('swap=changed:dep.sum'));
    expect(after.timing, contains('session=swapped'));

    // The session answers the next edit.
    t.files['u.dart'] =
        "import 'package:dep/d.dart';\nint use() => question();\n";
    final _Run fixed = await runBoth(t, cache);
    expect(fixed.code, 0, reason: fixed.printed);
    expect(fixed.timing, contains('session=hit'));

    // A summary and an own file change together: the new context reads
    // the own file again, not what the session read before.
    await summarize('int question() => 42;\nint answer() => 7;\n');
    t.files['u.dart'] =
        "import 'package:dep/d.dart';\n"
        'int use() => answer() + question();\n'
        'String bad() => use();\n';
    final _Run both = await runBoth(t, cache);
    expect(both.printed, contains('return_of_invalid_type'));
    expect(both.timing, contains('session=swapped'));

    // A summary and an own file change together; the own file is refused.
    await summarize('int answer() => 42;\n');
    t.files['u.dart'] =
        "import '../../../../../../host.dart';\n"
        "import 'package:dep/d.dart';\nint use() => answer();\n";
    final _Run refused = await runBoth(t, cache);
    expect(refused.code, isNot(0));
    expect(refused.printed, contains('is not a declared input'));

    t.files['u.dart'] =
        "import 'package:dep/d.dart';\nint use() => answer();\n";
    expect((await runBoth(t, cache)).code, 0);

    // A summary that gained a library opens a new context, which resolves
    // an import of it.
    await summarizeDep(
      dep,
      'int answer() => 7;\n',
      extra: 'int more() => 1;\n',
    );
    t.files['u.dart'] =
        "import 'package:dep/d.dart';\nimport 'package:dep/e.dart';\n"
        'int use() => answer() + more();\n';
    final _Run grown = await runBoth(t, cache);
    expect(grown.code, 0, reason: grown.printed);
    expect(grown.timing, contains('relink=changed:dep.sum'));
    expect(grown.timing, contains('session=relinked'));

    // A library context the driver makes itself during a request reads
    // the bundles it was opened with: the request is answered anew.
    await summarizeDep(
      dep,
      'String answer() => "7";\n',
      extra: 'int more() => 1;\n',
    );
    final _Run swapped = await runBoth(t, cache);
    expect(swapped.printed, contains('return_of_invalid_type'));
    expect(swapped.timing, contains('session=swapped'));
    beforeSwapCheckForTesting = (AnalysisDriver driver) {
      beforeSwapCheckForTesting = null;
      driver.clearLibraryContext();
    };
    addTearDown(() => beforeSwapCheckForTesting = null);
    t.files['u.dart'] =
        "import 'package:dep/d.dart';\nint use() => answer() + 1;\n";
    final _Run stale = await runBoth(t, cache);
    expect(stale.printed, contains('argument_type_not_assignable'));
    expect(stale.timing, contains('reopen=stale'));
    expect(stale.timing, contains('session=new'));

    // The new session reads the bundle as it is now.
    t.files['u.dart'] =
        "import 'package:dep/d.dart';\nint use() => answer().length;\n";
    final _Run next = await runBoth(t, cache);
    expect(next.code, 0, reason: next.printed);
    expect(next.timing, contains('session=hit'));
  });

  test('a request without input digests uses no session', () async {
    final AnalysisCache cache = newCache();
    addTearDown(cache.clear);
    final _Target t = target('nodigests')..files.addAll(chain('n', 3));
    final out = StringBuffer();
    final timing = WorkerTiming('t');
    final int code = await runCachedRequest(
      t.write().args,
      outSink: out,
      errSink: out,
      resourceProvider: PhysicalResourceProvider.INSTANCE,
      analysisCache: cache,
      timing: timing,
    );
    expect(code, 0, reason: '$out');
    expect(timing.line(), isNot(contains('session=')));
    expect(cache.sessions!.length, 0);
  });

  group('AnalysisSessions', () {
    test(
      'closes the least recently used sessions over its file bound',
      () async {
        final sessions = AnalysisSessions(maxFiles: 10, overheadFiles: 0);
        final a = _Fake(4);
        final b = _Fake(4);
        final c = _Fake(4);
        await sessions.put('a', a);
        await sessions.put('b', b);
        expect(sessions.take('a'), same(a));
        await sessions.put('a', a);
        await sessions.put('c', c);
        expect(b.disposed, isTrue);
        expect(a.disposed, isFalse);
        expect(sessions.length, 2);
        await sessions.put('big', _Fake(11));
        expect(sessions.length, 0);
        await sessions.close();
      },
    );

    test('counts what each session costs beyond its files', () async {
      final sessions = AnalysisSessions(maxFiles: 10, overheadFiles: 3);
      final a = _Fake(2);
      await sessions.put('a', a);
      await sessions.put('b', _Fake(2));
      // 2 + 3 for each: a third does not fit with both.
      await sessions.put('c', _Fake(2));
      expect(a.disposed, isTrue);
      expect(sessions.length, 2);
      await sessions.close();
    });

    test('a package under the bound keeps none', () async {
      final cache = AnalysisCache(maxBytes: 256 << 20);
      addTearDown(cache.clear);
      final _Target t = target('small')..files.addAll(chain('s', 3));
      final _Run first = await runBoth(t, cache);
      expect(first.timing, isNot(contains('session=')));
      expect(cache.sessions!.length, 0);
    });

    test('takes its flag', () {
      final args = ['--analysis-session-files=0', '--other'];
      expect(takeAnalysisCacheFlags(args)!.sessions, isNull);
      expect(args, ['--other']);
      expect(takeAnalysisCacheFlags([])!.sessions!.maxFiles, 30000);
      expect(takeAnalysisCacheFlags([])!.sessions!.minFiles, 1024);
      expect(takeAnalysisCacheFlags([])!.fineDependencies, isFalse);
      expect(
        takeAnalysisCacheFlags(['--analysis-fine-dependencies'])!
            .fineDependencies,
        isTrue,
      );
      // Fine-grained dependencies keep the disk tier too.
      final String dir = Directory.systemTemp.createTempSync('fine').path;
      addTearDown(() => Directory(dir).deleteSync(recursive: true));
      expect(
        takeAnalysisCacheFlags(['--analysis-cache-dir=$dir'])!.store.disk,
        isNotNull,
      );
      expect(
        takeAnalysisCacheFlags([
          '--analysis-cache-dir=$dir',
          '--analysis-fine-dependencies',
        ])!.store.disk,
        isNotNull,
      );
      expect(
        takeAnalysisCacheFlags(['--analysis-session-min-files=5'])!
            .sessions!
            .minFiles,
        5,
      );
      expect(
        () => takeAnalysisCacheFlags(['--analysis-session-files=x']),
        throwsFormatException,
      );
    });
  });
}

/// A target's inputs and the `analyze` request over them.
final class _Target {
  _Target(this.name, this.dir, this.sdkSummary);

  final String name;
  final String dir;
  final String sdkSummary;
  final Map<String, String> files = {};
  String options = 'linter:\n  rules:\n    - avoid_print\n';
  final List<String> summaries = [];
  final List<String> digests = [];

  String get project => p.join(dir, 'out', '$name.stage', '$name.proj');
  String get stamp => p.join(dir, 'out', '$name.analyzed');
  String input(String rel) => p.join(dir, 'in', rel);

  /// Writes the inputs and the manifest, and returns the arguments and
  /// the digest of every input.
  ({List<String> args, Map<String, Uint8List> digests}) write() {
    final String opts = input('analysis_options.yaml');
    final inputs = <String>[opts, sdkSummary, ...summaries, ...digests];
    File(opts)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(options);
    final records = <String>[
      'name\t$name',
      'sdk\t${Platform.version.split(' ').first}',
      'named\t0',
      'pkg\t$name\tpkg/$name\t3.0\t',
    ];
    for (final MapEntry(key: String rel, value: String text) in files.entries) {
      final String path = input('pkg/$name/lib/$rel');
      File(path)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(text);
      inputs.add(path);
      records.add('file\t$path\tpkg/$name/lib/$rel\t\t0');
    }
    records.add('file\t$opts\tanalysis_options.yaml\t\t0');
    for (final String rel in files.keys) {
      records.add('own\t${input('pkg/$name/lib/$rel')}\tpkg/$name/lib/$rel');
    }
    records.add('options\t$opts\tanalysis_options.yaml');
    final String manifest = p.join(dir, 'out', '$name.layout');
    File(manifest)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('${records.join('\n')}\n');
    inputs.add(manifest);
    return (
      args: [
        'analyze',
        '--sdk',
        _sdkDir.path,
        '--layout',
        manifest,
        '--project',
        project,
        '--stamp',
        stamp,
        '--sdk-summary',
        sdkSummary,
        for (final String rel in files.keys) ...[
          '--source',
          'src/pkg/$name/lib/$rel',
        ],
        for (final String s in summaries) ...['--summary', s],
        for (final String d in digests) ...['--summary-digest', d],
      ],
      digests: {
        for (final String path in inputs)
          p.normalize(path): Uint8List.fromList(
            sha256.convert(File(path).readAsBytesSync()).bytes,
          ),
      },
    );
  }
}

final class _Fake implements AnalysisSession {
  _Fake(this.files);

  @override
  final int files;
  bool disposed = false;

  @override
  Future<void> dispose() async => disposed = true;
}

/// The number after `[name]=` in a worker timing [line].
int _count(String line, String name) =>
    int.parse(RegExp('\\b$name=(\\d+)').firstMatch(line)!.group(1)!);

/// Checks that [partial] and [all], each built from [before], differ only in
/// what the new IDs are: both keep the same old ones, and where one has a
/// new ID so has the other, the same one wherever the first repeats it.
void _expectSameManifests(
  Map<Uri, Uint8List> before,
  Map<Uri, Uint8List> partial,
  Map<Uri, Uint8List> all,
) {
  final Set<ManifestItemId> old = {
    for (final Uint8List bytes in before.values) ..._manifestParts(bytes).ids,
  };
  final paired = <ManifestItemId, ManifestItemId>{};
  for (final MapEntry(key: uri, value: bytes) in all.entries) {
    final ({List<int> body, List<ManifestItemId> ids}) want = _manifestParts(
      bytes,
    );
    final ({List<int> body, List<ManifestItemId> ids}) got = _manifestParts(
      partial[uri]!,
    );
    expect(got.body, want.body, reason: 'the manifest of $uri');
    expect(got.ids, hasLength(want.ids.length), reason: '$uri');
    for (var i = 0; i < want.ids.length; i++) {
      final ManifestItemId wanted = want.ids[i];
      final ManifestItemId id = got.ids[i];
      if (old.contains(wanted) || old.contains(id)) {
        expect(id, wanted, reason: 'an ID of $uri');
      } else {
        expect(paired[id] ??= wanted, wanted, reason: 'a new ID of $uri');
      }
    }
  }
}

/// A manifest's bytes but for its hash, which the IDs change, and its IDs in
/// the order the bytes name them.
({List<int> body, List<ManifestItemId> ids}) _manifestParts(Uint8List bytes) {
  final reader = BinaryReader(bytes)..initFromTableTrailer();
  final int idsAt = ByteData.sublistView(bytes).getUint32(bytes.length - 8);
  reader.offset = idsAt;
  final List<ManifestItemId> ids = ManifestIdTableBuilder.readTable(reader);
  final hash = BinaryWriter();
  LibraryManifest.fromBytes(bytes).hashForRequirements.write(hash);
  return (
    body: [
      ...bytes.sublist(0, idsAt - hash.takeBytes().length),
      ...bytes.sublist(reader.offset, bytes.length - 8),
    ],
    ids: ids,
  );
}

/// A library of package `dep` with a getter `o` of [type], from the library
/// of that name.
String _getterOf(String type) =>
    "import '${type.toLowerCase()}.dart';\n$type get o => $type();\n";

/// A library that uses what [apiEditVariants] declare.
const String _variantsUser = """
import 'package:dep/alias.dart';
import 'package:dep/barrel2.dart';
import 'package:dep/clashed.dart';
import 'package:dep/deep.dart';
import 'package:dep/etype.dart';
import 'package:dep/leaf.dart';
import 'package:dep/mix.dart';
import 'package:dep/sealed.dart';
import 'package:dep/uses.dart';

int useLeaf(Leaf l) => l.m();
num useBoth(Both b) => b.m();
int useBase(Base b) => b.e;
int useMix(App v) => v.x();
int useConst(K k) => a + b + d;
int useType(Et t) => t.m();
int useSealed(S s) => switch (s) { S1() => 1 };
Leaf useAlias(Leaf l) => fn!(l);
int useClashed(Clashed c) => c.m();
void useDefault() => f();
""";
