/// The import graph of a package on disk: libraries, strongly connected components, fan-out.
///
/// A Dart port of the measurement `ai-docs/performance/harness/split/dirgraph.py` makes on real packages, so the
/// generator's tests can check the shape of what it wrote against the same numbers: a part file travels with its
/// library, edges are imports and exports to files of the same package (relative or `package:<name>/`), and every
/// alternate of a conditional import counts.
library;

import 'dart:io';

final _statement = RegExp(
  r'''^\s*(import|export|part)\s+(r?['"][^;]*);''',
  multiLine: true,
);
final _firstUri = RegExp(r'''^r?['"]([^'"]+)['"]''');
final _alternateUri = RegExp(r'''\)\s*r?['"]([^'"]+)['"]''');

/// The libraries of one package and the edges between them.
final class LibraryGraph {
  LibraryGraph._(
    this.libraries,
    this._succ,
    this.files,
    this.parts,
    this._exports,
    this._imports,
  );

  /// Reads every `.dart` file below [libDir] (a package's `lib/`) of the package called [package].
  factory LibraryGraph.scan(String libDir, String package) {
    final root = Directory(libDir).absolute.path;
    final files = <String>[
      for (final e in Directory(root).listSync(recursive: true))
        if (e is File && e.path.endsWith('.dart'))
          e.path.substring(root.length + 1).replaceAll('\\', '/'),
    ]..sort();
    final fileSet = files.toSet();
    final owner = <String, String>{};
    final edges = <String, Set<String>>{};
    final exports = <String, Set<String>>{};
    final importsOnly = <String, Set<String>>{};
    var parts = 0;
    for (final f in files) {
      final text = File('$root/$f').readAsStringSync();
      for (final m in _statement.allMatches(text)) {
        final kind = m.group(1)!;
        final body = m.group(2)!;
        final first = _firstUri.firstMatch(body);
        if (first == null) continue;
        final uris = [
          first.group(1)!,
          for (final a in _alternateUri.allMatches(body)) a.group(1)!,
        ];
        for (final uri in uris) {
          final target = _resolve(f, uri, package);
          if (target == null || !fileSet.contains(target)) continue;
          if (kind == 'part') {
            owner[target] = f;
            parts++;
          } else {
            (edges[f] ??= {}).add(target);
            if (kind == 'import') (importsOnly[f] ??= {}).add(target);
            if (kind == 'export') (exports[f] ??= {}).add(target);
          }
        }
      }
    }
    String rep(String f) => owner[f] ?? f;
    final libs = (<String>{for (final f in files) rep(f)}).toList()..sort();
    final succ = <String, Set<String>>{for (final l in libs) l: {}};
    for (final e in edges.entries) {
      for (final t in e.value) {
        if (rep(e.key) != rep(t)) succ[rep(e.key)]!.add(rep(t));
      }
    }
    final partsOf = <String, int>{for (final l in libs) l: 1};
    for (final f in files) {
      if (rep(f) != f) partsOf[rep(f)] = partsOf[rep(f)]! + 1;
    }
    final ex = <String, Set<String>>{
      for (final e in exports.entries)
        rep(e.key): {for (final t in e.value) rep(t)},
    };
    final imp = <String, Set<String>>{for (final l in libs) l: {}};
    for (final e in importsOnly.entries) {
      for (final t in e.value) {
        if (rep(e.key) != rep(t)) imp[rep(e.key)]!.add(rep(t));
      }
    }
    return LibraryGraph._(libs, succ, partsOf, parts, ex, imp);
  }

  static String? _resolve(String from, String uri, String package) {
    if (uri.startsWith('package:')) {
      final prefix = 'package:$package/';
      return uri.startsWith(prefix) ? uri.substring(prefix.length) : null;
    }
    if (uri.contains(':')) return null;
    final parts = <String>[...from.split('/')..removeLast()];
    for (final seg in uri.split('/')) {
      if (seg == '..') {
        if (parts.isEmpty) return null;
        parts.removeLast();
      } else if (seg != '.' && seg.isNotEmpty) {
        parts.add(seg);
      }
    }
    return parts.join('/');
  }

  /// The libraries (a library and its parts count once), sorted by path.
  final List<String> libraries;

  final Map<String, Set<String>> _succ;

  /// Files each library holds: itself and its parts.
  final Map<String, int> files;

  /// `part` directives read.
  final int parts;

  final Map<String, Set<String>> _exports;

  final Map<String, Set<String>> _imports;

  /// All files of the package.
  int get fileCount => files.values.fold(0, (a, b) => a + b);

  /// Distinct import and export edges between libraries.
  int get edgeCount => _succ.values.fold(0, (a, s) => a + s.length);

  /// The strongly connected components, dependencies first (Tarjan, iterative).
  List<List<String>> sccs() {
    final index = <String, int>{};
    final low = <String, int>{};
    final onStack = <String>{};
    final stack = <String>[];
    final out = <List<String>>[];
    var counter = 0;
    for (final start in libraries) {
      if (index.containsKey(start)) continue;
      final work = <(String, Iterator<String>)>[];
      void open(String v) {
        index[v] = low[v] = counter++;
        stack.add(v);
        onStack.add(v);
        work.add((v, _succ[v]!.iterator));
      }

      open(start);
      while (work.isNotEmpty) {
        final (v, it) = work.last;
        var descended = false;
        while (it.moveNext()) {
          final w = it.current;
          if (!index.containsKey(w)) {
            open(w);
            descended = true;
            break;
          }
          if (onStack.contains(w))
            low[v] = low[v]! < index[w]! ? low[v]! : index[w]!;
        }
        if (descended) continue;
        work.removeLast();
        if (work.isNotEmpty) {
          final parent = work.last.$1;
          if (low[v]! < low[parent]!) low[parent] = low[v]!;
        }
        if (low[v] == index[v]) {
          final comp = <String>[];
          String w;
          do {
            w = stack.removeLast();
            onStack.remove(w);
            comp.add(w);
          } while (w != v);
          out.add(comp);
        }
      }
    }
    return out;
  }

  /// The share of the files that sit in the biggest SCC, and of the libraries.
  ({int libraries, int files, double libraryShare, double fileShare})
  get biggestScc {
    var best = const <String>[];
    for (final c in sccs()) {
      if (c.length > best.length) best = c;
    }
    final files = best.fold(0, (a, l) => a + this.files[l]!);
    return (
      libraries: best.length,
      files: files,
      libraryShare: best.length / libraries.length,
      fileShare: files / fileCount,
    );
  }

  /// Library counts of every SCC, biggest first.
  List<int> get sccSizes =>
      [for (final c in sccs()) c.length]..sort((a, b) => b.compareTo(a));

  /// Distinct libraries each library imports (exports not counted, as `dirgraph.py` prints it), sorted.
  List<int> get fanOut =>
      [for (final l in libraries) _imports[l]!.length]..sort();

  /// Libraries with at least one export.
  int get exporters => _exports.length;

  /// The longest chain of SCCs, counted in components.
  int get depth {
    final comps = sccs();
    final of = <String, int>{
      for (var i = 0; i < comps.length; i++)
        for (final l in comps[i]) l: i,
    };
    final d = List<int>.filled(comps.length, 0);
    for (var i = 0; i < comps.length; i++) {
      var best = 0;
      for (final l in comps[i]) {
        for (final t in _succ[l]!) {
          if (of[t] != i && d[of[t]!] > best) best = d[of[t]!];
        }
      }
      d[i] = best + 1;
    }
    return d.fold(0, (a, b) => a > b ? a : b);
  }
}
