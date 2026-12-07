/// A generated Flutter workspace shaped like the audited 61k-file app, not
/// like the uniform layered graph of `generate.dart`.
///
/// Facts of the audit (`docs/scale-audit.md`) the profile reproduces, and what
/// it only guesses, are in the perf tier doc. In short: the totals (about
/// 61,000 `.dart` files, a 15k-file Flutter app in feature modules, one
/// 20k-file package, one 10,082-file package behind a barrel with 56
/// importers, about 500 widget tests) come from the audit; the long tail of
/// small packages, the file bodies, the import shape inside a package and the
/// pub dependency set are guesses.
library;

import 'dart:io';
import 'dart:math';

import 'structure.dart';

export 'structure.dart' show PkgShape, Structure;

/// The kinds of package the profile writes.
enum PkgKind {
  /// The package behind the barrel that dozens of packages import.
  models,

  /// The one very large package.
  big,

  /// One of many small packages.
  small,

  /// A feature module of the Flutter app: a library and its widget tests.
  feature,

  /// The application package at the top.
  app,
}

/// How the top-level names of the generated files are chosen.
enum NameStyle {
  /// Every package declares `C0..Cn`, `g0..gn` and `W0..Wn`: the same names in
  /// all of them. It is the first version of the profile, kept so its
  /// numbers can be reproduced; a dependant resolves the names it looks up to
  /// every library that declares one, so every package "uses" the first
  /// libraries of every other.
  colliding,

  /// A package's names carry a tag of the package (`Ca3_5`, `ga3_5`), except
  /// for the share of files that take a common name (`Config`, `Logger`)
  /// from [sharedNamePool], as real packages do.
  unique,
}

/// Common Dart class names a share of the files declare, one file per name
/// and package. None is a name `package:flutter/widgets.dart` exports.
const sharedNamePool = [
  'Config',
  'Options',
  'Settings',
  'Logger',
  'Item',
  'Entry',
  'User',
  'Account',
  'Session',
  'Token',
  'Profile',
  'Event',
  'Handler',
  'Request',
  'Response',
  'Repository',
  'Service',
  'Store',
  'Cache',
  'Policy',
  'Rule',
  'Query',
  'Payload',
  'Message',
  'Channel',
  'Task',
  'Job',
  'Command',
  'Failure',
  'Success',
  'Status',
  'Level',
  'Mode',
  'Kind',
  'Tag',
  'Label',
  'Product',
  'Cart',
  'Invoice',
  'Customer',
  'Address',
  'Contact',
  'Device',
  'Sensor',
  'Reading',
  'Metric',
  'Report',
  'Template',
  'Document',
  'Folder',
  'Version',
  'Release',
  'Build',
  'Target',
  'Source',
  'Schedule',
  'Ticket',
  'Quota',
  'Inventory',
  'Shipment',
];

/// The knobs of the profile. The defaults are the audited app.
final class AppProfile {
  /// A profile; every count is of `.dart` files unless it says otherwise.
  const AppProfile({
    this.seed = 61,
    this.files = 61000,
    this.modelsFiles = 10082,
    this.bigFiles = 20000,
    this.appFiles = 15000,
    this.appMainFiles = 150,
    this.featureModules = 60,
    this.modelImporters = 56,
    this.tests = 500,
    this.smallAverage = 100,
    this.filesPerDir = 50,
    this.structure = const Structure.v1(),
    this.names = NameStyle.unique,
    this.sharedRate = 0.05,
    this.sharedPool = 60,
  });

  /// A profile 100 times smaller, for tests of the generator.
  const AppProfile.tiny()
    : seed = 7,
      files = 610,
      modelsFiles = 100,
      bigFiles = 200,
      appFiles = 150,
      appMainFiles = 5,
      featureModules = 6,
      modelImporters = 8,
      tests = 20,
      smallAverage = 10,
      filesPerDir = 20,
      structure = const Structure.v1(),
      names = NameStyle.unique,
      sharedRate = 0.05,
      sharedPool = 12;

  /// This profile with another seed.
  AppProfile withSeed(int seed) => AppProfile(
    seed: seed,
    files: files,
    modelsFiles: modelsFiles,
    bigFiles: bigFiles,
    appFiles: appFiles,
    appMainFiles: appMainFiles,
    featureModules: featureModules,
    modelImporters: modelImporters,
    tests: tests,
    smallAverage: smallAverage,
    filesPerDir: filesPerDir,
    structure: structure,
    names: names,
    sharedRate: sharedRate,
    sharedPool: sharedPool,
  );

