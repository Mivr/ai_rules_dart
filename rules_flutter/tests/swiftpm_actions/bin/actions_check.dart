/// Runs the action tests of the SwiftPM model against a real build of an app that uses it
/// (`e2e/ios_spm_model`). Run from the app's directory:
/// `bazel run //tests/swiftpm_actions:actions_check -- <command>`.
///
///   nochange     a second build runs no action
///   fresh        a build from an empty output base runs its actions, the same build again none
///   edit         an edit of one Swift file of a plugin (its body, then its interface)
///   package      an edit of the sources of one package of the model
///   shape        the count of actions per mnemonic, against `--budget`
///   cache        the app from two directories: equal action keys, no checkout path, home or host name
///   requirements no compile of a package of the model is kept from the remote cache
///   no-model     `--app` (an app without a model) has the action counts it has at `--base` (a git ref)
library;

import 'dart:convert';
import 'dart:io';

import 'package:swiftpm_actions/actions.dart';
import 'package:swiftpm_actions/checks.dart';
import 'package:swiftpm_actions/shape_budget.dart';

const List<String> _flags = ['-c', 'dbg', '--ios_multi_cpus=sim_arm64'];
const String _config = 'ios_sim_arm64';

/// Repositories of the app are `<module>++<extension>+<name>`.
const String _repoPrefix = 'ai_rules_flutter++flutter+';

late final Directory _app;
final List<String> _problems = [];
late Map<String, String> _args;

Future<int> main(List<String> argv) async {
  if (argv.isEmpty) return _usage();
  _args = {
    for (final String a
        in argv.skip(1).where((a) => a.startsWith('--') && a.contains('=')))
      a.substring(2, a.indexOf('=')): a.substring(a.indexOf('=') + 1),
  };
  _app = Directory(
    Platform.environment['BUILD_WORKSPACE_DIRECTORY'] ?? Directory.current.path,
  );
  switch (argv.first) {
    case 'nochange':
      await _nochange();
    case 'fresh':
      await _fresh();
    case 'edit':
      await _edit();
    case 'package':
      await _package();
    case 'shape':
      await _shape();
    case 'cache':
      await _cache();
    case 'requirements':
      await _requirements();
    case 'no-model':
      await _noModel();
    default:
      return _usage();
  }
  if (_problems.isEmpty) {
    stdout.writeln('ok: ${argv.first}');
    return 0;
  }
  for (final String p in _problems) {
    stderr.writeln('FAIL: $p');
  }
  return 1;
}

int _usage() {
  stderr.writeln(
    'usage: actions_check nochange|fresh|edit|package|shape|cache|requirements|no-model [--budget=FILE] [--app=DIR --base=REF]',
  );
  return 2;
}

