/// The import structure of a generated package: cycles, fan-out, re-exports.
///
/// Version 1 (the generator's first shape) is a tree: file `m` imports files `m ~/ 2` and `(7m + 3) % m`, so
/// every library is its own strongly connected component (SCC), the depth is about `log2(files)` and the fan-out
/// is at most two. Real packages are not like that. `tools/perf` measured ten real packages of 43 to 681 files
/// (`ai-docs/performance/gen-v3.md`): a median of 42 percent of the libraries sit in one SCC, a library imports
/// 3.8 others on average (p90 9), 3.4 percent of the libraries re-export one, 2.4 percent of the files are parts.
/// Version 3 reproduces those, on top of the v1 tree, so everything v1 guarantees (file counts, the barrel, the
/// callable functions) still holds.
///
/// How the SCC is made exact: the v1 imports point to earlier files only, so the first `k` libraries are closed
/// under "imports" and every one of them reaches file 0. Adding, for each library `j < k`, one import from some
/// earlier library `p < j` (a back edge: `p` imports a later file) makes file 0 reach every one of them, so
/// libraries `0..k-1` are exactly one SCC. Nothing outside imports "forward" into it, so it does not grow.
/// Small cycles are rings over consecutive libraries after the core, which cannot reach one another.
library;

import 'dart:math';

/// A fixed hash of a name, the same on every run (unlike `String.hashCode` in general).
int stableHash(String s) {
  var h = 0xcbf29ce484222325 & 0x7FFFFFFFFFFFFFFF;
  for (final c in s.codeUnits) {
    h = ((h ^ c) * 0x100000001b3) & 0x7FFFFFFFFFFFFFFF;
  }
  return h;
}

/// How the import graph of each package is shaped.
final class Structure {
  /// The first shape: a tree of earlier files, no cycles. Byte for byte what the generator always wrote.
  const Structure.v1()
    : version = 1,
      sccShareBig = 0,
      sccShareSmall = 0,
      smallCycleShare = 0,
      mediumCycleShare = 0,
      meanImports = 0,
      coreBackEdges = 0,
      partEvery = 10,
      exportShare = 0,
      hubShare = 0,
      layers = 0;

  /// The shape of real packages: every default is the median of the ten packages measured (see the doc).
  const Structure.v3({
    this.sccShareBig = 0.42,
    this.sccShareSmall = 0.25,
    this.smallCycleShare = 0.04,
    this.mediumCycleShare = 0.03,
    this.meanImports = 3.8,
    this.coreBackEdges = 0.5,
    this.partEvery = 40,
    this.exportShare = 0.034,
    this.hubShare = 0.1,
    this.layers = 8,
  }) : version = 3;

  /// 1 (a tree) or 3 (real).
  final int version;

  /// Of the libraries of `core_big` and `api_models`, the share in the one biggest SCC (median of the ten: 0.42).
  final double sccShareBig;

  /// The same for every other package of 20 libraries or more (median of the six under 150 files: 0.25).
  final double sccShareSmall;

  /// Of the libraries outside the biggest SCC, the share in SCCs of 2 to 4 (median 0.04).
  final double smallCycleShare;

  /// The share in SCCs of 5 to 20 (median 0.03).
  final double mediumCycleShare;

  /// Distinct imports per library, exports not counted (median of the ten means: 3.8, p90 9).
  final double meanImports;

  /// Extra imports between libraries of the biggest SCC, per library, beside the one that connects it (0.5).
  final double coreBackEdges;

  /// One part file per this many libraries (median 2.4 percent of the files is about 1 in 40; v1: 1 in 10).
  final int partEvery;

  /// The share of libraries that also `export` one of their imports (median 0.034).
  final double exportShare;

  /// The share of libraries that import many (5 to 14) earlier libraries: the hubs of the p90 tail (p90 of the ten: 9).
  final double hubShare;

  /// Layers of the libraries outside the biggest SCC: a library imports only lower layers, so the longest chain of
  /// SCCs is about this plus the biggest SCC and the small rings (median depth of the ten: 9.5).
  final int layers;

  /// The settings, for the ledger and the workspace stamp.
  String get tag => version == 1
      ? 'v1'
      : 'v3(scc=$sccShareBig/$sccShareSmall,small=$smallCycleShare/$mediumCycleShare,imports=$meanImports,'
            'part=$partEvery,export=$exportShare,hub=$hubShare,core=$coreBackEdges,layers=$layers)';
}

/// The extra edges of one package beyond the v1 tree, by library index.
final class PkgShape {
  PkgShape._(this.core, this.cycles, this.imports, this.back, this.exports);