  /// This profile with another import structure (see [Structure]).
  AppProfile withStructure(Structure structure) => AppProfile(
    seed: seed,
    files: files,
    modelsFiles: modelsFiles,
    bigFiles: bigFiles,
    appFiles: appFiles,
    appMainFiles: appMainFiles,
    featureModules: featureModules,
    modelImporters: modelImporters,
    tests: tests,
    smallAverage: smallAverage,
    filesPerDir: filesPerDir,
    structure: structure,
    names: names,
    sharedRate: sharedRate,
    sharedPool: sharedPool,
  );

  /// This profile with other naming knobs.
  AppProfile withNames(NameStyle names, {double? rate, int? pool}) =>
      AppProfile(
        seed: seed,
        files: files,
        modelsFiles: modelsFiles,
        bigFiles: bigFiles,
        appFiles: appFiles,
        appMainFiles: appMainFiles,
        featureModules: featureModules,
        modelImporters: modelImporters,
        tests: tests,
        smallAverage: smallAverage,
        filesPerDir: filesPerDir,
        structure: structure,
        names: names,
        sharedRate: rate ?? sharedRate,
        sharedPool: pool ?? sharedPool,
      );

  /// Seeds every random choice: one seed, one workspace, byte for byte.
  final int seed;

  /// All `.dart` files of the workspace, tests and generated files included.
  final int files;

  /// Files of the `api_models` package (the audit's barrel workspace has
  /// 10,082).
  final int modelsFiles;

  /// Files of the one big package (the audit's large package edit: 20k).
  final int bigFiles;

  /// Files of the Flutter app: its feature modules and the app package (the
  /// audit's dev-loop app: 15k).
  final int appFiles;

  /// Of [appFiles], the files of the application package itself.
  final int appMainFiles;

  /// Feature modules the app is split into.
  final int featureModules;

  /// Packages that depend on `api_models` and call into it (the audit: 56).
  final int modelImporters;

  /// `flutter_test` tests, spread over the feature modules (the audit: 500).
  /// They are in [files].
  final int tests;

  /// Average files of a small package.
  final int smallAverage;

  /// Source files per directory.
  final int filesPerDir;

  /// How the imports of a package are shaped: the v1 tree (the default) or the cycles, fan-out and re-exports of
  /// real packages (v3).
  final Structure structure;

  /// How top-level names are chosen (see [NameStyle]).
  final NameStyle names;

  /// With [NameStyle.unique], the share of a package's files that take a
  /// common name from [sharedNamePool] instead of a tagged one. A guess: the
  /// audit does not say how often two packages declare the same name.
  final double sharedRate;

  /// With [NameStyle.unique], how many names of [sharedNamePool] are used, at
  /// most one file of a package each: so a package of tens of thousands of
  /// files shares at most this many names, however high [sharedRate] is.
  final int sharedPool;

  /// Files left for the small packages.
  int get smallFiles => files - modelsFiles - bigFiles - appFiles - tests;

  /// The workspace directory name.
  String get name =>
      'app$files-s$seed${names == NameStyle.colliding ? '' : '-n2'}'
      '${structure.version == 1 ? '' : '-v${structure.version}-${(stableHash(structure.tag) % 0xFFFFFF).toRadixString(16)}'}';
}

/// One package of the plan.
final class PkgPlan {
  /// A package.
  PkgPlan({
    required this.name,
    required this.kind,
    required this.files,
    required this.flutter,
    required this.deps,
    this.tests = 0,
    this.partEvery = 10,
  });

  /// The package and Bazel target name, and its directory below `pkgs/`.
  final String name;

  /// What it is.
  final PkgKind kind;

  /// Its `.dart` files under `lib/`, generated ones included (tests are
  /// counted apart).
  final int files;

  /// A `flutter_library` (it may use widgets) or a `dart_library`.
  final bool flutter;

  /// The workspace packages it depends on, by name.
  final List<String> deps;

  /// Widget tests it holds.
  final int tests;

  /// One generated `part` companion per this many hand-written files (the v1 shape: 10).
  final int partEvery;

  /// Whether hand-written file [m] has a generated companion.
  bool hasPart(int m) => m % partEvery == partEvery - 1;

  /// The files that are written by hand, the generated companions, and one
  /// extra plain file when the count needs it. One file of [files] is the
  /// barrel (`<name>.dart`) or, for the application, `main.dart`.
  ({int main, int generated, int extra}) get split {
    final lib = files - 1;
    var main = lib * partEvery ~/ (partEvery + 1);
    while (main + main ~/ partEvery < lib) {
      main++;
    }
    while (main + main ~/ partEvery > lib) {
      main--;
    }
    return (
      main: main,
      generated: main ~/ partEvery,
      extra: lib - main - main ~/ partEvery,
    );
  }

