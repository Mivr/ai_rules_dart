import 'dart:convert';
import 'dart:io';

import 'package:perf/src/library_graph.dart';
import 'package:perf/src/profile.dart';
import 'package:test/test.dart';

/// A mid-size profile: big enough that the shares are measurable, small enough to write in a second.
const _mid = AppProfile(
  files: 6100,
  modelsFiles: 1000,
  bigFiles: 2000,
  appFiles: 1500,
  appMainFiles: 15,
  featureModules: 12,
  modelImporters: 20,
  tests: 50,
  smallAverage: 40,
);

int _fnv(int h, List<int> bytes) {
  for (final b in bytes) {
    h ^= b;
    h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return h;
}

/// FNV-1a over every path and content of a written profile, sorted by path.
String _checksum(AppProfile profile, Directory dir) {
  final plan = planApp(profile);
  for (final p in plan.packages) {
    writePackage(plan, p, dir.path);
  }
  return _checksumOf(dir);
}

/// The checksum of a tree that is already written.
String _checksumOf(Directory dir) {
  final files = [
    for (final f in dir.listSync(recursive: true))
      if (f is File)
        f.path.substring(dir.path.length + 1).replaceAll('\\', '/'),
  ]..sort();
  var h = 0xcbf29ce484222325;
  for (final f in files) {
    h = _fnv(h, utf8.encode(f));
    h = _fnv(h, File('${dir.path}/$f').readAsBytesSync());
  }
  return '${files.length}:${h.toRadixString(16)}';
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('structure'));
  tearDown(() => dir.deleteSync(recursive: true));

  group('v1 (flat)', () {
    // Checksums taken on the generator before Structure and the names existed (main at 3e861cc3), retaken once for
    // the dropped unused meta import (#171) and the guarded g calls (#172): flat structure with the colliding names
    // (`--names=v1`) is otherwise unchanged. The default names are v2.
    test('writes the same bytes as before for the tiny profile', () {
      expect(
        _checksum(const AppProfile.tiny().withNames(NameStyle.colliding), dir),
        '639:-9f0c3f976809309',
      );
    });

    test('writes the same bytes as before for a mid-size profile', () {
      expect(
        _checksum(_mid.withNames(NameStyle.colliding), dir),
        '6166:-4f50e96169e68c97',
      );
    });

    test('writes other bytes with the default names', () {
      expect(
        _checksum(const AppProfile.tiny(), dir),
        isNot('639:-9f0c3f976809309'),
      );
    });
  });

  group('v3 (real)', () {
    final profile = _mid.withStructure(const Structure.v3());
    // The profile is written once and every structural test reads that tree: writing 6,100 files per test made
    // this test slow enough to time out on the Windows runners.
    late Directory shared;
    late AppPlan plan;

    setUpAll(() {
      shared = Directory.systemTemp.createTempSync('structure_v3');
      plan = planApp(profile);
      for (final p in plan.packages) {
        writePackage(plan, p, shared.path);
      }
    });
    tearDownAll(() => shared.deleteSync(recursive: true));

    LibraryGraph graph(String name) =>
        LibraryGraph.scan('${shared.path}/${pkgDir(plan.pkg(name))}/lib', name);

    test('puts 42 percent of core_big and api_models in one SCC (measured on the files)', () {
      for (final n in [bigName, modelsName]) {
        final b = graph(n).biggestScc;
        expect(b.libraryShare, closeTo(0.42, 0.01), reason: n);
        expect(b.fileShare, closeTo(0.42, 0.01), reason: n);
      }
    });

    test('puts a quarter of a small package in one SCC', () {
      final small = plan.packages.firstWhere(
        (p) => p.kind == PkgKind.small && p.files >= 100,
      );
      final b = LibraryGraph.scan(
        '${shared.path}/${pkgDir(small)}/lib',
        small.name,
      ).biggestScc;
      expect(b.libraryShare, closeTo(0.25, 0.03));
    });

    test(
      'has small cycles, a fan-out near 3.8 with a tail, exports and parts',
      () {
        final g = graph(bigName);
        final sizes = g.sccSizes;
        expect(sizes.where((s) => s >= 2 && s <= 4), isNotEmpty);
        expect(sizes.where((s) => s >= 5 && s <= 20), isNotEmpty);
        final f = g.fanOut;
        final mean = f.fold(0, (a, b) => a + b) / f.length;
        expect(mean, inInclusiveRange(3.3, 4.6));
        expect(f[(f.length * 0.9).floor()], inInclusiveRange(6, 12));
        expect(g.exporters / g.libraries.length, inInclusiveRange(0.015, 0.06));
        expect(g.parts / g.fileCount, closeTo(0.024, 0.006));
        expect(g.depth, inInclusiveRange(5, 20));
      },
    );

    test('is the same tree on every run, and another for another seed', () {
      final a = _checksum(profile, dir);
      expect(_checksumOf(shared), a);
      final third = Directory.systemTemp.createTempSync('structure3');
      addTearDown(() => third.deleteSync(recursive: true));
      expect(_checksum(profile.withSeed(7), third), isNot(a));
    });

    test('keeps the planned file count of every package', () {
      for (final p in plan.packages) {
        final n = Directory('${shared.path}/${pkgDir(p)}/lib')
            .listSync(recursive: true)
            .where((f) => f is File && f.path.endsWith('.dart'))
            .length;
        expect(n, p.files, reason: p.name);
      }
    });
  });

  group('every name a generated file uses is declared', () {
    /// The top-level classes and `int` functions of [text].
    Set<String> declaredIn(String text) => {
      for (final m in RegExp(
        r'^(?:class|int) (\w+)',
        multiLine: true,
      ).allMatches(text))
        m.group(1)!,
    };

    /// Writes [profile] and checks what a file names against what the packages declare (not a compile: it needs no
    /// SDK, and it is what the break of a hard-coded `C$j` under the v2 names needed).
    void check(AppProfile profile) {
      final plan = planApp(profile);
      // Windows paths use backslashes: compare the forward-slash form.
      String slash(String path) => path.replaceAll('\\', '/');
      final root = slash(dir.path);
      final texts = <String, String>{};
      final declared = <String, Set<String>>{};
      for (final p in plan.packages) {
        writePackage(plan, p, dir.path);
        final lib = Directory('${dir.path}/${pkgDir(p)}/lib');
        declared[p.name] = {};
        for (final f in lib.listSync(recursive: true)) {
          if (f is! File || !f.path.endsWith('.dart')) continue;
          final text = f.readAsStringSync();
          texts[slash(f.path)] = text;
          declared[p.name]!.addAll(declaredIn(text));
        }
      }
      final everywhere = {for (final d in declared.values) ...d};
      final v1Form = RegExp(r'\b[CgW]\d+\b');
      final helper = RegExp(r'\bu\d+_\d+\((\w+) o\)');
      final json = RegExp(r'^(\w+) _\$\w+FromJson', multiLine: true);
      final call = RegExp(r'\bd\d+\.(\w+)\(x\)');
      var checked = 0;
      for (final p in plan.packages) {
        final own = declared[p.name]!;
        for (final e in texts.entries) {
          if (!e.key.startsWith('$root/${pkgDir(p)}/lib/')) continue;
          final where = '${p.name}: ${e.key.substring(root.length)}';
          if (profile.names == NameStyle.unique) {
            expect(v1Form.hasMatch(e.value), isFalse, reason: where);
          }
          for (final m in helper.allMatches(e.value)) {
            expect(
              own,
              contains(m.group(1)),
              reason: '$where takes ${m.group(1)}',
            );
            checked++;
          }
          for (final m in json.allMatches(e.value)) {
            expect(
              own,
              contains(m.group(1)),
              reason: '$where reads ${m.group(1)}',
            );
            checked++;
          }
          for (final m in call.allMatches(e.value)) {
            expect(
              everywhere,
              contains(m.group(1)),
              reason: '$where calls ${m.group(1)}',
            );
            checked++;
          }
        }
      }
      expect(checked, greaterThan(100));
    }

    test('under the v2 names, flat', () => check(_mid));

    test('under the v2 names and the v3 structure', () {
      check(_mid.withStructure(const Structure.v3()));
    });

    test('under the v1 names and the v3 structure', () {
      check(
        _mid.withStructure(const Structure.v3()).withNames(NameStyle.colliding),
      );
    });
  });
}
