import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:path/path.dart' as p;
import 'package:release/floor.dart';
import 'package:release/git.dart';
import 'package:release/macho.dart';
import 'package:release/modules.dart';
import 'package:release/release.dart';
import 'package:release/tools.dart';
import 'package:test/test.dart';

const dartSha = 'e7163aab8f9171f54693cd1b99feb7d3cee9602d';
const flutterSha = '876e263d65ca3eb33e4b05f9b0dc55affc5b3887';

const releaseJson =
    '''
{
  "rules_dart": {
    "tag_prefix": "rules_dart-v",
    "baseline": {"tag": "v0.28.3", "commit": "$dartSha"}
  },
  "rules_flutter": {
    "tag_prefix": "rules_flutter-v",
    "baseline": {"tag": "v0.30.2", "commit": "$flutterSha"}
  }
}
''';

Commit c(String subject, [List<String> entries = const []]) =>
    (subject: subject, entries: entries);

void main() {
  final Map<String, ReleaseModule> modules = parseModules(releaseJson);
  final ReleaseModule dart = modules['rules_dart']!;
  final ReleaseModule flutter = modules['rules_flutter']!;

  group('modules', () {
    test('read the prefix and the baseline of each module', () {
      expect(dart.tagPrefix, 'rules_dart-v');
      expect(showVersion(flutter.baseline), 'v0.30.2');
      expect(flutter.baselineCommit, flutterSha);
    });
    test('a tag belongs to the module whose prefix it has', () {
      expect(dart.versionOfTag('rules_dart-v0.29.0'), isNotNull);
      expect(flutter.versionOfTag('rules_dart-v0.29.0'), isNull);
      // The old single-line tags are nobody's here: the baseline stands for them.
      expect(dart.versionOfTag('v0.28.3'), isNull);
      expect(dart.versionOfTag('rules_dart-v0.29.0-rc1'), isNull);
      expect(dart.tagOf((major: 0, minor: 29, patch: 0)), 'rules_dart-v0.29.0');
    });
    test('a malformed file is refused', () {
      expect(() => parseModules('[]'), throwsFormatException);
      expect(
        () => parseModules(
          '{"m": {"tag_prefix": "m-v", "baseline": {"tag": "0.1", "commit": "x"}}}',
        ),
        throwsFormatException,
      );
    });
  });

  group('latestVersion', () {
    test('is the baseline while the module has no tag of its own', () {
      // rules_dart's v0.28.3 tag and rules_flutter's tags are not rules_dart's.
      expect(
        showVersion(latestVersion(dart, ['v0.28.3', 'rules_flutter-v0.40.0'])),
        'v0.28.3',
      );
      expect(showVersion(latestVersion(flutter, [])), 'v0.30.2');
    });
    test('takes the newest of the module, comparing numbers', () {
      expect(
        showVersion(
          latestVersion(dart, [
            'rules_dart-v0.9.0',
            'rules_dart-v0.30.1',
            'rules_dart-v0.30.10',
            'rules_dart-v0.30.2',
            'rules_flutter-v1.0.0',
          ]),
        ),
        'v0.30.10',
      );
    });
    test('does not go below the baseline', () {
      expect(
        showVersion(latestVersion(flutter, ['rules_flutter-v0.1.0'])),
        'v0.30.2',
      );
    });
  });

  group('tagProblem', () {
    test('accepts a newer version', () {
      expect(tagProblem(dart, 'v0.29.0', ['v0.28.3']), isNull);
      expect(
        tagProblem(flutter, 'v0.30.3', ['rules_dart-v0.29.0']),
        isNull,
        reason: 'the other module\'s tag does not count',
      );
    });
    test('refuses the first tag of a module at or below its baseline', () {
      expect(tagProblem(flutter, 'v0.30.2', []), contains('not newer'));
      expect(tagProblem(flutter, 'v0.29.9', []), contains('not newer'));
    });
    test('refuses an existing tag and an older one', () {
      final tags = ['rules_dart-v0.29.0'];
      expect(tagProblem(dart, 'v0.29.0', tags), contains('exists'));
      expect(tagProblem(dart, 'v0.28.9', tags), contains('not newer'));
    });
    test('refuses what is not vMAJOR.MINOR.PATCH', () {
      expect(tagProblem(dart, '0.29.0', []), contains('must look like'));
      expect(tagProblem(dart, 'v0.29', []), contains('must look like'));
      expect(tagProblem(dart, 'v0.29.0-rc1', []), contains('must look like'));
    });
  });

  group('nextVersion', () {
    Version v(String s) => parseVersion(s)!;
    String? next(String latest, List<Commit> commits) {
      final Version? n = nextVersion(v(latest), commits);
      return n == null ? null : showVersion(n);
    }

    test('a fix with an entry bumps the patch', () {
      expect(
        next('v0.30.0', [
          c('fix(kernel): x', ['Fixed thing']),
        ]),
        'v0.30.1',
      );
    });
    test('a feat bumps the minor and resets the patch', () {
      expect(
        next('v0.29.4', [
          c('fix: a', ['A']),
          c('feat(web): b', ['B']),
        ]),
        'v0.30.0',
      );
    });
    test('a breaking commit bumps the minor while the major is 0', () {
      expect(
        next('v0.28.3', [
          c('fix(herm)!: require x', ['Requires x']),
        ]),
        'v0.29.0',
      );
    });
    test('a breaking commit bumps the major from 1.0 on', () {
      expect(
        next('v1.4.2', [
          c('feat!: drop y', ['Removed y']),
        ]),
        'v2.0.0',
      );
      expect(
        next('v1.4.2', [
          c('feat: z', ['Z']),
        ]),
        'v1.5.0',
      );
    });
    test('only skip entries, or none, release nothing', () {
      expect(
        next('v0.30.0', [
          c('ci: a', ['skip']),
          c('docs: b'),
        ]),
        isNull,
      );
      expect(next('v0.30.0', []), isNull);
    });
    test('a feat without an entry still decides the bump of a release', () {
      expect(
        next('v0.30.0', [
          c('feat: hidden', ['skip']),
          c('fix: shown', ['Shown']),
        ]),
        'v0.31.0',
      );
    });
  });

  group('notesBase', () {
    test('starts at the baseline commit before the module has a release', () {
      expect(notesBase(dart, ['v0.28.3', 'rules_flutter-v0.30.3']), dartSha);
      expect(
        notesBase(flutter, const [], before: (major: 0, minor: 30, patch: 3)),
        flutterSha,
      );
    });
    test('starts at the newest published release older than the target', () {
      final published = [
        'rules_dart-v0.29.0',
        'rules_dart-v0.30.0',
        'rules_dart-v0.31.0',
        'rules_flutter-v0.30.9',
      ];
      expect(
        notesBase(dart, published, before: (major: 0, minor: 31, patch: 0)),
        'rules_dart-v0.30.0',
      );
      expect(notesBase(dart, published), 'rules_dart-v0.31.0');
    });
    test('skips a tag that has no published release', () {
      // v0.30.0 was refused by the gate: it is a tag, not a published release.
      expect(
        notesBase(
          dart,
          ['rules_dart-v0.29.0'],
          before: (major: 0, minor: 31, patch: 0),
        ),
        'rules_dart-v0.29.0',
      );
    });
  });

  group('floor', () {
    late Directory root;
    setUp(() {
      root = Directory.systemTemp.createTempSync('release_floor_test');
      File(p.join(root.path, 'rules_flutter/MODULE.bazel'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          'bazel_dep(name = "ai_rules_dart", version = "0.28.3", '
          'repo_name = "rules_dart")\n',
        );
      File(p.join(root.path, 'rules_flutter/e2e/hello/MODULE.bazel'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          'bazel_dep(name = "ai_rules_dart", version = "0.28.3", '
          'repo_name = "rules_dart")\n',
        );
      File(p.join(root.path, 'rules_flutter/e2e/other/MODULE.bazel'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          'bazel_dep(name = "bazel_skylib", version = "1")\n',
        );
      for (final s in floorSites) {
        final File f = File(p.join(root.path, s.path))
          ..createSync(recursive: true);
        final String old = f.existsSync() ? f.readAsStringSync() : '';
        f.writeAsStringSync('$old${_sample[s.what]}\n');
      }
    });
    tearDown(() => root.deleteSync(recursive: true));

    test('a tree where every place agrees passes', () {
      expect(declaredFloor(root.path), '0.28.3');
      expect(checkFloor(root.path), isEmpty);
    });
    test('names the places that disagree', () {
      File(p.join(root.path, 'rules_flutter/e2e/hello/MODULE.bazel'))
          .writeAsStringSync(
            'bazel_dep(name = "ai_rules_dart", version = "0.27.0")\n',
          );
      final List<String> problems = checkFloor(root.path);
      expect(problems, hasLength(1));
      expect(problems.single, contains('e2e/hello/MODULE.bazel'));
      expect(problems.single, contains('0.27.0, not 0.28.3'));
    });
    test('names a place whose text is gone', () {
      File(p.join(root.path, 'rules_flutter/docs/dependencies.md'))
          .writeAsStringSync('nothing here\n');
      expect(
        checkFloor(root.path).single,
        allOf(contains('dependencies.md'), contains('is gone')),
      );
    });
    test('set writes one version at every place and check then passes', () {
      final List<String> changed = setFloor(root.path, '0.29.0');
      expect(
        changed,
        containsAll([
          'rules_flutter/MODULE.bazel',
          'rules_flutter/e2e/hello/MODULE.bazel',
          'rules_flutter/flutter/tests/dependency_floors.json',
          'rules_flutter/docs/dependencies.md',
          'rules_flutter/README.md',
        ]),
      );
      expect(declaredFloor(root.path), '0.29.0');
      expect(checkFloor(root.path), isEmpty);
      final String table = File(
        p.join(root.path, 'rules_flutter/flutter/tests/dependency_floors.json'),
      ).readAsStringSync();
      expect(RegExp('0\\.29\\.0').allMatches(table), hasLength(3));
      expect(table, isNot(contains('0.28.3')));
      // The other dependency of the unrelated module file is untouched.
      expect(
        File(p.join(root.path, 'rules_flutter/e2e/other/MODULE.bazel'))
            .readAsStringSync(),
        contains('bazel_skylib'),
      );
    });
    test('refuses a floor that is not a bare version', () {
      expect(() => setFloor(root.path, 'v0.29.0'), throwsFormatException);
    });

    group('verify', () {
      late String base;
      Future<String> commitAll(String message) async {
        await git(root.path, ['add', '-A']);
        await git(root.path, ['commit', '-q', '-m', message]);
        return git(root.path, ['rev-parse', 'HEAD']);
      }

      Future<List<String>> verify(String head, [String version = '0.29.0']) =>
          verifyFloorDiff(root.path, base: base, head: head, version: version);

      setUp(() async {
        await git(root.path, ['init', '-q']);
        await git(root.path, ['config', 'user.email', 'a@b.c']);
        await git(root.path, ['config', 'user.name', 'a']);
        await git(root.path, ['config', 'commit.gpgsign', 'false']);
        // The e2e workspaces are export-ignore in the repository; verify must still see them.
        File(p.join(root.path, '.gitattributes'))
            .writeAsStringSync('rules_flutter/e2e export-ignore\n');
        base = await commitAll('base');
      });

      test('accepts exactly what floor set writes', () async {
        setFloor(root.path, '0.29.0');
        expect(await verify(await commitAll('floor')), isEmpty);
      });
      test('refuses an empty diff', () async {
        expect(await verify(base), ['no file differs between $base and $base']);
      });
      test('refuses a line that rides along in a floor file', () async {
        setFloor(root.path, '0.29.0');
        final File readme = File(p.join(root.path, 'rules_flutter/README.md'));
        readme.writeAsStringSync('${readme.readAsStringSync()}\nsneaky\n');
        final List<String> problems = await verify(await commitAll('floor'));
        expect(problems, hasLength(1));
        expect(problems.single, contains('rules_flutter/README.md: differs'));
      });
      test('refuses a file the floor does not write', () async {
        setFloor(root.path, '0.29.0');
        File(p.join(root.path, 'rules_flutter/e2e/other/MODULE.bazel'))
            .writeAsStringSync(
              'bazel_dep(name = "bazel_skylib", version = "2")\n',
            );
        final List<String> problems = await verify(await commitAll('floor'));
        expect(problems.single, contains('does not write it'));
      });
      test('refuses a new file', () async {
        setFloor(root.path, '0.29.0');
        File(p.join(root.path, 'rules_flutter/extra.txt'))
            .writeAsStringSync('x\n');
        final List<String> added = await verify(await commitAll('floor'));
        expect(added, contains(contains('extra.txt: not a plain')));
      });
      test('refuses a floor site the diff leaves out', () async {
        setFloor(root.path, '0.29.0');
        await git(root.path, [
          'checkout',
          '-q',
          base,
          '--',
          'rules_flutter/e2e/hello/MODULE.bazel',
        ]);
        final List<String> problems = await verify(await commitAll('floor'));
        expect(problems, contains(contains('e2e/hello/MODULE.bazel')));
        expect(problems, contains(contains('the diff does not')));
      });
      test(
        'refuses another version than the one named, and a downgrade',
        () async {
          setFloor(root.path, '0.29.1');
          final String head = await commitAll('floor');
          expect(await verify(head), isNotEmpty);
          expect(await verify(head, '0.29.1'), isEmpty);
          expect(await verify(head, '0.28.3'), contains(contains('not newer')));
        },
      );
    });
  });

  group('commitsTouching', () {
    late Directory repo;
    final bool hasGit = Process.runSync('git', ['--version']).exitCode == 0;

    Future<void> commit(String path, String message) async {
      File(p.join(repo.path, path))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '$message\n${DateTime.now().microsecondsSinceEpoch}',
        );
      await git(repo.path, ['add', '-A']);
      await git(repo.path, ['commit', '-q', '-m', message]);
    }

    setUp(() async {
      if (!hasGit) return;
      repo = Directory.systemTemp.createTempSync('release_git_test');
      await git(repo.path, ['init', '-q']);
      await git(repo.path, ['config', 'user.email', 'a@b.c']);
      await git(repo.path, ['config', 'user.name', 'a']);
      await git(repo.path, ['config', 'commit.gpgsign', 'false']);
    });
    tearDown(() {
      if (hasGit) repo.deleteSync(recursive: true);
    });

    test('attributes a commit to each module it touches', () async {
      await commit('start.txt', 'chore: start\n\nChangelog: skip');
      final String since = await git(repo.path, ['rev-parse', 'HEAD']);
      await commit('rules_dart/a.txt', 'fix: dart only\n\nChangelog: Dart fix');
      await commit(
        'rules_flutter/b.txt',
        'fix: flutter only\n\nChangelog: Flutter fix',
      );
      File(p.join(repo.path, 'rules_dart/c.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('c');
      File(p.join(repo.path, 'rules_flutter/c.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('c');
      await git(repo.path, ['add', '-A']);
      await git(repo.path, [
        'commit',
        '-q',
        '-m',
        'feat: both\n\nChangelog: Both modules',
      ]);
      await commit('README.md', 'docs: root only\n\nChangelog: skip');

      Future<List<String>> subjects(String module) async => [
        for (final c in await commitsTouching(repo.path, since, 'HEAD', module))
          c.subject,
      ];
      expect(await subjects('rules_dart'), ['feat: both', 'fix: dart only']);
      expect(await subjects('rules_flutter'), [
        'feat: both',
        'fix: flutter only',
      ]);
      final List<Commit> both = await commitsTouching(
        repo.path,
        since,
        'HEAD',
        'rules_dart',
      );
      expect(both.first.entries, ['Both modules']);
    }, skip: hasGit ? false : 'git is not on PATH');
  });

  group('tools', () {
    final ToolSet set = toolSets['rules_dart']!;
    final SetFiles files = {
      'tools.json': utf8.encode('{"dart_version": "3.13.5"}'),
      'files/module_compiler.aot': [1, 2, 3],
      'files/test_runner': List<int>.generate(700, (i) => i % 251),
    };

    test('a consumer workspace takes the modules from the checkout', () {
      final String module = consumerModule(toolSets['rules_flutter']!, '/r');
      expect(module, contains('repo_name = "rules_dart"'));
      expect(
        module,
        contains('module_name = "ai_rules_flutter", path = "/r/rules_flutter"'),
      );
    });

    test('each consumer workspace has an output base of its own', () {
      final List<String> one = consumerBazelArgs('/w', 1, ['build', '//x']);
      final List<String> two = consumerBazelArgs('/w', 2, ['build', '//x']);
      expect(one, ['--output_base=/w/output_base-1', 'build', '//x']);
      expect(two, ['--output_base=/w/output_base-2', 'build', '//x']);
      // A Windows work directory is written with forward slashes.
      expect(consumerBazelArgs(r'D:\a\_temp/work', 1, ['shutdown']), [
        r'--output_base=D:/a/_temp/work/output_base-1',
        'shutdown',
      ]);
    });

    test('two builds that agree have no differences', () {
      expect(differences(files, Map.of(files)), isEmpty);
      final other = Map.of(files)..['files/module_compiler.aot'] = [1, 2, 4];
      other.remove('files/test_runner');
      expect(differences(files, other), [
        startsWith('files/module_compiler.aot: '),
        'files/test_runner: only in build 1',
      ]);
    });

    test('the archive is the same bytes for the same files', () async {
      final List<int> a = tarGz(files);
      expect(tarGz(Map.fromEntries(files.entries.toList().reversed)), a);
      final Directory dir = Directory.systemTemp.createTempSync('tools_test_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final archive = File(p.join(dir.path, 'a.tar.gz'))..writeAsBytesSync(a);
      final ProcessResult r = await Process.run('tar', [
        '-xzf',
        archive.path,
        '-C',
        dir.path,
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      for (final MapEntry<String, List<int>> e in files.entries) {
        expect(File(p.join(dir.path, e.key)).readAsBytesSync(), e.value);
      }
      if (!Platform.isWindows) {
        final FileStat runner = File(p.join(dir.path, 'files/test_runner'))
            .statSync();
        expect(runner.mode & 0x49, 0x49, reason: 'executable');
      }
    });

    Sidecar sidecar(String platform, String? digest) => Sidecar(
      module: 'rules_dart',
      platform: platform,
      version: '3.13.5',
      sha256: digest,
      problems: digest == null ? ['files/x: a != b'] : [],
    );

    test('the table lists what shipped, and says what did not', () {
      final List<int> archive = tarGz(files);
      final String digest = sha256.convert(archive).toString();
      final result = toolsTable(
        set: set,
        tag: 'rules_dart-v0.30.0',
        download: 'https://example.test/d',
        archives: {
          sidecar('linux-x64', digest): archive,
          sidecar('windows-x64', null): null,
        },
      );
      expect(result.table, {
        'release': 'rules_dart-v0.30.0',
        'tools': {
          '3.13.5': {
            'linux-x64': {
              'url':
                  'https://example.test/d/rules_dart-v0.30.0/'
                  'rules_dart-v0.30.0-tools-3.13.5-linux-x64.tar.gz',
              'sha256': digest,
            },
          },
        },
      });
      expect(result.absent, ['windows-x64: files/x: a != b']);
      expect(result.differed, ['windows-x64']);
      expect(result.missing, ['linux-arm64', 'macos-arm64', 'macos-x64']);
      // The notes: no hashes, the platforms by why they build from source.
      expect(
        toolsNote(
          table: result.table,
          differed: result.differed,
          missing: result.missing,
        ),
        'Prebuilt tools: linux-x64 (3.13.5). Built from source: '
        'windows-x64 (two builds of the tools differed there); '
        'linux-arm64, macos-arm64, macos-x64 '
        '(no tools were uploaded there).',
      );
      expect(
        Sidecar.parse(sidecar('linux-x64', digest).encode()).sha256,
        digest,
      );
    });

    test('a wrong archive, a twice-listed or unknown platform is refused', () {
      final List<int> archive = tarGz(files);
      final String digest = sha256.convert(archive).toString();
      Map<String, Object?> table(Map<Sidecar, List<int>?> archives) =>
          toolsTable(
            set: set,
            tag: 't',
            download: 'd',
            archives: archives,
          ).table;
      expect(
        () => table({
          sidecar('linux-x64', digest): [0],
        }),
        throwsFormatException,
      );
      expect(
        () => table({sidecar('linux-x64', digest): null}),
        throwsFormatException,
      );
      expect(
        () => table({
          sidecar('linux-x64', digest): archive,
          sidecar('linux-x64', null): null,
        }),
        throwsFormatException,
      );
      expect(
        () => table({sidecar('plan9-x64', digest): archive}),
        throwsFormatException,
      );
    });

    test('the pub scanner ships as its own archive and table entry', () {
      final split = splitSet({
        ...files,
        'pub_scanner/scanner': [7],
        'pub_scanner/dartaotruntime': [8],
      });
      expect(split.tools.keys, unorderedEquals(files.keys));
      expect(split.scanner, {
        'scanner': [7],
        'dartaotruntime': [8],
      });
      expect(splitSet(files).scanner, isEmpty);
      final List<int> archive = tarGz(split.tools);
      final List<int> scanner = tarGz(split.scanner);
      final String digest = sha256.convert(archive).toString();
      final String scannerDigest = sha256.convert(scanner).toString();
      final s = Sidecar(
        module: 'rules_dart',
        platform: 'linux-x64',
        version: '3.13.5',
        sha256: digest,
        problems: const [],
        pubScannerSha256: scannerDigest,
      );
      expect(Sidecar.parse(s.encode()).pubScannerSha256, scannerDigest);
      expect(
        Sidecar.parse(sidecar('linux-x64', digest).encode()).pubScannerSha256,
        isNull,
      );
      final result = toolsTable(
        set: set,
        tag: 'rules_dart-v0.30.0',
        download: 'https://example.test/d',
        archives: {s: archive},
        scanners: {s: scanner},
      );
      expect(result.table['pub_scanner'], {
        'linux-x64': {
          'url':
              'https://example.test/d/rules_dart-v0.30.0/'
              'rules_dart-v0.30.0-pub_scanner-linux-x64.tar.gz',
          'sha256': scannerDigest,
        },
      });
      expect(
        () => toolsTable(
          set: set,
          tag: 't',
          download: 'd',
          archives: {s: archive},
          scanners: {
            s: [0],
          },
        ),
        throwsFormatException,
      );
      expect(
        toolsTable(
          set: set,
          tag: 't',
          download: 'd',
          archives: {sidecar('linux-x64', digest): archive},
        ).table.containsKey('pub_scanner'),
        isFalse,
      );
    });
  });

  group('normalizeScratchPath', () {
    // An outer image (header, `__TEXT` of 8192 bytes, `__LINKEDIT` after
    // the snapshot image) and at 8192 a signed image: one 4096-byte segment,
    // a signature of 1024 bytes at offset 4196, so two 4096-byte pages cover
    // 4196 bytes. The scratch path sits in the second page.
    Uint8List exe(String a, String b, {bool signed = true}) {
      final bytes = Uint8List(8192 + 4196 + 1024 + 100);
      void header(int at, int fileoff, int size) {
        ByteData.sublistView(bytes, at)
          ..setUint32(0, 0xfeedfacf, Endian.little)
          ..setUint32(4, 0x0100000c, Endian.little)
          ..setUint32(12, 6, Endian.little)
          ..setUint32(16, 2, Endian.little)
          ..setUint32(20, 88, Endian.little)
          ..setUint32(32, 0x19, Endian.little)
          ..setUint32(36, 72, Endian.little)
          ..setUint64(64, size, Endian.little)
          ..setUint64(72, fileoff, Endian.little)
          ..setUint64(80, size, Endian.little);
        bytes.setRange(at + 40, at + 46, '__TEXT'.codeUnits);
      }

      header(0, 0, 8192);
      ByteData.sublistView(bytes)
        ..setUint32(104, 0x19, Endian.little)
        ..setUint32(108, 72, Endian.little)
        ..setUint64(144, 8192 + 4196 + 1024, Endian.little)
        ..setUint64(152, 100, Endian.little);
      bytes.setRange(112, 122, '__LINKEDIT'.codeUnits);
      header(8192, 0, 4096);
      final image = ByteData.sublistView(bytes, 8192)
        ..setUint32(104, 0x1d, Endian.little)
        ..setUint32(108, 16, Endian.little)
        ..setUint32(112, 4196, Endian.little)
        ..setUint32(116, 1024, Endian.little);
      if (signed) {
        const sig = 4196;
        image
          ..setUint32(sig, 0xfade0cc0)
          ..setUint32(sig + 4, 1024)
          ..setUint32(sig + 8, 1)
          ..setUint32(sig + 12, 0)
          ..setUint32(sig + 16, 20)
          ..setUint32(sig + 20, 0xfade0c02)
          ..setUint32(sig + 36, 88)
          ..setUint32(sig + 48, 2)
          ..setUint32(sig + 52, 4196)
          ..setUint8(sig + 56, 32)
          ..setUint8(sig + 57, 2)
          ..setUint8(sig + 59, 12);
      }
      final List<int> path =
          'rules_dart_compile_home.$a/$b/snapshot.aot'.codeUnits;
      bytes.setRange(8192 + 4100, 8192 + 4100 + path.length, path);
      return bytes;
    }

    test('two builds that differ in the scratch names become equal', () {
      final Uint8List one = normalizeScratchPath(
        exe('ggYoxX', 'ii04hq'),
        'files/tool',
      )!;
      final Uint8List two = normalizeScratchPath(
        exe('4uVRRS', 'dbDu7R'),
        'files/tool',
      )!;
      expect(one, two);
      expect(
        latin1.decode(one),
        contains('rules_dart_compile_home.xxxxxx/xxxxxx/snapshot.aot'),
      );
      // The hash of each page of the image is that page's SHA-256.
      const hashes = 8192 + 4196 + 20 + 88;
      expect(
        one.sublist(hashes, hashes + 32),
        sha256.convert(one.sublist(8192, 8192 + 4096)).bytes,
      );
      expect(
        one.sublist(hashes + 32, hashes + 64),
        sha256.convert(one.sublist(8192 + 4096, 8192 + 4196)).bytes,
      );
    });

    // The shapes of the executables `dart compile exe` 3.14.2 wrote on hosted
    // macOS (run 47616181884: `kernel_launcher` and `test_runner`, arm64 and
    // x64; 6 to 8 MB each, so recorded here, not kept): the Mach-O header of
    // the snapshot image 4096-aligned (nothing else before it has the magic),
    // the scratch path inside the image's code, an embedded signature after the
    // code with no special slots, SHA-256 (type 2) over 4096-byte pages.
    for (final shape in const [
      (
        name: 'arm64 kernel_launcher',
        image: 4734976,
        path: 5907103,
        code: 1172224,
        sig: 9312,
      ),
      (
        name: 'arm64 test_runner',
        image: 4734976,
        path: 7417896,
        code: 2683024,
        sig: 21120,
      ),
      (
        name: 'x64 kernel_launcher',
        image: 5046272,
        path: 6181548,
        code: 1135376,
        sig: 9024,
      ),
      (
        name: 'x64 test_runner',
        image: 5046272,
        path: 7737490,
        code: 2691312,
        sig: 21184,
      ),
    ]) {
      test('the recorded 3.14.2 shape of ${shape.name} normalizes', () {
        Uint8List build(String a, String b) {
          final bytes = Uint8List(shape.image + shape.code + shape.sig);
          final image = ByteData.sublistView(bytes, shape.image)
            ..setUint32(0, 0xfeedfacf, Endian.little)
            ..setUint32(16, 1, Endian.little)
            ..setUint32(32, 0x1d, Endian.little)
            ..setUint32(36, 16, Endian.little)
            ..setUint32(40, shape.code, Endian.little)
            ..setUint32(44, shape.sig, Endian.little);
          final int sig = shape.code;
          image
            ..setUint32(sig, 0xfade0cc0)
            ..setUint32(sig + 4, shape.sig)
            ..setUint32(sig + 8, 1)
            ..setUint32(sig + 16, 20)
            ..setUint32(sig + 20, 0xfade0c02)
            ..setUint32(sig + 36, 88)
            ..setUint32(sig + 48, (shape.code + 4095) ~/ 4096)
            ..setUint32(sig + 52, shape.code)
            ..setUint8(sig + 56, 32)
            ..setUint8(sig + 57, 2)
            ..setUint8(sig + 59, 12);
          for (var i = 100; i < shape.code; i += 997) {
            bytes[shape.image + i] = i & 0xff;
          }
          final List<int> text =
              'rules_dart_compile_home.$a/$b/snapshot.aot'.codeUnits;
          bytes.setRange(shape.path, shape.path + text.length, text);
          return bytes;
        }

        final Uint8List one = normalizeScratchPath(
          build('ggYoxX', 'ii04hq'),
          shape.name,
        )!;
        final Uint8List two = normalizeScratchPath(
          build('4uVRRS', 'dbDu7R'),
          shape.name,
        )!;
        expect(one, two);
        // The last page holds the path: its recorded hash is its SHA-256.
        final int hashes = shape.image + shape.code + 20 + 88;
        final int last = (shape.code + 4095) ~/ 4096 - 1;
        expect(
          one.sublist(hashes + last * 32, hashes + last * 32 + 32),
          sha256
              .convert(
                one.sublist(
                  shape.image + last * 4096,
                  shape.image + shape.code,
                ),
              )
              .bytes,
        );
      });
    }

    test('a file without a scratch path is left alone', () {
      expect(normalizeScratchPath(Uint8List(64), 'files/tool'), isNull);
    });

    test('a scratch path with no signed snapshot image names the file', () {
      expect(
        () => normalizeScratchPath(
          exe('ggYoxX', 'ii04hq', signed: false),
          'files/kernel_launcher',
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains('files/kernel_launcher'), contains('offset')),
          ),
        ),
      );
      final plain = Uint8List.fromList(
        'xx rules_dart_compile_home.ggYoxX/ii04hq/ yy'.codeUnits,
      );
      expect(
        () => normalizeScratchPath(plain, 'files/test_runner'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('files/test_runner'),
          ),
        ),
      );
    });
  });
}

/// A file's text with the place of each floor site, at 0.28.3.
const _sample = <String, String>{
  'floor table':
      '{\n  "ai_rules_dart": {\n    "floor": "0.28.3",\n    "current": "0.28.3",\n'
      '    "resolved": "0.28.3",\n    "lifted_by": []\n  }\n}',
  'dependency table':
      '| `ai_rules_dart` (repo `rules_dart`) | 0.28.3 | symbols |',
  'architecture note': 'The Dart side comes from `ai_rules_dart` 0.28.3, which',
  'README floor sentence': 'Its floor is `ai_rules_dart` 0.28.3, released on',
  'README module table':
      '| Every app | `ai_rules_dart` 0.28.3 (repo_name `rules_dart`) | x |',
  'README override snippet':
      'bazel_dep(name = "ai_rules_dart", version = "0.28.3", repo_name = "r")',
};