  /// Whether the package imports `api_models`.
  bool get importsModels => deps.contains(modelsName);
}

/// The name of the barrel package.
const modelsName = 'api_models';

/// The name of the big package.
const bigName = 'core_big';

/// The pub packages of the lock some files use (all plain Dart).
const pubUses = ['collection', 'meta', 'path', 'equatable'];

/// The whole plan: packages in dependency order.
final class AppPlan {
  /// A plan of [profile].
  AppPlan(this.profile, this.packages);

  /// The profile.
  final AppProfile profile;

  /// Packages in dependency order: a package follows everything it needs.
  final List<PkgPlan> packages;

  /// The package named [name].
  PkgPlan pkg(String name) => packages.firstWhere((p) => p.name == name);

  final Map<String, Map<int, String>> _shared = {};

  /// The files of [p] that take a common name, by main file index: each
  /// chosen at random with probability `sharedRate`, from the pool names the
  /// package has not used yet. One seed gives one answer.
  Map<int, String> sharedNames(PkgPlan p) => _shared[p.name] ??= () {
    final out = <int, String>{};
    if (profile.names == NameStyle.colliding || profile.sharedRate <= 0) {
      return out;
    }
    final pool = sharedNamePool.take(profile.sharedPool).toList();
    var h = profile.seed;
    for (final c in p.name.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    final r = Random(h);
    final used = <String>{};
    for (var m = 0; m < p.split.main && used.length < pool.length; m++) {
      if (r.nextDouble() >= profile.sharedRate) continue;
      final pick = pool[r.nextInt(pool.length)];
      if (used.add(pick)) out[m] = pick;
    }
    return out;
  }();

  String _tag(PkgPlan p) => packages.indexOf(p).toRadixString(36);

  /// The class of main file [m] of [p].
  String cls(PkgPlan p, int m) => switch (profile.names) {
    NameStyle.colliding => 'C$m',
    NameStyle.unique => sharedNames(p)[m] ?? 'C${_tag(p)}_$m',
  };

  /// The plain function of main file [m] of [p].
  String fn(PkgPlan p, int m) {
    if (profile.names == NameStyle.colliding) return 'g$m';
    final shared = sharedNames(p)[m];
    if (shared == null) return 'g${_tag(p)}_$m';
    return '${shared[0].toLowerCase()}${shared.substring(1)}Of';
  }

  /// The widget of main file [m] of [p] (never a shared name).
  String widget(PkgPlan p, int m) => switch (profile.names) {
    NameStyle.colliding => 'W$m',
    NameStyle.unique => 'W${_tag(p)}_$m',
  };

  /// All source files, tests included.
  int get totalFiles => packages.fold(0, (a, p) => a + p.files + p.tests);

  /// The packages that import the barrel package.
  List<PkgPlan> get modelImporters =>
      packages.where((p) => p.importsModels).toList();

  /// The test count over all packages.
  int get totalTests => packages.fold(0, (a, p) => a + p.tests);
}

/// Splits [total] over [n] parts of at least [min], by [weights] (any
/// positive numbers); the sum is exact.
List<int> splitWeighted(int total, List<double> weights, {int min = 1}) {
  final n = weights.length;
  if (total < n * min) {
    throw ArgumentError('$total files cannot make $n parts of $min or more');
  }
  final sum = weights.fold(0.0, (a, w) => a + w);
  final spare = total - n * min;
  final parts = [for (final w in weights) min + (spare * w / sum).floor()];
  var left = total - parts.fold(0, (a, b) => a + b);
  // The rounding leftover goes one file at a time to the largest parts.
  final order = [for (var i = 0; i < n; i++) i]
    ..sort(
      (a, b) => parts[b].compareTo(parts[a]) == 0
          ? a.compareTo(b)
          : parts[b].compareTo(parts[a]),
    );
  for (var k = 0; left > 0; k = (k + 1) % n) {
    parts[order[k]]++;
    left--;
  }
  return parts;
}

/// Plans [p]: sizes, kinds and dependencies of every package.
AppPlan planApp(AppProfile p) {
  if (p.smallFiles < p.smallAverage) {
    throw ArgumentError(
      'the profile leaves ${p.smallFiles} files for small '
      'packages',
    );
  }
  final r = Random(p.seed);
  final packages = <PkgPlan>[
    PkgPlan(
      name: modelsName,
      kind: PkgKind.models,
      files: p.modelsFiles,
      flutter: false,
      deps: const [],
      partEvery: p.structure.partEvery,
    ),
  ];
  final nSmall = max(1, (p.smallFiles / p.smallAverage).round());
  // A long tail: a few packages of hundreds of files, most of tens.
  final smallSizes = splitWeighted(p.smallFiles, [
    for (var i = 0; i < nSmall; i++) 1 / pow(0.04 + 0.96 * r.nextDouble(), 0.9),
  ], min: 3);
  final smalls = <PkgPlan>[];
  for (var i = 0; i < nSmall; i++) {
    final flutter = i % 3 == 2;
    // Earlier small packages, of the same or the plain Dart kind.
    final pool = [
      for (final s in smalls)
        if (flutter || !s.flutter) s.name,
    ];
    final deps = <String>{};
    final want = i == 0 ? 0 : min(pool.length, 1 + r.nextInt(3));
    while (deps.length < want) {
      deps.add(pool[r.nextInt(pool.length)]);
    }
    smalls.add(
      PkgPlan(
        name: 'lib${i.toString().padLeft(3, '0')}',
        kind: PkgKind.small,
        files: smallSizes[i],
        flutter: flutter,
        deps: deps.toList()..sort(),
        partEvery: p.structure.partEvery,
      ),
    );
  }
  final big = PkgPlan(
    name: bigName,
    kind: PkgKind.big,
    files: p.bigFiles,
    flutter: false,
    deps: const [modelsName],
    partEvery: p.structure.partEvery,
  );
  final featureFiles = splitWeighted(p.appFiles - p.appMainFiles, [
    for (var i = 0; i < p.featureModules; i++) 0.5 + r.nextDouble(),
  ], min: 10);
  final testCounts = splitWeighted(p.tests, [
    for (var i = 0; i < p.featureModules; i++) 0.5 + r.nextDouble(),
  ], min: p.tests >= p.featureModules ? 1 : 0);
  final features = <PkgPlan>[];
  for (var i = 0; i < p.featureModules; i++) {
    final deps = <String>{bigName};
    final take = min(smalls.length, 2 + r.nextInt(3));
    while (deps.length < take + 1) {
      deps.add(smalls[r.nextInt(smalls.length)].name);
    }
    features.add(
      PkgPlan(
        name: 'feat${i.toString().padLeft(2, '0')}',
        kind: PkgKind.feature,
        files: featureFiles[i],
        flutter: true,
        deps: deps.toList()..sort(),
        tests: testCounts[i],
        partEvery: p.structure.partEvery,
      ),
    );
  }
  // The barrel package's importers: the big package, then every few-th small
  // package and feature module, then any that are left, until there are
  // `modelImporters` of them.
  final others = <PkgPlan>[...smalls, ...features];
  if (p.modelImporters > others.length + 1) {
    throw ArgumentError(
      '${p.modelImporters} importers need that many packages; the profile '
      'has ${others.length + 1}',
    );
  }
  final importers = <String>{bigName};
  final stride = max(1, others.length ~/ max(1, p.modelImporters - 1));
  for (var i = 0; i < others.length; i += stride) {
    if (importers.length < p.modelImporters) importers.add(others[i].name);
  }
  for (final o in others) {
    if (importers.length < p.modelImporters) importers.add(o.name);
  }
  PkgPlan withModels(PkgPlan x) => importers.contains(x.name)
      ? PkgPlan(
          name: x.name,
          kind: x.kind,
          files: x.files,
          flutter: x.flutter,
          deps: {...x.deps, modelsName}.toList()..sort(),
          tests: x.tests,
          partEvery: x.partEvery,
        )
      : x;
  final app = PkgPlan(
    name: 'app',
    kind: PkgKind.app,
    files: p.appMainFiles,
    flutter: true,
    deps: [for (final f in features) f.name],
    partEvery: p.structure.partEvery,
  );
  return AppPlan(p, [
    packages.first,
    ...smalls.map(withModels),
    withModels(big),
    ...features.map(withModels),
    app,
  ]);
}

/// The directory of a package, relative to the workspace.
String pkgDir(PkgPlan p) => switch (p.kind) {
  PkgKind.feature => 'features/${p.name}',
  PkgKind.app => 'app',
  _ => 'pkgs/${p.name}',
};

/// The Bazel label of a package.
String pkgLabel(PkgPlan p) => '//${pkgDir(p)}:${p.name}';

/// The path of main file [m] of a package, below its `lib/`.
String mainPath(AppProfile p, int m) => 'src/d${m ~/ p.filesPerDir}/f$m.dart';

/// The path of the generated companion of main file [m].
String generatedPath(AppProfile p, int m) =>
    'src/d${m ~/ p.filesPerDir}/f$m.g.dart';

/// Whether main file [m] of [p] is exported by the package's barrel: all of a
/// barrel package's files, a tenth (and its widgets) of the others'.
bool exported(PkgPlan p, int m) =>
    p.kind == PkgKind.models || m % 10 == 0 || (p.flutter && m % 5 == 2);

/// The main files of [p] that [exported] and that hold a plain function the
/// importers call (not a generated file's owner).
List<int> callable(PkgPlan p, {int count = 3}) {
  final out = <int>[];
  for (var m = 0; m < p.split.main && out.length < count; m++) {
    if (exported(p, m) && !p.hasPart(m)) out.add(m);
  }
  return out;
}

/// The two earlier files main file [m] imports (a tree, so import chains stay
/// about `log2(files)` deep).
List<int> importsOf(int m) => [
  if (m > 0) m ~/ 2,
  if (m > 3 && (m * 7 + 3) % m != m ~/ 2) (m * 7 + 3) % m,
];

String _rel(AppProfile p, int from, int to) {
  final df = from ~/ p.filesPerDir;
  final dt = to ~/ p.filesPerDir;
  return df == dt ? 'f$to.dart' : '../d$dt/f$to.dart';
}

final _shapes = Expando<PkgShape>();

/// The structure of [pkg] beyond the v1 tree under the profile of [plan]; null for v1.
PkgShape? shapeOf(AppPlan plan, PkgPlan pkg) {
  final s = plan.profile.structure;
  if (s.version == 1) return null;
  return _shapes[pkg] ??= PkgShape.plan(
    structure: s,
    seed: plan.profile.seed,
    name: pkg.name,
    n: pkg.split.main,
    big: pkg.kind == PkgKind.big || pkg.kind == PkgKind.models,
    filesPerDir: plan.profile.filesPerDir,
    baseImports: importsOf,
  );
}

/// The source of main file [m] of [pkg], with the packages it calls into.
String mainSource(AppPlan plan, PkgPlan pkg, int m) {
  final p = plan.profile;
  final b = StringBuffer();
  final cn = plan.cls(pkg, m);
  final fnName = plan.fn(pkg, m);
  final wn = plan.widget(pkg, m);
  final hasGen = pkg.hasPart(m);
  final widget = pkg.flutter && m % 5 == 2;
  final usePub = m % 25 == 0;
  final equatable = usePub && m % 50 == 0;
  if (widget) b.writeln("import 'package:flutter/widgets.dart';");
  if (usePub) {
    b
      ..writeln("import 'package:collection/collection.dart';")
      ..writeln("import 'package:path/path.dart' as p;");
    // @immutable needs meta; a class that extends Equatable has none
    if (equatable) {
      b.writeln("import 'package:equatable/equatable.dart';");
    } else {
      b.writeln("import 'package:meta/meta.dart';");
    }
  }
  final callDeps = <String>[];
  if (m == 0) {
    var k = 0;
    for (final d in pkg.deps) {
      final dp = plan.pkg(d);
      b.writeln("import 'package:$d/$d.dart' as d$k;");
      for (final e in callable(dp)) {
        callDeps.add('d$k.${plan.fn(dp, e)}(x)');
      }
      k++;
    }
  }
  final imports = importsOf(m);
  for (final j in imports) {
    b.writeln("import '${_rel(p, m, j)}';");
  }
  final shape = shapeOf(plan, pkg);
  final extras = shape?.extraOf(m) ?? const <int>[];
  for (final j in extras) {
    b.writeln("import '${_rel(p, m, j)}';");
  }
  final reexport = shape?.exports[m];
  if (reexport != null) b.writeln("export '${_rel(p, m, reexport)}';");
  if (hasGen) b.writeln("\npart 'f$m.g.dart';");
  b
    ..writeln()
    ..writeln('/// Model $m of ${pkg.name}.')
    ..writeln(usePub && !equatable ? '@immutable' : '');
  if (equatable) {
    b
      ..writeln('class $cn extends Equatable {')
      ..writeln('  const $cn(this.v);')
      ..writeln()
      ..writeln('  @override')
      ..writeln('  List<Object?> get props => [v];');
  } else {
    b
      ..writeln('class $cn {')
      ..writeln('  const $cn(this.v);');
  }
  b
    ..writeln()
    ..writeln('  /// The value.')
    ..writeln('  final int v;')
    ..writeln()
    ..writeln('  /// The tag.')
    ..writeln('  int get tag => v ^ $m;')
    ..writeln()
    ..writeln('  /// Computes.')
    ..writeln('  int body(int x) {')
    ..writeln('    final y = x * ${m % 17 + 1} + v;')
    ..writeln('    return y.isEven ? y ~/ 2 : y + ${m % 13};')
    ..writeln('  }');
  if (hasGen) {
    b
      ..writeln()
      ..writeln('  /// Reads from JSON.')
      ..writeln('  factory $cn.fromJson(Map<String, Object?> json) =>')
      ..writeln('      _\$${cn}FromJson(json);')
      ..writeln()
      ..writeln('  /// Writes JSON.')
      ..writeln('  Map<String, Object?> toJson() => _\$${cn}ToJson(this);');
  }
  b
    ..writeln('}')
    ..writeln()
    ..writeln('/// Function $m.')
    ..write('int $fnName(int x) => const $cn($m).body(x)');
  for (final j in imports) {
    // Named, never run: a call here would make every g exponential in the
    // depth of the import tree (a widget test calls g).
    b.write(' + (x < 0 ? ${plan.fn(pkg, j)}(x) : 0)');
  }
  for (final c in callDeps) {
    b.write(' + $c');
  }
  if (usePub) {
    b.write(
      ' + (const ListEquality<int>().equals([x], [x]) ? p.join("a", "b").length : 0)',
    );
  }
  b.writeln(';');
  for (final j in extras) {
    // One use of each extra import, a reference to its class, so no import is unused and no call chain grows.
    b
      ..writeln()
      ..writeln('/// Reads file $j.')
      ..writeln('int u${m}_$j(${plan.cls(pkg, j)} o) => o.v;');
  }
  if (widget) {
    b
      ..writeln()
      ..writeln('/// The widget of file $m.')
      ..writeln('class $wn extends StatelessWidget {')
      ..writeln('  /// Creates the widget.')
      ..writeln('  const $wn({super.key});')
      ..writeln()
      ..writeln('  @override')
      ..writeln('  Widget build(BuildContext context) =>')
      ..writeln(
        "      Text('\${$fnName(1)}', textDirection: TextDirection.ltr);",
      )
      ..writeln('}');
  }
  return b.toString();
}

/// The source of the generated companion of main file [m]: a long, regular,
/// machine-looking file, the way a serializer writes one.
String generatedSource(AppPlan plan, PkgPlan pkg, int m) {
  final cn = plan.cls(pkg, m);
  final b = StringBuffer()
    ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND')
    ..writeln()
    ..writeln("part of 'f$m.dart';")
    ..writeln()
    ..writeln('$cn _\$${cn}FromJson(Map<String, Object?> json) =>')
    ..writeln("    $cn((json['v'] as num).toInt());")
    ..writeln()
    ..writeln('Map<String, Object?> _\$${cn}ToJson($cn instance) =>')
    ..writeln('    <String, Object?>{')
    ..writeln("      'v': instance.v,");
  for (var k = 0; k < 40; k++) {
    b.writeln("      'k$k': instance.v + $k,");
  }
  b.writeln('    };');
  return b.toString();
}

/// The extra plain file some packages need to reach their exact count.
String extraSource(PkgPlan pkg) =>
    '/// Extra.\nconst int extra${pkg.name.replaceAll(RegExp('[^a-z0-9]'), '')} = 1;\n';

/// The barrel of [pkg]: `lib/<name>.dart`.
String barrelSource(AppProfile p, PkgPlan pkg) {
  final b = StringBuffer(
    '/// The public library of ${pkg.name}.\nlibrary;\n\n',
  );
  for (var m = 0; m < pkg.split.main; m++) {
    if (exported(pkg, m)) b.writeln("export '${mainPath(p, m)}';");
  }
  return b.toString();
}

/// The widget indices of [pkg] that tests can pump.
List<int> widgets(PkgPlan pkg) => [
  for (var m = 2; m < pkg.split.main; m += 5) m,
];

/// The source of test [t] of a feature module.
String testSource(AppPlan plan, PkgPlan pkg, int t) {
  final w = widgets(pkg);
  final m = w[t % w.length];
  return "import 'package:flutter/widgets.dart';\n"
      "import 'package:flutter_test/flutter_test.dart';\n"
      "import 'package:${pkg.name}/${pkg.name}.dart' as f;\n\n"
      'void main() {\n'
      "  testWidgets('w$t', (tester) async {\n"
      '    await tester.pumpWidget(const f.${plan.widget(pkg, m)}());\n'
      '    expect(find.byType(Text), findsOneWidget);\n'
      '  });\n'
      '}\n';
}

/// The deps list of a package's `BUILD.bazel`.
List<String> buildDeps(AppPlan plan, PkgPlan pkg) => [
  for (final d in pkg.deps) pkgLabel(plan.pkg(d)),
  if (pkg.flutter) '@deps//:flutter',
  for (final u in pubUses) '@deps//:$u',
];

String _build(AppPlan plan, PkgPlan pkg) {
  final rule = pkg.flutter ? 'flutter_library' : 'dart_library';
  final defs = pkg.flutter
      ? '@rules_flutter//flutter:defs.bzl'
      : '@rules_dart//dart:defs.bzl';
  final b = StringBuffer('load("$defs", "$rule")\n\n')
    ..writeln('$rule(')
    ..writeln('    name = "${pkg.name}",')
    ..writeln('    srcs = glob(["lib/**/*.dart"]),')
    ..writeln('    package_name = "${pkg.name}",')
    ..writeln('    visibility = ["//visibility:public"],')
    ..writeln('    deps = [');
  for (final d in buildDeps(plan, pkg)) {
    b.writeln('        "$d",');
  }
  b
    ..writeln('    ],')
    ..writeln(')');
  return b.toString();
}

/// The `BUILD.bazel` of a feature module's `tests` package: one
/// `flutter_test` per test file, each over the module's library. The tests
/// are a Bazel package of their own, since a Dart package root cannot be
/// shared by a test and the library it tests.
String testsBuild(PkgPlan pkg) {
  final b = StringBuffer(
    'load("@rules_flutter//flutter:defs.bzl", "flutter_test")\n',
  );
  for (var t = 0; t < pkg.tests; t++) {
    b
      ..writeln()
      ..writeln('flutter_test(')
      ..writeln('    name = "t${t}_test",')
      ..writeln('    package_name = "${pkg.name}_tests",')
      ..writeln('    main = "t${t}_test.dart",')
      ..writeln('    deps = [')
      ..writeln('        "${pkgLabel(pkg)}",')
      ..writeln('        "@deps//:flutter",')
      ..writeln('        "@deps//:flutter_test",')
      ..writeln('    ],')
      ..writeln(')');
  }
  return b.toString();
}

/// The directory of a feature module's tests, relative to the workspace.
String testsDir(PkgPlan pkg) => '${pkgDir(pkg)}/tests';

void _write(String root, String rel, String text) {
  final f = File('$root/$rel');
  f.parent.createSync(recursive: true);
  f.writeAsStringSync(text);
}

String _appMain(AppPlan plan) {
  final features = plan.packages.where((p) => p.kind == PkgKind.feature);
  final b = StringBuffer("import 'package:flutter/widgets.dart';\n");
  for (final f in features) {
    b.writeln("import 'package:${f.name}/${f.name}.dart' as ${f.name};");
  }
  b
    ..writeln()
    ..writeln('void main() {')
    ..writeln('  runApp(')
    ..writeln('    const Column(')
    ..writeln('      children: [');
  for (final f in features) {
    final w = widgets(f);
    if (w.isNotEmpty)
      b.writeln('        ${f.name}.${plan.widget(f, w.first)}(),');
  }
  b
    ..writeln('      ],')
    ..writeln('    ),')
    ..writeln('  );')
    ..writeln('}');
  return b.toString();
}

/// Writes the package [pkg] of [plan] under [out].
void writePackage(AppPlan plan, PkgPlan pkg, String out) {
  final p = plan.profile;
  final dir = pkgDir(pkg);
  final split = pkg.split;
  for (var m = 0; m < split.main; m++) {
    _write(out, '$dir/lib/${mainPath(p, m)}', mainSource(plan, pkg, m));
    if (pkg.hasPart(m)) {
      _write(
        out,
        '$dir/lib/${generatedPath(p, m)}',
        generatedSource(plan, pkg, m),
      );
    }
  }
  if (split.extra > 0) {
    _write(out, '$dir/lib/src/extra.dart', extraSource(pkg));
  }
  if (pkg.kind != PkgKind.app) {
    _write(out, '$dir/lib/${pkg.name}.dart', barrelSource(p, pkg));
  }
  for (var t = 0; t < pkg.tests; t++) {
    _write(out, '${testsDir(pkg)}/t${t}_test.dart', testSource(plan, pkg, t));
  }
  if (pkg.tests > 0)
    _write(out, '${testsDir(pkg)}/BUILD.bazel', testsBuild(pkg));
  if (pkg.kind == PkgKind.app) {
    _write(out, '$dir/lib/main.dart', _appMain(plan));
    _write(
      out,
      '$dir/BUILD.bazel',
      'load("@rules_flutter//flutter:defs.bzl", "flutter_application")\n\n'
          'flutter_application(\n'
          '    name = "app",\n'
          '    srcs = glob(["lib/**/*.dart"]),\n'
          '    main = "lib/main.dart",\n'
          '    package_name = "app",\n'
          '    deps = [\n'
          '${[for (final d in buildDeps(plan, pkg)) '        "$d",\n'].join()}'
          '    ],\n'
          ')\n',
    );
  } else {
    _write(out, '$dir/BUILD.bazel', _build(plan, pkg));
  }
}

/// A released rule set a workspace fetches instead of reading `repo`: what a
/// consumer of the release has, with the release's prebuilt tools. The
/// integrity is the sha256 of the release archive, pinned by the caller.
final class RuleArchive {
  /// The release [version] of [name] (`rules_dart` or `rules_flutter`).
  const RuleArchive(this.name, this.version, this.integrity);