  /// Plans the shape of a package of [n] libraries named [name].
  ///
  /// [big] picks the share of the biggest SCC; [filesPerDir] sets how local the edges are.
  factory PkgShape.plan({
    required Structure structure,
    required int seed,
    required String name,
    required int n,
    required bool big,
    required int filesPerDir,
    required List<int> Function(int) baseImports,
  }) {
    final r = Random((seed ^ stableHash(name)) & 0x7FFFFFFF);
    final share = big ? structure.sccShareBig : structure.sccShareSmall;
    final core = n < 20 ? 0 : max(3, (share * n).round()).clamp(0, n);
    final back = <int, Set<int>>{};
    final imports = <int, List<int>>{};
    final exports = <int, int>{};
    final local = max(2, 2 * filesPerDir);
    // The biggest SCC: libraries 0..core-1, every one imported by some earlier one (reachable from 0), and
    // `coreBackEdges` more edges inside it.
    for (var j = 1; j < core; j++) {
      final p = j - 1 - r.nextInt(min(j, local));
      (back[p] ??= {}).add(j);
    }
    final more = (structure.coreBackEdges * core).round();
    for (var i = 0; i < more && core > 3; i++) {
      final a = r.nextInt(core - 1);
      final b = a + 1 + r.nextInt(min(core - a - 1, local * 4));
      (back[a] ??= {}).add(b);
    }
    // Small and medium rings, after the core: a ring of consecutive libraries, closed by an import of the first.
    final cycles = <(int, int)>[];
    final startSmall = structure.smallCycleShare / 3;
    final startMedium = structure.mediumCycleShare / 12.5;
    var j = core;
    while (j < n - 1) {
      final u = r.nextDouble();
      var size = 0;
      if (u < startSmall) {
        size = 2 + r.nextInt(3);
      } else if (u < startSmall + startMedium) {
        size = 5 + r.nextInt(16);
      }
      size = min(size, n - j);
      if (size < 2) {
        j++;
        continue;
      }
      for (var t = 0; t < size - 1; t++) {
        (back[j + t] ??= {}).add(j + t + 1);
      }
      (back[j + size - 1] ??= {}).add(j);
      cycles.add((j, size));
      j += size;
    }
    // Fan-out: more imports of earlier libraries, nearby ones mostly, and a tail of hubs. A library outside the
    // biggest SCC imports only libraries of a lower layer, so the chains stay as deep as the real ones.
    final tail = n - core;
    final layers = max(1, structure.layers);
    int below(int m) =>
        m < core ? m : core + ((m - core) * layers ~/ tail) * tail ~/ layers;
    final backPerLib =
        (core * (1 + structure.coreBackEdges) +
            (structure.smallCycleShare + structure.mediumCycleShare) * tail) /
        n;
    final want0 =
        structure.meanImports - 1.8 - backPerLib - structure.hubShare * 9.5;
    final scale = want0 <= 0.05
        ? 0.0
        : 1 / log(1 + 1 / want0); // a floored exponential has this mean: want0
    for (var m = 2; m < n; m++) {
      final base = baseImports(m).toSet();
      final hub = r.nextDouble() < structure.hubShare;
      final want = hub
          ? 5 + r.nextInt(10)
          : (-log(1 - r.nextDouble()) * scale).floor();
      final hi = below(m);
      final got = <int>{};
      for (var t = 0; t < want * 3 && got.length < want && hi > 0; t++) {
        final c = r.nextDouble() < 0.7
            ? hi - 1 - r.nextInt(min(hi, local))
            : (hi * r.nextDouble() * r.nextDouble()).floor();
        if (c >= 0 && c < hi && !base.contains(c)) got.add(c);
      }
      if (got.isNotEmpty) imports[m] = got.toList()..sort();
      if (m > 0 && r.nextDouble() < structure.exportShare) exports[m] = m ~/ 2;
    }
    // No import twice in one file: a ring's closing edge can be the tree's own import.
    for (final e in back.entries) {
      e.value.removeAll(baseImports(e.key));
    }
    for (final e in imports.entries) {
      e.value.removeWhere((j) => back[e.key]?.contains(j) ?? false);
    }
    final out = <int, List<int>>{
      for (final e in back.entries)
        if (e.value.isNotEmpty) e.key: (e.value.toList()..sort()),
    };
    return PkgShape._(core, cycles, imports, out, exports);
  }

  /// Libraries `0..core-1` form the one biggest SCC (0 when the package has none).
  final int core;

  /// The small and medium rings: (first library, size).
  final List<(int, int)> cycles;

  /// More earlier libraries that library `m` imports.
  final Map<int, List<int>> imports;

  /// Later libraries (or the first of a ring) that library `m` imports: the edges that make the cycles.
  final Map<int, List<int>> back;

  /// The library whose export library `m` repeats (always one of its imports).
  final Map<int, int> exports;

  /// Libraries `m` imports beyond the tree, in order, each used by one small function.
  List<int> extraOf(int m) => [...?imports[m], ...?back[m]];
}
