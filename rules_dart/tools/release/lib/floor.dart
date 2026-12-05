/// The floor `rules_flutter` names on `rules_dart`, in every place it is
/// written down.
///
/// Inside the repository the number is inert: every build takes `rules_dart/`
/// through a path override. For a consumer it is the first `rules_dart`
/// release that has what `rules_flutter` loads. `rules_flutter/MODULE.bazel`
/// is the source; [checkFloor] fails when another place disagrees, and
/// [setFloor] writes one version everywhere.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// A file, and a pattern whose capture groups are all the floor.
final class FloorSite {
  /// Creates a site.
  const FloorSite(this.path, this.pattern, this.what);

  /// The file, from the repository root.
  final String path;

  /// Every capture group is a floor version.
  final String pattern;

  /// What the place is, for the messages.
  final String what;
}

/// The fixed sites. Every `rules_flutter/**/MODULE.bazel` that names
/// `ai_rules_dart` is a site too ([moduleFileSites]).
const floorSites = <FloorSite>[
  FloorSite(
    'rules_flutter/flutter/tests/dependency_floors.json',
    r'"ai_rules_dart": \{\s*"floor": "([^"]+)",\s*"current": "([^"]+)",'
        r'\s*"resolved": "([^"]+)"',
    'floor table',
  ),
  FloorSite(
    'rules_flutter/docs/dependencies.md',
    r'\| `ai_rules_dart` \(repo `rules_dart`\) \| ([0-9][^ |]*) \|',
    'dependency table',
  ),
  FloorSite(
    'rules_flutter/docs/ARCHITECTURE.md',
    r'comes from `ai_rules_dart` ([0-9][^ ,`]*),',
    'architecture note',
  ),
  FloorSite(
    'rules_flutter/README.md',
    r'Its floor is `ai_rules_dart` ([0-9][^ ,`]*)[ ,]',
    'README floor sentence',
  ),
  FloorSite(
    'rules_flutter/README.md',
    r'\| Every app \| `ai_rules_dart` ([0-9][^ `]*) ',
    'README module table',
  ),
  FloorSite(
    'rules_flutter/README.md',
    r'bazel_dep\(name = "ai_rules_dart", version = "([^"]+)"',
    'README override snippet',
  ),
];

/// The `bazel_dep` of `rules_dart` in a module file.
final _moduleDep = RegExp(
  r'bazel_dep\(name = "ai_rules_dart", version = "([^"]+)"',
);

const _ownModule = 'rules_flutter/MODULE.bazel';

/// The module files under `rules_flutter/` (from [root]) that depend on
/// `ai_rules_dart`, as paths from [root] with `/`; the module's own is first.
///
/// A workspace that declares version `0.0.0` (the number of a module that a
/// path override takes, as the test workspaces of `rules_dart` do) names no
/// floor and is left out.
List<String> moduleFileSites(String root) {
  final sites = <String>[];
  void walk(Directory dir) {
    for (final FileSystemEntity e in dir.listSync(followLinks: false)) {
      final String name = p.basename(e.path);
      if (e is Directory) {
        if (name.startsWith('.') ||
            name.startsWith('bazel-') ||
            name == 'node_modules') {
          continue;
        }
        walk(e);
      } else if (e is File && name == 'MODULE.bazel') {
        final String? version = _moduleDep
            .firstMatch(e.readAsStringSync())
            ?.group(1);
        if (version != null && version != '0.0.0') {
          sites.add(p.posix.joinAll(p.split(p.relative(e.path, from: root))));
        }
      }
    }
  }

  walk(Directory(p.join(root, 'rules_flutter')));
  sites.sort((a, b) {
    if (a == _ownModule) return -1;
    if (b == _ownModule) return 1;
    return a.compareTo(b);
  });
  return sites;
}

/// The floor `rules_flutter/MODULE.bazel` declares.
String declaredFloor(String root) {
  final String text = File(p.join(root, _ownModule)).readAsStringSync();
  final RegExpMatch? m = _moduleDep.firstMatch(text);
  if (m == null) {
    throw StateError('$_ownModule has no bazel_dep on ai_rules_dart');
  }
  return m[1]!;
}

/// Every place that disagrees with [declaredFloor] or has lost its text.
List<String> checkFloor(String root) {
  final String floor = declaredFloor(root);
  final problems = <String>[];
  void check(String path, RegExp pattern, String what) {
    final String text = File(p.join(root, path)).readAsStringSync();
    final Iterable<RegExpMatch> matches = pattern.allMatches(text);
    if (matches.isEmpty) {
      problems.add('$path: the $what is gone (${pattern.pattern})');
    }
    for (final m in matches) {
      for (var i = 1; i <= m.groupCount; i++) {
        if (m[i] != floor) {
          problems.add('$path: the $what says ${m[i]}, not $floor');
        }
      }
    }
  }

  for (final s in floorSites) {
    check(s.path, RegExp(s.pattern), s.what);
  }
  for (final path in moduleFileSites(root)) {
    check(path, _moduleDep, 'bazel_dep on ai_rules_dart');
  }
  return problems;
}