  /// `rules_dart` or `rules_flutter`.
  final String name;

  /// The version without the tag prefix (`0.43.0`).
  final String version;

  /// The archive's integrity, `sha256-<base64>`.
  final String integrity;

  /// The Bazel module's name.
  String get module => 'ai_$name';

  /// The archive's URL in the GitHub release.
  String get url =>
      'https://github.com/Mivr/ai_rules_dart/releases/download/'
      '$name-v$version/$name-v$version.tar.gz';

  /// The `archive_override` line.
  String get override =>
      'archive_override(\n'
      '    module_name = "$module",\n'
      '    urls = ["$url"],\n'
      '    integrity = "$integrity",\n'
      '    strip_prefix = "$name-$version",\n'
      ')\n';
}

/// Parses `--rules-archives=dart@0.43.0:sha256-...,flutter@0.48.0:sha256-...`.
/// An archive without an integrity is an error: nothing is fetched unpinned.
Map<String, RuleArchive> parseRuleArchives(String spec) {
  final out = <String, RuleArchive>{};
  for (final item in spec.split(',')) {
    final m = RegExp(r'^(dart|flutter)@([0-9.]+):(sha256-[A-Za-z0-9+/]+=*)$')
        .firstMatch(item);
    if (m == null) {
      throw ArgumentError(
        'rule archive "$item": want dart@VERSION:sha256-INTEGRITY (or flutter)',
      );
    }
    out[m[1]!] = RuleArchive('rules_${m[1]}', m[2]!, m[3]!);
  }
  return out;
}

/// Writes the workspace of [plan] at [out], using the rules of [repo] and
/// the pub lock [lock]. [archives] replaces `repo`'s rule sets by released
/// archives (keys `dart` and `flutter`).
void writeApp(
  AppPlan plan,
  String out,
  String repo, {
  required String lock,
  Map<String, RuleArchive> archives = const {},
}) {
  Directory(out).createSync(recursive: true);
  _write(
    out,
    'MODULE.bazel',
    'module(name = "bench_app")\n\n'
        'bazel_dep(name = "ai_rules_dart", version = "0.0.0", repo_name = "rules_dart")\n'
        '${archives['dart']?.override ?? 'local_path_override(module_name = "ai_rules_dart", path = "$repo/rules_dart")\n'}'
        'bazel_dep(name = "ai_rules_flutter", version = "0.0.0", repo_name = "rules_flutter")\n'
        '${archives['flutter']?.override ?? 'local_path_override(module_name = "ai_rules_flutter", path = "$repo/rules_flutter")\n'}\n'
        'flutter = use_extension("@rules_flutter//flutter:extensions.bzl", "flutter")\n'
        'flutter.pub(name = "deps", lock = "//:pubspec.lock")\n'
        'use_repo(flutter, "deps", "flutter_toolchains")\n'
        'register_toolchains("@flutter_toolchains//:all")\n',
  );
  _write(out, '.bazelversion', '9.3.0\n');
  _write(
    out,
    '.bazelrc',
    'import $repo/rules_dart/dart/consumer.bazelrc\n'
        'common --@rules_dart//dart:analysis_config=//:analysis_config\n'
        'try-import %workspace%/.bazelrc.user\n',
  );
  _write(out, 'analysis_options.yaml', 'analyzer:\n  errors: {}\n');
  _write(
    out,
    'BUILD.bazel',
    'load("@rules_dart//dart:defs.bzl", "dart_analysis_config", "dart_analysis_options")\n\n'
        'exports_files(["pubspec.lock"])\n\n'
        'dart_analysis_config(name = "analysis_config", options = [":options"])\n\n'
        'dart_analysis_options(name = "options", src = "analysis_options.yaml")\n',
  );
  File(lock).copySync('$out/pubspec.lock');
  for (final pkg in plan.packages) {
    writePackage(plan, pkg, out);
  }
}
