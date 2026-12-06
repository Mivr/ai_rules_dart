import 'dart:io';

import 'package:perf/src/profile.dart';
import 'package:test/test.dart';

void main() {
  group('the audited profile', () {
    final plan = planApp(const AppProfile());

    test('has the audit totals', () {
      expect(plan.totalFiles, 61000);
      expect(plan.totalTests, 500);
      expect(plan.pkg(modelsName).files, 10082);
      expect(plan.pkg(bigName).files, 20000);
      final app = plan.packages.where(
        (p) => p.kind == PkgKind.feature || p.kind == PkgKind.app,
      );
      expect(app.fold(0, (a, p) => a + p.files), 15000);
      expect(
        plan.packages.where((p) => p.kind == PkgKind.feature),
        hasLength(60),
      );
    });

    test(
      'has 56 importers of the barrel package, the big package among them',
      () {
        final importers = plan.modelImporters.map((p) => p.name).toList();
        expect(importers, hasLength(56));
        expect(importers, contains(bigName));
        expect(plan.pkg(modelsName).deps, isEmpty);
      },
    );

    test('has many small packages with a long tail', () {
      final smalls = plan.packages.where((p) => p.kind == PkgKind.small);
      final sizes = [for (final s in smalls) s.files]..sort();
      expect(smalls.length, inInclusiveRange(140, 170));
      expect(sizes.first, greaterThanOrEqualTo(3));
      expect(sizes.last, greaterThan(5 * sizes[sizes.length ~/ 2]));
    });

    test(
      'lists a package after everything it needs, plain Dart not on Flutter',
      () {
        final seen = <String>{};
        final byName = {for (final p in plan.packages) p.name: p};
        for (final p in plan.packages) {
          for (final d in p.deps) {
            expect(seen, contains(d), reason: '${p.name} needs $d first');
            if (!p.flutter) {
              expect(byName[d]!.flutter, isFalse, reason: '${p.name} -> $d');
            }
          }
          seen.add(p.name);
        }
      },
    );

    test('names every dependency once', () {
      for (final p in plan.packages) {
        expect(p.deps.toSet(), hasLength(p.deps.length), reason: p.name);
      }
    });

    test('is the same plan for a seed and another for another seed', () {
      String show(AppPlan x) => [
        for (final p in x.packages) '${p.name}:${p.files}:${p.deps.join(',')}',
      ].join(' ');
      expect(show(planApp(const AppProfile())), show(plan));
      expect(show(planApp(const AppProfile(seed: 3))), isNot(show(plan)));
    });

    test(
      'splits every package into hand-written, generated and extra files',
      () {
        for (final p in plan.packages) {
          final s = p.split;
          expect(s.main + s.generated + s.extra + 1, p.files, reason: p.name);
          expect(s.extra, inInclusiveRange(0, 1), reason: p.name);
        }
      },
    );
  });

  group('splitWeighted', () {
    test('sums exactly and keeps the minimum', () {
      final parts = splitWeighted(1000, [1, 2, 3, 0.5, 10], min: 5);
      expect(parts.fold(0, (a, b) => a + b), 1000);
      expect(parts.every((n) => n >= 5), isTrue);
    });

    test('rejects a total that cannot hold the minimums', () {
      expect(() => splitWeighted(9, [1, 1, 1], min: 4), throwsArgumentError);
    });
  });

  group('the files', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('app61k'));
    tearDown(() => dir.deleteSync(recursive: true));

    List<File> dartFiles(String root) => [
      for (final f in Directory(root).listSync(recursive: true))
        if (f is File && f.path.endsWith('.dart')) f,
    ];

    test('write the planned number of .dart files and the targets', () {
      final lock = File('${dir.path}/lock')..writeAsStringSync('packages:\n');
      final plan = planApp(const AppProfile.tiny());
      final out = '${dir.path}/ws';
      writeApp(plan, out, '/repo', lock: lock.path);
      expect(dartFiles(out), hasLength(610));
      expect(
        dartFiles(out).where(
          (f) =>
              f.path.replaceAll('\\', '/').contains('/tests/') &&
              f.path.endsWith('_test.dart'),
        ),
        hasLength(20),
      );
      expect(
        dartFiles(out).where((f) => f.path.endsWith('.g.dart')).length,
        plan.packages.fold(0, (a, p) => a + p.split.generated),
      );
      final models = File('$out/pkgs/$modelsName/BUILD.bazel')
          .readAsStringSync();
      expect(models, contains('dart_library('));
      expect(models, contains('glob(["lib/**/*.dart"])'));
      final feat = File('$out/features/feat00/BUILD.bazel').readAsStringSync();
      expect(feat, contains('flutter_library('));
      final tests = File('$out/features/feat00/tests/BUILD.bazel')
          .readAsStringSync();
      expect(tests, contains('@deps//:flutter_test'));
      expect(
        RegExp('flutter_test\\(').allMatches(tests).length,
        plan.pkg('feat00').tests,
      );
      expect(
        File('$out/app/BUILD.bazel').readAsStringSync(),
        contains('flutter_application('),
      );
      expect(
        File('$out/MODULE.bazel').readAsStringSync(),
        contains('flutter.pub(name = "deps"'),
      );
    });

    test('write the barrel the importers call through', () {
      final plan = planApp(const AppProfile.tiny());
      final lock = File('${dir.path}/lock')..writeAsStringSync('x');
      writeApp(plan, '${dir.path}/ws', '/repo', lock: lock.path);
      final barrel = File(
        '${dir.path}/ws/pkgs/$modelsName/lib/$modelsName.dart',
      ).readAsStringSync();
      final p = plan.pkg(modelsName);
      expect(
        RegExp('^export ', multiLine: true).allMatches(barrel).length,
        p.split.main,
        reason: 'the barrel package exports every hand-written file',
      );
      final importer = plan.modelImporters.first;
      final first = File(
        '${dir.path}/ws/${pkgDir(importer)}/lib/src/d0/f0.dart',
      ).readAsStringSync();
      expect(first, contains("import 'package:$modelsName/$modelsName.dart'"));
    });

    test('are the same bytes for a seed', () {
      final lock = File('${dir.path}/lock')..writeAsStringSync('x');
      final plan = planApp(const AppProfile.tiny());
      writeApp(plan, '${dir.path}/a', '/repo', lock: lock.path);
      writeApp(plan, '${dir.path}/b', '/repo', lock: lock.path);
      final a = dartFiles('${dir.path}/a')
        ..sort((x, y) => x.path.compareTo(y.path));
      final b = dartFiles('${dir.path}/b')
        ..sort((x, y) => x.path.compareTo(y.path));
      expect(a.length, b.length);
      for (var i = 0; i < a.length; i++) {
        expect(a[i].readAsStringSync(), b[i].readAsStringSync());
      }
    });

    test('keep a generated companion next to its owner, as a part', () {
      final plan = planApp(const AppProfile.tiny());
      final pkg = plan.pkg(modelsName);
      expect(mainSource(plan, pkg, 9), contains("part 'f9.g.dart';"));
      expect(generatedSource(plan, pkg, 9), contains("part of 'f9.dart';"));
      expect(mainSource(plan, pkg, 8), isNot(contains('part ')));
    });
  });

  test('importsOf is a tree: every file imports earlier ones only', () {
    for (var m = 0; m < 5000; m++) {
      for (final j in importsOf(m)) {
        expect(j, lessThan(m));
      }
    }
  });

  group('names', () {
    final v1 = planApp(const AppProfile().withNames(NameStyle.colliding));
    final v2 = planApp(const AppProfile());

    /// The top-level classes and functions a package's hand-written files
    /// declare.
    Set<String> declared(AppPlan plan, PkgPlan pkg) => {
      for (var m = 0; m < pkg.split.main; m++) plan.cls(pkg, m),
      for (var m = 0; m < pkg.split.main; m++) plan.fn(pkg, m),
    };

    test('v1 is the colliding names of the first profile, and its own dir', () {
      final pkg = v1.pkg(modelsName);
      expect(v1.cls(pkg, 5), 'C5');
      expect(v1.fn(pkg, 5), 'g5');
      expect(v1.widget(pkg, 7), 'W7');
      expect(mainSource(v1, pkg, 9), contains('class C9 {'));
      expect(generatedSource(v1, pkg, 9), contains('C9 _\$C9FromJson('));
      expect(v1.profile.name, 'app61000-s61');
      expect(v2.profile.name, 'app61000-s61-n2');
    });

    test('v2 never repeats a name inside a package', () {
      for (final pkg in v2.packages) {
        final names = [
          for (var m = 0; m < pkg.split.main; m++) v2.cls(pkg, m),
          for (var m = 0; m < pkg.split.main; m++) v2.fn(pkg, m),
        ];
        expect(names.toSet(), hasLength(names.length), reason: pkg.name);
      }
    });

    test('v2 shares only pool names, a few per package, between packages', () {
      final pool = sharedNamePool.take(60).toSet();
      var shared = 0;
      for (final pkg in v2.packages) {
        final s = v2.sharedNames(pkg);
        expect(pool, containsAll(s.values), reason: pkg.name);
        expect(s.values.toSet(), hasLength(s.length), reason: pkg.name);
        shared += s.length;
      }
      expect(shared, greaterThan(100));
      // The models package and an importer share names, and nothing else
      // they declare (the tags differ), so a lookup of `C5` meets one library.
      final a = declared(v2, v2.pkg(modelsName));
      final b = declared(v2, v2.pkg(v2.modelImporters[1].name));
      final common = a.intersection(b);
      expect(common, isNotEmpty);
      expect(
        common.every((n) => pool.contains(n) || pool.any((p) => n.startsWith(p[0].toLowerCase() + p.substring(1)))),
        isTrue,
        reason: '$common',
      );
    });

    test('v2 with a rate of 0 shares nothing, and one seed is one answer', () {
      final none = planApp(const AppProfile().withNames(NameStyle.unique, rate: 0));
      for (final pkg in none.packages) {
        expect(none.sharedNames(pkg), isEmpty);
      }
      final again = planApp(const AppProfile());
      for (final pkg in v2.packages) {
        expect(again.sharedNames(again.pkg(pkg.name)), v2.sharedNames(pkg));
      }
    });

    test('an importer calls the function the barrel package declares', () {
      final importer = v2.modelImporters[1];
      final src = mainSource(v2, importer, 0);
      for (final e in callable(v2.pkg(modelsName))) {
        expect(src, contains('.${v2.fn(v2.pkg(modelsName), e)}(x)'));
      }
    });
  });
}
