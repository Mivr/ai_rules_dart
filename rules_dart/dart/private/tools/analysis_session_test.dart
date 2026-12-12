// The `analyzer_summary` worker's analyze sessions (`analysis_cache.dart`): a
// request a session answers prints, exits and writes exactly what one without
// it does, and a change the session cannot follow opens a new one.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:analyzer/file_system/physical_file_system.dart';
import 'package:analyzer/src/dart/analysis/driver.dart' show AnalysisDriver;
import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'analysis_cache.dart';
import 'analyzer_summary.dart';
import 'lib/worker_timing.dart';

final Directory _sdkDir = File(Platform.resolvedExecutable).parent.parent;

/// One request's result.
typedef _Run = ({int code, String printed, Uint8List? stamp, String timing});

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

  String get project => p.join(dir, 'out', '$name.stage', '$name.proj');
  String get stamp => p.join(dir, 'out', '$name.analyzed');
  String input(String rel) => p.join(dir, 'in', rel);

  /// Writes the inputs and the manifest, and returns the arguments and
  /// the digest of every input.
  ({List<String> args, Map<String, Uint8List> digests}) write() {
    final String opts = input('analysis_options.yaml');
    final inputs = <String>[opts, sdkSummary, ...summaries];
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
