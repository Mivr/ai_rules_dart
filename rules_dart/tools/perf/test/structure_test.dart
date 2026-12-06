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
    // Checksums taken on the generator before Structure existed (main at 3e861cc3): the default is unchanged.
    test('writes the same bytes as before for the tiny profile', () {
      expect(_checksum(const AppProfile.tiny(), dir), '639:77d21583c33c7bc1');
    });

    test('writes the same bytes as before for a mid-size profile', () {
      expect(_checksum(_mid, dir), '6166:-2b' + 'a48e618fd1e13d');
    });
  });

  group('v3 (real)', () {
    final profile = _mid.withStructure(const Structure.v3());

    LibraryGraph graph(String name) {
      final plan = planApp(profile);
      for (final p in plan.packages) {
        writePackage(plan, p, dir.path);
      }
      return LibraryGraph.scan(
        '${dir.path}/${pkgDir(plan.pkg(name))}/lib',
        name,
      );
    }

    test('puts 42 percent of core_big and api_models in one SCC (measured on the files)', () {
      for (final n in [bigName, modelsName]) {
        final b = graph(n).biggestScc;
        expect(b.libraryShare, closeTo(0.42, 0.01), reason: n);
        expect(b.fileShare, closeTo(0.42, 0.01), reason: n);
      }
    });

    test('puts a quarter of a small package in one SCC', () {
      final plan = planApp(profile);
      for (final p in plan.packages) {
        writePackage(plan, p, dir.path);
      }
      final small = plan.packages.firstWhere(
        (p) => p.kind == PkgKind.small && p.files >= 100,
      );
      final b = LibraryGraph.scan(
        '${dir.path}/${pkgDir(small)}/lib',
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
      final other = Directory.systemTemp.createTempSync('structure2');
      addTearDown(() => other.deleteSync(recursive: true));
      expect(_checksum(profile, other), a);
      final third = Directory.systemTemp.createTempSync('structure3');
      addTearDown(() => third.deleteSync(recursive: true));
      expect(_checksum(profile.withSeed(7), third), isNot(a));
    });

    test('keeps the planned file count of every package', () {
      final plan = planApp(profile);
      for (final p in plan.packages) {
        writePackage(plan, p, dir.path);
        final n = Directory('${dir.path}/${pkgDir(p)}/lib')
            .listSync(recursive: true)
            .where((f) => f is File && f.path.endsWith('.dart'))
            .length;
        expect(n, p.files, reason: p.name);
      }
    });
  });
}