/// Writes [version] (`0.29.0`, no `v`) at every site. Returns the files it
/// changed, from [root].
List<String> setFloor(String root, String version) {
  if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version)) {
    throw FormatException('Floor must look like 1.2.3, got "$version"');
  }
  final changed = <String>[];
  void rewrite(String path, RegExp pattern, String what) {
    final File f = File(p.join(root, path));
    final String text = f.readAsStringSync();
    if (!pattern.hasMatch(text)) {
      throw StateError('$path: the $what is gone (${pattern.pattern})');
    }
    final String out = text.replaceAllMapped(pattern, (m) {
      // The groups come in order and the text between them is fixed, so each
      // group is found after the one before it.
      final String whole = m[0]!;
      final result = StringBuffer();
      var from = 0;
      for (var i = 1; i <= m.groupCount; i++) {
        final int at = whole.indexOf(m[i]!, from);
        result
          ..write(whole.substring(from, at))
          ..write(version);
        from = at + m[i]!.length;
      }
      return (result..write(whole.substring(from))).toString();
    });
    if (out != text) {
      f.writeAsStringSync(out);
      if (!changed.contains(path)) changed.add(path);
    }
  }

  for (final s in floorSites) {
    rewrite(s.path, RegExp(s.pattern), s.what);
  }
  for (final path in moduleFileSites(root)) {
    rewrite(path, _moduleDep, 'bazel_dep on ai_rules_dart');
  }
  return changed;
}

List<int> _triple(String v) => [for (final x in v.split('.')) int.parse(x)];

bool _newer(String a, String b) {
  final List<int> x = _triple(a);
  final List<int> y = _triple(b);
  for (var i = 0; i < 3; i++) {
    if (x[i] != y[i]) return x[i] > y[i];
  }
  return false;
}

/// Runs [executable] in [dir] and returns its raw standard output; throws a
/// [StateError] with its standard error when it fails.
Future<Uint8List> _run(
  String dir,
  String executable,
  List<String> args, [
  Map<String, String>? environment,
]) async {
  final ProcessResult r = await Process.run(
    executable,
    args,
    workingDirectory: dir,
    environment: environment,
    stdoutEncoding: null,
    stderrEncoding: utf8,
  );
  if (r.exitCode != 0) {
    throw StateError(
      '$executable ${args.join(' ')} failed (${r.exitCode}): ${r.stderr}',
    );
  }
  return Uint8List.fromList(r.stdout as List<int>);
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Whether the change from commit [base] to commit [head] of the repository at
/// [root] is exactly the floor change `floor set [version]` makes, and nothing
/// else: the problems, empty when it is.
///
/// The check does not read the diff for a shape. It writes the floor on a copy
/// of `rules_flutter/` as [base] has it, with [setFloor], and demands that
/// [head] changes exactly the files that wrote (each one an ordinary file
/// that was modified, not added, deleted, renamed or given another mode) and
/// that every one of them has the bytes [setFloor] produced. A line that rides
/// along in one of those files, or one more file, fails it.
Future<List<String>> verifyFloorDiff(
  String root, {
  required String base,
  required String head,
  required String version,
}) async {
  if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version)) {
    throw FormatException('Floor must look like 1.2.3, got "$version"');
  }
  // `-z` records: `:old-mode new-mode old-sha new-sha STATUS` NUL path NUL.
  final List<String> raw = utf8
      .decode(
        await _run(root, 'git', [
          'diff',
          '--raw',
          '--no-renames',
          '-z',
          base,
          head,
        ]),
      )
      .split('\x00')
      .where((s) => s.isNotEmpty)
      .toList();
  final problems = <String>[];
  final touched = <String>{};
  for (var i = 0; i + 1 < raw.length; i += 2) {
    final List<String> f = raw[i].substring(1).split(' ');
    final String path = raw[i + 1];
    touched.add(path);
    if (f[4] != 'M' || f[0] != '100644' || f[1] != '100644') {
      problems.add('$path: not a plain modification (${raw[i]})');
    }
  }
  if (touched.isEmpty) return ['no file differs between $base and $head'];
  final Directory tmp = Directory.systemTemp.createTempSync('floor_verify');
  try {
    // Not `git archive`: it leaves out what .gitattributes marks export-ignore
    // (the e2e workspaces are), and the floor is written there too.
    final String tree = p.join(tmp.path, 'tree');
    Directory(tree).createSync();
    final env = {'GIT_INDEX_FILE': p.join(tmp.path, 'index')};
    await _run(root, 'git', [
      'read-tree',
      '--prefix=rules_flutter/',
      '$base:rules_flutter',
    ], env);
    // No line-ending conversion: the bytes compared below are the blobs'.
    await _run(root, 'git', [
      '-c',
      'core.autocrlf=false',
      'checkout-index',
      '-a',
      '--prefix=${p.join(tree, '')}/',
    ], env);
    final String was = declaredFloor(tree);
    if (!_newer(version, was)) {
      problems.add('the floor $version is not newer than the base floor $was');
    }
    final Set<String> expected = setFloor(tree, version).toSet();
    problems.addAll(checkFloor(tree));
    for (final String path in touched.difference(expected)) {
      problems.add(
        '$path: changed, but `floor set $version` does not write it',
      );
    }
    for (final String path in expected.difference(touched)) {
      problems.add('$path: `floor set $version` writes it, the diff does not');
    }
    for (final String path in touched.intersection(expected)) {
      final Uint8List got = await _run(root, 'git', ['show', '$head:$path']);
      if (!_sameBytes(got, File(p.join(tree, path)).readAsBytesSync())) {
        problems.add('$path: differs from what `floor set $version` writes');
      }
    }
  } finally {
    tmp.deleteSync(recursive: true);
  }
  problems.sort();
  return problems;
}