Future<ProcessResult> _run(String exe, List<String> args, {Directory? cwd}) {
  return Process.run(
    exe,
    args,
    workingDirectory: (cwd ?? _app).path,
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
}

Future<String> _bazel(
  List<String> args, {
  Directory? cwd,
  List<String> startup = const [],
}) async {
  final ProcessResult r = await _run('bazel', [...startup, ...args], cwd: cwd);
  if (r.exitCode != 0)
    throw StateError('bazel ${args.join(' ')} failed:\n${r.stderr}');
  return r.stdout as String;
}

Future<List<Action>> _aquery(
  Directory dir, {
  List<String> startup = const [],
  List<String> extra = const [],
}) async {
  final String json = await _bazel(
    [
      'aquery',
      'deps(//:app)',
      ..._flags,
      ...extra,
      '--output=jsonproto',
      '--include_commandline',
      '--include_artifacts=false',
    ],
    cwd: dir,
    startup: startup,
  );
  return parseAquery(json, configurationContains: _config);
}

Future<List<Spawn>> _build(List<String> extra) async {
  final Directory dir = Directory.systemTemp.createTempSync('execlog');
  final File log = File('${dir.path}/exec.json');
  await _bazel([
    'build',
    '//:app',
    ..._flags,
    ...extra,
    '--execution_log_json_file=${log.path}',
  ]);
  final List<Spawn> spawns = parseExecutionLog(
    log.existsSync() ? log.readAsStringSync() : '',
  );
  dir.deleteSync(recursive: true);
  return spawns;
}

void _report(String what, List<Spawn> spawns) {
  final Map<String, int> counts = {};
  for (final Spawn s in spawns) {
    final String k =
        '${s.mnemonic} ${swiftPackageOf(s.label) ?? s.label.replaceFirst(RegExp(r'^@@'), '')}';
    counts[k] = (counts[k] ?? 0) + 1;
  }
  stdout.writeln('$what: ${spawns.length} actions ran');
  for (final MapEntry<String, int> e
      in counts.entries.toList()..sort((a, b) => a.key.compareTo(b.key))) {
    stdout.writeln('  ${e.value} x ${e.key}');
  }
}

Future<void> _nochange() async {
  await _build(const []);
  final List<Spawn> spawns = await _build(const []);
  _report('nothing changed', spawns);
  _problems.addAll(checkNothingRan(spawns));
}

Future<void> _fresh() async {
  final Directory tmp = Directory.systemTemp.createTempSync('swiftpm_fresh');
  final List<String> startup = ['--output_base=${tmp.path}/base'];
  try {
    for (final String round in [
      'a build from nothing',
      'the same build again',
    ]) {
      final Directory log = Directory('${tmp.path}/log')..createSync();
      final File file = File('${log.path}/exec.json');
      await _bazel([
        'build',
        '//:app',
        ..._flags,
        '--execution_log_json_file=${file.path}',
      ], startup: startup);
      final List<Spawn> spawns = parseExecutionLog(file.readAsStringSync());
      _report(round, spawns);
      if (round.startsWith('a build') && spawns.isEmpty)
        _problems.add('a build from an empty output base ran no action');
      if (round.startsWith('the same'))
        _problems.addAll(checkNothingRan(spawns));
    }
  } finally {
    await _run('bazel', [...startup, 'shutdown']);
    await _run('chmod', ['-R', 'u+w', tmp.path]);
    tmp.deleteSync(recursive: true);
  }
}

/// A copy of the external repository `<_repoPrefix><name>` the build is pointed at.
Future<Directory> _copyRepo(String name, Directory into) async {
  final String base = (await _bazel(['info', 'output_base'])).trim();
  final Directory dest = Directory('${into.path}/$name');
  final ProcessResult r = await _run('cp', [
    '-RL',
    '$base/external/$_repoPrefix$name',
    dest.path,
  ]);
  if (r.exitCode != 0) throw StateError('cp failed: ${r.stderr}');
  await _run('chmod', ['-R', 'u+w', dest.path]);
  return dest;
}

void _append(String path, String text) {
  final File f = File(path);
  if (!f.existsSync()) throw StateError('$path does not exist');
  f.writeAsStringSync(text, mode: FileMode.append);
}

Future<void> _edit() async {
  final Directory tmp = Directory.systemTemp.createTempSync('swiftpm_edit');
  try {
    final Directory copy = await _copyRepo('deps__firebase_core', tmp);
    final String override =
        '--override_repository=${_repoPrefix}deps__firebase_core=${copy.path}';
    final String file =
        '${copy.path}/ios/firebase_core/Sources/firebase_core/Constants.swift';
    await _build([override]);
    // A comment: the module compiles again, and its output is the same, so nothing after it runs.
    _append(file, '\n// edited without changing the interface\n');
    List<Spawn> spawns = await _build([override]);
    _report('edit of a body', spawns);
    _problems.addAll(
      checkEdit(spawns, module: 'deps__firebase_core', interfaceChanged: false),
    );
    // A public declaration: the module's interface changes, and what imports it is built again.
    _append(file, '\npublic let swiftpmActionsProbe = 1\n');
    spawns = await _build([override]);
    _report('edit of the interface', spawns);
    _problems.addAll(
      checkEdit(spawns, module: 'deps__firebase_core', interfaceChanged: true),
    );
  } finally {
    await _run('chmod', ['-R', 'u+w', tmp.path]);
    tmp.deleteSync(recursive: true);
  }
}

Map<String, dynamic> _model() =>
    jsonDecode(File('${_app.path}/swiftpm_model.json').readAsStringSync())
        as Map<String, dynamic>;

Future<void> _package() async {
  final Map<String, dynamic> model = _model();
  final Map<String, Map<String, dynamic>> packages = (model['packages'] as Map)
      .cast<String, Map<String, dynamic>>();
  final String package = _args['package'] ?? 'promises';
  final String sha = (packages[package]!['source'] as Map)['sha256'] as String;
  final Map<String, Set<String>> dependsOn = {
    for (final MapEntry<String, Map<String, dynamic>> e in packages.entries)
      e.key: {
        for (final Object? t in (e.value['targets'] as Map).values)
          for (final Map<dynamic, dynamic> d
              in ((t! as Map)['deps'] as List).cast<Map<dynamic, dynamic>>())
            if (d['package'] != null) d['package'] as String,
      },
  };
  final Directory tmp = Directory.systemTemp.createTempSync('swiftpm_package');
  try {
    final String name = 'swift_${package}_$sha';
    final Directory copy = await _copyRepo(name, tmp);
    final String override =
        '--override_repository=$_repoPrefix$name=${copy.path}';
    await _build([override]);
    // What a new version is to the build: other sources and an other public header.
    final List<File> files = copy
        .listSync(recursive: true)
        .whereType<File>()
        .toList();
    final File source = files.firstWhere(
      (f) => f.path.endsWith('FBLPromise.m'),
    );
    final File header = files.firstWhere(
      (f) =>
          f.path.endsWith('/include/FBLPromise.h') ||
          f.path.endsWith('/FBLPromise.h'),
    );
    _append(source.path, '\n// a new version\n');
    _append(header.path, '\n// a new version\n');
    final List<Spawn> spawns = await _build([override]);
    _report('new version of $package', spawns);
    _problems.addAll(
      checkPackageChange(
        spawns,
        package: package,
        dependents: dependentsOf(package, dependsOn),
      ),
    );
  } finally {
    await _run('chmod', ['-R', 'u+w', tmp.path]);
    tmp.deleteSync(recursive: true);
  }
}

Future<void> _shape() async {
  final Map<String, int> budget = parseBudget(
    _args['budget'] != null
        ? File(_args['budget']!).readAsStringSync()
        : shapeBudget,
  );
  final Map<String, int> counts = countByMnemonic(await _aquery(_app));
  for (final MapEntry<String, int> e
      in counts.entries.toList()..sort((a, b) => a.key.compareTo(b.key))) {
    stdout.writeln('${e.key} ${e.value}');
  }
  if (_args['write'] == 'true') return;
  _problems.addAll(checkShape(counts, budget));
}

Future<void> _requirements() async {
  final List<Action> actions = await _aquery(_app);
  stdout.writeln(
    '${actions.where((a) => swiftPackageOf(a.label) != null).length} actions of packages of the model',
  );
  // No mnemonic has a reason: none is kept from the remote cache.
  _problems.addAll(checkRemoteCacheable(actions));
}

/// A copy of the app in [into], whose local module overrides point at the original's sources.
Future<Directory> _copyApp(Directory into) async {
  final Directory dest = Directory('${into.path}/ws')
    ..createSync(recursive: true);
  for (final FileSystemEntity e in _app.listSync(followLinks: false)) {
    final String n = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (n.startsWith('bazel-') || n == '.bazelrc.user') continue;
    final ProcessResult r = await _run('cp', ['-R', e.path, '${dest.path}/$n']);
    if (r.exitCode != 0) throw StateError('cp failed: ${r.stderr}');
  }
  final File module = File('${dest.path}/MODULE.bazel');
  final String root = _app.absolute.path;
  module.writeAsStringSync(
    module.readAsStringSync().replaceAllMapped(
      RegExp(r'path = "(\.\./[^"]*)"'),
      (m) =>
          'path = "${Directory('$root/${m[1]}').absolute.uri.normalizePath().toFilePath().replaceAll(RegExp(r'/$'), '')}"',
    ),
  );
  return dest;
}

Future<void> _cache() async {
  final Directory tmp = Directory.systemTemp.createTempSync('swiftpm_cache');
  try {
    final Directory a = await _copyApp(Directory('${tmp.path}/a'));
    final Directory b = await _copyApp(Directory('${tmp.path}/b'));
    final List<Action> ka = await _aquery(
      a,
      startup: ['--output_base=${tmp.path}/a/base'],
    );
    final List<Action> kb = await _aquery(
      b,
      startup: ['--output_base=${tmp.path}/b/base'],
    );
    stdout.writeln(
      '${ka.length} and ${kb.length} actions from two directories',
    );
    _problems.addAll(checkEqualKeys(ka, kb));
    final String host = (await Process.run(
      'hostname',
      [],
    )).stdout.toString().trim();
    final Map<String, String> forbidden = {
      'checkout of a': a.resolveSymbolicLinksSync(),
      'checkout of b': b.resolveSymbolicLinksSync(),
      'output base of a': '${tmp.path}/a/base',
      'home directory': Platform.environment['HOME'] ?? '',
      'host name': host,
      'host name (short)': host.split('.').first,
    };
    _problems.addAll(checkNoHostText(ka, forbidden));
    _problems.addAll(checkNoHostText(kb, forbidden));
    await _run('bazel', [
      '--output_base=${tmp.path}/a/base',
      'shutdown',
    ], cwd: a);
    await _run('bazel', [
      '--output_base=${tmp.path}/b/base',
      'shutdown',
    ], cwd: b);
  } finally {
    await _run('chmod', ['-R', 'u+w', tmp.path]);
    tmp.deleteSync(recursive: true);
  }
}

/// The `rules_flutter` the app builds against, from its `local_path_override`: the staged copy of an e2e
/// workspace has the original's absolute path there.
Directory _flutterRoot() {
  final RegExpMatch? m = RegExp(
    r'module_name = "ai_rules_flutter",\s*path = "([^"]+)"',
  ).firstMatch(File('${_app.path}/MODULE.bazel').readAsStringSync());
  if (m == null)
    throw StateError(
      'MODULE.bazel has no local_path_override of ai_rules_flutter',
    );
  final String path = m[1]!;
  return Directory(path.startsWith('/') ? path : '${_app.path}/$path').absolute;
}

Future<void> _noModel() async {
  final String app = _args['app'] ?? 'e2e/ios_path_plugin';
  final String base = _args['base'] ?? 'origin/main';
  final Directory root = _flutterRoot();
  final Directory dir = Directory('${root.path}/$app');
  final String top = (await _run('git', [
    'rev-parse',
    '--show-toplevel',
  ], cwd: root)).stdout.toString().trim();
  final String rel = dir.resolveSymbolicLinksSync().substring(
    Directory(top).resolveSymbolicLinksSync().length + 1,
  );
  if ((await _run('git', [
        'rev-parse',
        '--verify',
        '--quiet',
        '$base^{commit}',
      ], cwd: root)).exitCode !=
      0) {
    stdout.writeln(
      'UNMEASURED: $base is not in this checkout, so the action count of $app before this change is not known',
    );
    return;
  }
  final Directory tmp = Directory.systemTemp.createTempSync('swiftpm_base');
  final String tree = '${tmp.path}/base';
  try {
    final ProcessResult w = await _run('git', [
      'worktree',
      'add',
      '--detach',
      tree,
      base,
    ], cwd: root);
    if (w.exitCode != 0)
      throw StateError('git worktree add failed: ${w.stderr}');
    final Map<String, int> after = countByMnemonic(await _aquery(dir));
    final Map<String, int> before = countByMnemonic(
      await _aquery(
        Directory('$tree/$rel'),
        startup: ['--output_base=${tmp.path}/out'],
      ),
    );
    stdout.writeln(
      '$app: ${after.values.fold(0, (a, b) => a + b)} actions now, ${before.values.fold(0, (a, b) => a + b)} at $base',
    );
    _problems.addAll(checkSameCounts(before, after));
  } finally {
    await _run('bazel', [
      '--output_base=${tmp.path}/out',
      'shutdown',
    ], cwd: root);
    await _run('git', ['worktree', 'remove', '--force', tree], cwd: root);
    await _run('chmod', ['-R', 'u+w', tmp.path]);
    tmp.deleteSync(recursive: true);
  }
}
