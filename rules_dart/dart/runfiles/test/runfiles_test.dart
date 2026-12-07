import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';

void main() {
  group('parseRepoMapping', () {
    test('empty content yields empty map', () {
      expect(Runfiles.parseRepoMapping(''), isEmpty);
    });

    test('single row with empty source (main module)', () {
      final Map<(String, String), String> m = Runfiles.parseRepoMapping(
        ',baz,baz+1.0\n',
      );
      expect(m, {('', 'baz'): 'baz+1.0'});
    });

    test('single row with non-empty source', () {
      final Map<(String, String), String> m = Runfiles.parseRepoMapping(
        'foo+,baz,baz+2.0\n',
      );
      expect(m, {('foo+', 'baz'): 'baz+2.0'});
    });

    test('multiple rows are all parsed', () {
      final Map<(String, String), String> m = Runfiles.parseRepoMapping(
        ',baz,baz+1.0\n'
        'foo+,baz,baz+2.0\n'
        ',foo,foo+\n',
      );
      expect(m, {
        ('', 'baz'): 'baz+1.0',
        ('foo+', 'baz'): 'baz+2.0',
        ('', 'foo'): 'foo+',
      });
    });

    test('blank lines are skipped', () {
      final Map<(String, String), String> m = Runfiles.parseRepoMapping(
        '\n,baz,baz+\n\n',
      );
      expect(m, {('', 'baz'): 'baz+'});
    });

    test('lines with wrong column count are skipped', () {
      final Map<(String, String), String> m = Runfiles.parseRepoMapping(
        'too,few\n'
        ',baz,baz+\n'
        'too,many,fields,here\n',
      );
      expect(m, {('', 'baz'): 'baz+'});
    });

    test('handles missing trailing newline', () {
      final Map<(String, String), String> m = Runfiles.parseRepoMapping(
        ',baz,baz+',
      );
      expect(m, {('', 'baz'): 'baz+'});
    });
  });

  group('rlocation with repo mapping', () {
    final mapping = {
      ('', 'baz'): 'baz+1.0',
      ('foo+', 'baz'): 'baz+2.0',
      ('', '_main'): '_main',
    };

    test('main-module lookup translates apparent → canonical', () {
      final r = Runfiles.fromState(
        directory: '/runfiles',
        repoMapping: mapping,
      );
      expect(
        r.rlocation('baz/templates/index.html'),
        '/runfiles/baz+1.0/templates/index.html',
      );
    });

    test('forRepo view resolves from a different source repo', () {
      final r = Runfiles.fromState(
        directory: '/runfiles',
        repoMapping: mapping,
      );
      final Runfiles libView = r.forRepo('foo+');
      expect(
        libView.rlocation('baz/templates/index.html'),
        '/runfiles/baz+2.0/templates/index.html',
      );
      // Original view unchanged.
      expect(
        r.rlocation('baz/templates/index.html'),
        '/runfiles/baz+1.0/templates/index.html',
      );
    });

    test('apparent name absent from mapping → path used verbatim', () {
      final r = Runfiles.fromState(
        directory: '/runfiles',
        repoMapping: mapping,
      );
      expect(r.rlocation('unknown/foo'), '/runfiles/unknown/foo');
    });

    test('empty mapping → all paths used verbatim', () {
      final r = Runfiles.fromState(directory: '/runfiles');
      expect(r.rlocation('baz/foo'), '/runfiles/baz/foo');
      expect(r.rlocation('_main/foo'), '/runfiles/_main/foo');
    });

    test('single-segment path (no slash) is handled', () {
      final r = Runfiles.fromState(
        directory: '/runfiles',
        repoMapping: mapping,
      );
      expect(r.rlocation('baz'), '/runfiles/baz+1.0');
      expect(r.rlocation('unknown'), '/runfiles/unknown');
    });

    test('sourceRepo override on rlocation wins over default', () {
      final r = Runfiles.fromState(
        directory: '/runfiles',
        repoMapping: mapping,
      );
      expect(
        r.rlocation('baz/foo', sourceRepo: 'foo+'),
        '/runfiles/baz+2.0/foo',
      );
    });

    test('defaultSourceRepo set via fromState is used when no override', () {
      final r = Runfiles.fromState(
        directory: '/runfiles',
        repoMapping: mapping,
        defaultSourceRepo: 'foo+',
      );
      expect(r.rlocation('baz/foo'), '/runfiles/baz+2.0/foo');
    });
  });

  group('rlocation manifest vs directory', () {
    test('manifest hit returns manifest-mapped path', () {
      final r = Runfiles.fromState(manifest: {'real/path': '/abs/real/path'});
      expect(r.rlocation('real/path'), '/abs/real/path');
    });

    test('manifest takes priority over directory when both present', () {
      final r = Runfiles.fromState(
        directory: '/dir',
        manifest: {'p': '/abs/p'},
      );
      expect(r.rlocation('p'), '/abs/p');
    });

    test('directory fallback when manifest miss', () {
      final r = Runfiles.fromState(
        directory: '/dir',
        manifest: {'other': '/abs/other'},
      );
      expect(r.rlocation('p'), '/dir/p');
    });

    test('manifest-only with miss and no directory throws', () {
      final r = Runfiles.fromState(manifest: {'other': '/abs/other'});
      expect(() => r.rlocation('p'), throwsStateError);
    });

    test('tryRlocation returns null where rlocation throws', () {
      final r = Runfiles.fromState(manifest: {'other': '/abs/other'});
      expect(r.tryRlocation('p'), isNull);
      expect(r.tryRlocation('other'), '/abs/other');
    });

    test('tryRlocation resolves under the directory', () {
      final r = Runfiles.fromState(directory: '/dir');
      expect(r.tryRlocation('p'), '/dir/p');
    });

    test('repo mapping is applied before manifest lookup', () {
      final r = Runfiles.fromState(
        manifest: {'baz+1.0/foo': '/abs/baz/foo'},
        repoMapping: {('', 'baz'): 'baz+1.0'},
      );
      expect(r.rlocation('baz/foo'), '/abs/baz/foo');
    });

    test('manifest directory prefix resolves files inside tree artifact', () {
      final r = Runfiles.fromState(
        directory: '/empty_runfiles',
        manifest: {'_main/pkg/tree': '/abs/out/pkg/tree'},
      );
      expect(
        r.rlocation('_main/pkg/tree/sub/file.txt'),
        '/abs/out/pkg/tree/sub/file.txt',
      );
    });
  });

  group('create() probing next to the executable', () {
    // `./bazel-bin/pkg/tool` reaches the binary through a symlink that the
    // next build in another configuration repoints. A Runfiles created
    // before that must still find its files afterwards.
    test('survives a symlink on the executable path being repointed', () async {
      final String sep = Platform.pathSeparator;
      final exeName = Platform.isWindows ? 'create_probe.exe' : 'create_probe';
      final Directory tmp = Directory.systemTemp.createTempSync(
        'runfiles_create',
      );
      final current = '${tmp.path}${sep}current';
      addTearDown(() {
        if (FileSystemEntity.isLinkSync(current)) Link(current).deleteSync();
        tmp.deleteSync(recursive: true);
      });

      // a/ holds the binary with its runfiles tree beside it; b/ is where
      // the symlink points after the "rebuild", and holds neither.
      final a = Directory('${tmp.path}${sep}a')..createSync();
      final b = Directory('${tmp.path}${sep}b')..createSync();
      File(Runfiles.create().rlocation('_main/dart/runfiles/$exeName'))
          .copySync('${a.path}$sep$exeName');
      File('${a.path}$sep$exeName.runfiles${sep}_main${sep}data.txt')
        ..createSync(recursive: true)
        ..writeAsStringSync('found');
      _pointLink(current, a.path);

      final Process process = await Process.start(
        '$current$sep$exeName',
        const [],
        environment: Map.of(Platform.environment)
          ..remove('RUNFILES_DIR')
          ..remove('RUNFILES_MANIFEST_FILE'),
        includeParentEnvironment: false,
      );
      addTearDown(process.kill);
      final Future<String> stderr = process.stderr
          .transform(utf8.decoder)
          .join();
      final StreamIterator<String> lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );

      if (!await lines.moveNext()) fail('probe exited: ${await stderr}');
      expect(lines.current, 'ready');

      _pointLink(current, b.path);
      await process.stdin.close();

      final rest = <String>[];
      while (await lines.moveNext()) {
        rest.add(lines.current);
      }
      expect(await process.exitCode, 0, reason: await stderr);
      expect(rest, ['found']);
    });

    test(
      'loads MANIFEST inside RUNFILES_DIR when RUNFILES_MANIFEST_FILE is unset',
      () async {
        final String sep = Platform.pathSeparator;
        final exeName = Platform.isWindows
            ? 'create_probe.exe'
            : 'create_probe';
        final Directory tmp = Directory.systemTemp.createTempSync(
          'runfiles_manifest_dir',
        );
        addTearDown(() => tmp.deleteSync(recursive: true));

        final String probeExe = Runfiles.create().rlocation(
          '_main/dart/runfiles/$exeName',
        );
        final skeleton = Directory('${tmp.path}${sep}skeleton.runfiles')
          ..createSync();
        final realData = File('${tmp.path}${sep}real_data.txt')
          ..writeAsStringSync('from-manifest');
        File('${skeleton.path}${sep}MANIFEST')
            .writeAsStringSync('_main/data.txt ${realData.path}\n');

        final Process process = await Process.start(
          probeExe,
          const [],
          environment: (Map.of(Platform.environment)
            ..['RUNFILES_DIR'] = skeleton.path
            ..remove('RUNFILES_MANIFEST_FILE')),
          includeParentEnvironment: false,
        );
        addTearDown(process.kill);
        await process.stdin.close();
        final List<String> out = await process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .toList();
        final String err = await process.stderr.transform(utf8.decoder).join();
        expect(await process.exitCode, 0, reason: err);
        expect(out, ['ready', 'from-manifest']);
      },
    );

    test(
      'reads a manifest line whose runfiles path has a space or a backslash',
      () async {
        final String sep = Platform.pathSeparator;
        final exeName = Platform.isWindows
            ? 'create_probe.exe'
            : 'create_probe';
        final Directory tmp = Directory.systemTemp.createTempSync(
          'runfiles_manifest_escapes',
        );
        addTearDown(() => tmp.deleteSync(recursive: true));

        final String probeExe = Runfiles.create().rlocation(
          '_main/dart/runfiles/$exeName',
        );
        // Bazel writes a runfiles path with a space, a newline or a backslash
        // as ` <path> <real path>`, with `\s`, `\n` and `\b` for them.
        final real = Directory('${tmp.path}${sep}real dir')..createSync();
        File('${real.path}${sep}data.txt').writeAsStringSync('plain');
        File('${real.path}${sep}two words.txt').writeAsStringSync('spaced');
        File('${real.path}${sep}back.txt').writeAsStringSync('backslash');
        // Bazel writes real paths with forward slashes, also on Windows; in
        // an escaped line a backslash would itself have to be written `\b`.
        final String fwd = real.path.replaceAll(r'\', '/');
        final manifest = File('${tmp.path}${sep}MANIFEST')
          ..writeAsStringSync(
            '_main/data.txt ${real.path}${sep}data.txt\n'
            ' _main/dir/two\\swords.txt $fwd/two words.txt\n'
            ' _main/dir/back\\bslash.txt $fwd/back.txt\n'
            'malformed-line-without-a-space\n',
          );

        final Process process = await Process.start(
          probeExe,
          const ['_main/dir/two words.txt', r'_main/dir/back\slash.txt'],
          environment: (Map.of(Platform.environment)
            ..['RUNFILES_MANIFEST_FILE'] = manifest.path
            ..remove('RUNFILES_DIR')),
          includeParentEnvironment: false,
        );
        addTearDown(process.kill);
        await process.stdin.close();
        final List<String> out = await process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .toList();
        final String err = await process.stderr.transform(utf8.decoder).join();
        expect(await process.exitCode, 0, reason: err);
        expect(out, ['ready', 'plain', 'spaced', 'backslash']);
      },
    );

    test(
      'kernel launcher propagates discovered runfiles to child VM',
      () async {
        final String sep = Platform.pathSeparator;
        final exeName = Platform.isWindows
            ? 'create_probe_kernel.exe'
            : 'create_probe_kernel';
        final Directory tmp = Directory.systemTemp.createTempSync(
          'runfiles_kernel_probe',
        );
        addTearDown(() => tmp.deleteSync(recursive: true));

        final r = Runfiles.create();
        final String kernelExe = r.rlocation('_main/dart/runfiles/$exeName');
        final String kernelConfig = r.rlocation(
          '_main/dart/runfiles/create_probe_kernel.kernel_launcher.json',
        );
        final configJson = jsonDecode(
          File(kernelConfig).readAsStringSync(),
        ) as Map<String, dynamic>;
        final String dartPath = r.rlocation(configJson['dart'] as String);
        final String dillPath = r.rlocation(configJson['dill'] as String);

        final binDir = Directory('${tmp.path}${sep}bin')..createSync();
        final stagedExe = '${binDir.path}$sep$exeName';
        File(kernelExe).copySync(stagedExe);
        final runfilesDir = Directory('$stagedExe.runfiles')..createSync();
        final realData = File('${tmp.path}${sep}real_data.txt')
          ..writeAsStringSync('from-kernel-manifest');
        final stagedConfig = File(
          '${tmp.path}${sep}staged.kernel_launcher.json',
        )..writeAsStringSync(jsonEncode(configJson));
        File('${runfilesDir.path}${sep}MANIFEST').writeAsStringSync(
          '_main/data.txt ${realData.path}\n'
          '_main/$exeName.kernel_launcher.json ${stagedConfig.path}\n'
          '${configJson['dart']} $dartPath\n'
          '${configJson['dill']} $dillPath\n',
        );

        final Process process = await Process.start(
          stagedExe,
          const [],
          workingDirectory: binDir.path,
          environment: Map.of(Platform.environment)
            ..remove('RUNFILES_DIR')
            ..remove('RUNFILES_MANIFEST_FILE')
            ..remove('RULES_DART_KERNEL_CONFIG'),
          includeParentEnvironment: false,
        );
        addTearDown(process.kill);
        await process.stdin.close();
        final List<String> out = await process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .toList();
        final String err = await process.stderr.transform(utf8.decoder).join();
        expect(await process.exitCode, 0, reason: err);
        expect(out, ['ready', 'from-kernel-manifest']);
      },
    );
  });
}

/// Points the directory symlink at [link] to [target], replacing any
/// existing one. Windows gets a junction — what Bazel makes `bazel-bin`
/// there, and creatable without symlink privilege.
void _pointLink(String link, String target) {
  if (FileSystemEntity.isLinkSync(link)) Link(link).deleteSync();
  if (!Platform.isWindows) {
    Link(link).createSync(target);
    return;
  }
  final ProcessResult result = Process.runSync('cmd', [
    '/c',
    'mklink',
    '/J',
    link,
    target,
  ]);
  if (result.exitCode != 0) {
    throw StateError('mklink /J $link $target failed: ${result.stderr}');
  }
}
