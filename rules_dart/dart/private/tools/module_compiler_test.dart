// Behaviour tests of the module compiler: what it writes for a set of small
// packages, compared byte for byte and by running the linked program. Nothing
// here reads a kernel: the files are compared whole, concatenated in link
// order and run by the SDK's VM.
//
// The tool under test is the one module actions run: the exec SDK's module
// compiler, built from the pinned sources of that SDK's tag (see
// `//dart/private:module_compiler_tools.bzl`).

import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';

import 'worker_test_encode.dart';

late String _tool;
late String _dartaotruntime;
late String _platform;
late String _dart;
late Directory _ws;

void _write(String path, String text) => File('${_ws.path}/$path')
  ..parent.createSync(recursive: true)
  ..writeAsStringSync(text);

/// A ring whose libraries' files sort differently from the way they import
/// each other (the first by file is not the first the front end loads), with
/// package and relative imports mixed: `c` imports `a`, `a` imports `d`, `d`
/// imports `b`, `b` imports `c`.
void _writeMixedRing(String dir) {
  const next = {'c': 'a', 'a': 'd', 'd': 'b', 'b': 'c'};
  var i = 0;
  for (final MapEntry(key: name, value: to) in next.entries) {
    final target = i.isEven
        ? 'package:kbig/src/mixed/mx_$to.dart'
        : 'mx_$to.dart';
    i++;
    _write('$dir/mx_$name.dart', '''
import '$target';

class X_$name {
  const X_$name();

  X_$to get next => const X_$to();
}
''');
  }
}

/// A class of a ring's library [name], which extends a class of [next] and
/// refers to both.
String _ringClass(int k, String name, String next) =>
    '''
class M${k}_$name extends A_$next {
  const M${k}_$name();
  int m$k(int x) => x + $k + fn_$next(x);
  A_$name get a$k => const A_$name();
  B_$next get b$k => const B_$next();
}
''';

/// Rings of libraries below [dir] that import each other in a cycle, of 2, 3,
/// 4, 5 and 10 libraries (a strongly connected group each, written as one
/// kernel): library `i` of a ring imports `i + 1` (the last imports the
/// first), extends and calls what it declares, and the first of each ring
/// uses the dependency `kdep` (`depFn`). [copies] sets how many sets of rings
/// are written, so a module can hold many.
void _writeCycleRings(String dir, {int copies = 1}) {
  for (var copy = 0; copy < copies; copy++) {
    for (final size in const [2, 3, 4, 5, 10]) {
      for (var i = 0; i < size; i++) {
        final name = 'r${copy}_${size}_$i';
        final next = 'r${copy}_${size}_${(i + 1) % size}';
        // A part file in the second library of a ring, a re-export in the
        // third.
        if (i == 1) {
          _write('$dir/${name}_p.dart', '''
part of '$name.dart';

int part_$name() => $i;
''');
        }
        _write('$dir/$name.dart', '''
import 'package:kdep/kdep.dart';
import '$next.dart';
${i == 1 ? "part '${name}_p.dart';" : ''}
${i == 2 ? "export '$next.dart' show A_$next;" : ''}

class A_$name {
  const A_$name();

  B_$next? get next => null;

  int run(int x) => ${i == 0 ? 'depFn(x)' : 'x'} + ${i == 0 ? 'depConst' : '$i'};
}

class B_$name extends A_$name {
  const B_$name();

  A_$next make() => const A_$next();
}

const k_$name = A_$next();
const List<Object> ks_$name = [k_$name, B_$next(), 1, 'a$i'];
const Map<String, Object> km_$name = {'a': k_$name, 'b': ks_$name};

int fn_$name(int x) => const B_$name().make().run(x) + fn_$next(x - 1);

${[for (var k = 0; k < 30; k++) _ringClass(k, name, next)].join('\n')}
''');
      }
    }
  }
}

Uint8List _read(String path) => File('${_ws.path}/$path').readAsBytesSync();

/// A run's standard output with Windows' `\r\n` as `\n`.
String _lines(ProcessResult result) =>
    (result.stdout as String).replaceAll('\r\n', '\n');

String _text(String path) => File('${_ws.path}/$path').readAsStringSync();

/// [entity]'s path below the workspace's directory [dir] (the workspace when
/// null), with `/` between its segments: a listing names what it finds with
/// the host's separator, a request and a list name it with `/`.
String _relative(FileSystemEntity entity, String? dir) => entity.path
    .substring('${_ws.path}/${dir == null ? '' : '$dir/'}'.length)
    .replaceAll(r'\', '/');

/// The kernels of the module directories [a] and [b] that differ, as the
/// index of `a` names them.
String _differingKernels(String a, String b) {
  final List<List<int>> left = _kernelsOf(a);
  final List<List<int>> right = _kernelsOf(b);
  final index = jsonDecode(_text('$a/index.json')) as Map<String, dynamic>;
  final List<Map<String, dynamic>> sccs = (index['sccs'] as List)
      .cast<Map<String, dynamic>>();
  return [
    for (var i = 0; i < left.length; i++)
      if (i >= right.length || !_sameBytes(left[i], right[i]))
        '$i ${[for (final String key in sccs[i].keys)
          if (key != 'offset' && key != 'length') '${sccs[i][key]}'].join(' ')}',
  ].join('; ');
}

List<String> _dills(String dir) => [
  for (final FileSystemEntity entity in Directory(
    '${_ws.path}/$dir',
  ).listSync()..sort((a, b) => a.path.compareTo(b.path)))
    if (entity.path.endsWith('.dill')) entity.uri.pathSegments.last,
];

/// The bytes of each kernel of the module [dir], in the order its index lists
/// them, wherever they are: a file of their own or a slice of a bundle.
List<List<int>> _kernelsOf(String dir) {
  final index = jsonDecode(_text('$dir/index.json')) as Map<String, dynamic>;
  return [
    for (final Map<String, dynamic> scc
        in (index['sccs'] as List).cast<Map<String, dynamic>>())
      if (scc['bundle'] case final String bundle)
        _read('$dir/$bundle').sublist(
          scc['offset'] as int,
          (scc['offset'] as int) + (scc['length'] as int),
        )
      else
        _read('$dir/${scc['dill']}'),
  ];
}

/// The request that compiles package [name] (every file below `<name>/lib`)
/// against the outlines of [deps], into `<out>/<name>.kmod` and
/// `<out>/<name>.koutline`. [inputs] maps a dependency to the directory it
/// is read from, when that is not its outline.
List<String> _moduleArgs(
  String name, {
  List<String> deps = const [],
  String out = 'out',
  Map<String, String> inputs = const {},
  List<String> extra = const [],
  Set<String> undeclared = const {},
}) {
  final List<String> files = [
    for (final FileSystemEntity entity in Directory(
      '${_ws.path}/$name/lib',
    ).listSync(recursive: true))
      if (entity.path.endsWith('.dart')) _relative(entity, '$name/lib'),
  ]..sort();
  return [
    ..._common('$out/$name.package_config.json', [name, ...deps]),
    for (final String dep in deps) ...[
      '--input-kmod',
      inputs[dep] ?? '$out/$dep.koutline',
    ],
    for (final String file in files) ...[
      '--source',
      'package:$name/$file',
      if (!undeclared.contains(file)) ...['--input-source', '$name/lib/$file'],
    ],
    '--output',
    '$out/$name.kmod',
    '--output-outline',
    '$out/$name.koutline',
    '--excluded-output',
    '$out/$name.excluded',
    '--unused-inputs-list',
    '$out/$name.unused',
    ...extra,
  ];
}

/// [_moduleArgs], writing the module's library digests to `<out>/<name>.klib`
/// (one per file below `<name>/lib`, keyed as the rules key it, and its
/// exported names in [shards] shards), with the digests of [digestDeps] as
/// inputs.
List<String> _digestArgs(
  String name, {
  List<String> deps = const [],
  List<String> digestDeps = const [],
  String out = 'out',
  int shards = 64,
}) => [
  ..._moduleArgs(name, deps: deps, out: out),
  '--output-library-digests',
  '$out/$name.klib',
  '--name-shards',
  '$shards',
  for (final FileSystemEntity entity in Directory(
    '${_ws.path}/$name/lib',
  ).listSync(recursive: true))
    if (entity.path.endsWith('.dart')) ...[
      '--library-digest',
      _relative(entity, null),
    ],
  for (final String dep in digestDeps) ...[
    '--input-library-digests',
    '$out/$dep.koutline',
    '$out/$dep.klib',
  ],
];

/// The lines of the unused-inputs list `<out>/<name>.unused`.
Set<String> _unused(String name, {String out = 'out'}) =>
    _text('$out/$name.unused').split('\n').where((l) => l.isNotEmpty).toSet();

/// The keys of the library digests [_unused] names, of any module.
Set<String> _unusedKeys(String name) => {
  for (final String line in _unused(name))
    if (RegExp(r'^out/[^/]+\.klib/(.*)$').firstMatch(line)?[1]
        case final String key when !key.startsWith('.'))
      key,
};

/// The name shards of `core` that [_unused] names.
Set<int> _unusedShards(String name) => {
  for (final String line in _unused(name))
    if (line.startsWith('out/core.klib/.names/'))
      int.parse(line.substring('out/core.klib/.names/'.length)),
};

/// The shard a module writes [name] in, among [shards]: FNV-1a of its bytes.
int _shardOf(String name, int shards) {
  var hash = 0x811c9dc5;
  for (final int byte in utf8.encode(name)) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash % shards;
}

void _edit(String path, String from, String to) {
  final String before = _text(path);
  expect(before, contains(from), reason: path);
  _write(path, before.replaceFirst(from, to));
}

void _append(String path, String text) => _write(path, '${_text(path)}\n$text');

/// The files below [dir], relative to it, each with its bytes.
Map<String, List<int>> _tree(String dir) => {
  for (final FileSystemEntity entity in Directory(
    '${_ws.path}/$dir',
  ).listSync(recursive: true))
    if (entity is File) _relative(entity, dir): entity.readAsBytesSync(),
};

/// Whether Bazel reruns [user], compiled with the digests of `core` into
/// `out`, after [edit] to `core`'s sources: `core` (into `edited`) and
/// [deps]'s other modules (into both) are compiled, and an input of [user]
/// changed that its unused-inputs list does not name.
///
/// An outline is one input, a tree; each file below `core.klib` is one.
bool _rerunsAfter(
  String user,
  void Function() edit, {
  List<String> deps = const ['core'],
}) {
  for (final String dep in deps.where((dep) => dep != 'core')) {
    _compile(_moduleArgs(dep));
    _compile(_moduleArgs(dep, out: 'edited'));
  }
  _compile(_digestArgs('core'));
  _compile(_digestArgs(user, deps: deps, digestDeps: ['core']));
  edit();
  _compile(_digestArgs('core', out: 'edited'));
  final Set<String> unused = _unused(user);
  final changed = <String>{
    for (final String dep in deps)
      if (!_sameTree('out/$dep.koutline', 'edited/$dep.koutline'))
        'out/$dep.koutline',
  };
  final Map<String, List<int>> before = _tree('out/core.klib');
  final Map<String, List<int>> after = _tree('edited/core.klib');
  for (final String file in {...before.keys, ...after.keys}) {
    final List<int>? a = before[file];
    final List<int>? b = after[file];
    if (a == null || b == null) {
      // A new or deleted file changes the action's inputs themselves.
      return true;
    }
    if (!_sameBytes(a, b)) changed.add('out/core.klib/$file');
  }
  return changed.difference(unused).isNotEmpty;
}

bool _sameTree(String a, String b) {
  final Map<String, List<int>> left = _tree(a);
  final Map<String, List<int>> right = _tree(b);
  return left.length == right.length &&
      left.entries.every(
        (entry) =>
            right[entry.key] != null &&
            _sameBytes(entry.value, right[entry.key]!),
      );
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// What compiling a dependant again, against the outlines in `edited`, gives.
enum _Recompiled { same, changed, fails }

/// Compiles [user] into `edited`, against `edited`'s outlines of [deps], and
/// compares its kernel and outline with those in `out`.
_Recompiled _recompile(String user, {List<String> deps = const ['core']}) {
  final ProcessResult result = _run(
    _digestArgs(user, deps: deps, digestDeps: ['core'], out: 'edited'),
  );
  if (result.exitCode != 0) return _Recompiled.fails;
  return _sameTree('out/$user.kmod', 'edited/$user.kmod') &&
          _sameTree('out/$user.koutline', 'edited/$user.koutline')
      ? _Recompiled.same
      : _Recompiled.changed;
}

/// The request that compiles the entry [main] against the outlines of [deps].
List<String> _entryArgs(
  String main, {
  required List<String> deps,
  String out = 'out',
  List<String> extra = const [],
}) => [
  ..._common('$out/entry.package_config.json', deps),
  for (final String dep in deps) ...['--input-kmod', '$out/$dep.koutline'],
  '--source',
  'org-dartlang-root:///$main',
  '--input-source',
  main,
  '--own-source-file',
  main,
  '--no-drop',
  '--output',
  '$out/entry.kmod',
  '--excluded-output',
  '$out/entry.excluded',
  '--unused-inputs-list',
  '$out/entry.unused',
  ...extra,
];

List<String> _common(String packageConfig, List<String> packages) => [
  '--target',
  'vm',
  '--dart-sdk-summary',
  _platform,
  '--packages-file',
  packageConfig,
  for (final String package in packages) ...['--record', '$package|$package|'],
  '--multi-root',
  '.',
  '--multi-root-scheme',
  'org-dartlang-root',
  '-Ddart.vm.product=false',
];

ProcessResult _run(List<String> args, {Map<String, String>? environment}) {
  final int out = args.indexOf('--output');
  Directory('${_ws.path}/${args[out + 1]}').parent.createSync(recursive: true);
  return Process.runSync(
    _dartaotruntime,
    [_tool, ...args],
    workingDirectory: _ws.path,
    environment: environment,
  );
}

void _compile(List<String> args) {
  final ProcessResult result = _run(args);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

/// Runs the program linked from [entry] and the kernels of [modules], the
/// entry first, as `kernel_link` orders them.
ProcessResult _runLinked(String entry, List<String> modules) {
  final bytes = BytesBuilder()..add(_read('$entry/entry.dill'));
  for (final module in modules) {
    for (final String dill in _dills(module)) {
      bytes.add(_read('$module/$dill'));
    }
  }
  File('${_ws.path}/app.dill').writeAsBytesSync(bytes.takeBytes());
  return Process.runSync(_dart, ['app.dill'], workingDirectory: _ws.path);
}

const _leaf = r'''
import 'src/shapes.dart';

export 'src/shapes.dart';

/// Greets [name].
String greet(String name, {String punctuation = '!'}) {
  return 'hello $name$punctuation ${_twice(defaultSides)}';
}

int _twice(int n) => n * 2;

const int defaultSides = 4;

final List<int> cache = [1, 2, 3];

class Counter {
  int count = 0;

  int next() {
    count += 1;
    return count;
  }
}
''';

const _shapes = '''
class Point {
  const Point(this.x, this.y);

  final int x;
  final int y;
}
''';

const _mixins = '''
mixin Loud {
  String shout(String text) {
    if (text.isEmpty) throw StateError('nothing to shout');
    return text.toUpperCase();
  }
}
''';

const _mid = r'''
import 'package:leaf/leaf.dart';
import 'package:leaf/mixins.dart';

class Speaker with Loud {
  const Speaker();
}

const origin = Point(0, 0);

String announce(String name) =>
    const Speaker().shout(greet(name)) + ' ${origin.x} ${Counter().next()}';
''';

const _top = '''
import 'package:mid/mid.dart';

String headline() => announce('top');
''';

const _main = r'''
import 'package:mid/mid.dart';
import 'package:top/top.dart';

void main() {
  print(headline());
  try {
    const Speaker().shout('');
  } on StateError catch (error, stack) {
    print(error.message);
    print(stack.toString().split('\n').first);
  }
}
''';

/// A persistent worker of the module compiler, driven as Bazel drives one:
/// one request at a time, each answered with its exit code and output.
/// [log] is what the worker wrote to stderr, which Bazel keeps as the
/// worker's log.
class _Worker {
  _Worker._(this._process) {
    _process.stdout.listen(_bytes.addAll);
    _process.stderr.transform(utf8.decoder).listen(_log.write);
  }

  static Future<_Worker> start({List<String> flags = const []}) async =>
      _Worker._(
        await Process.start(_dartaotruntime, [
          _tool,
          '--persistent_worker',
          ...flags,
        ], workingDirectory: _ws.path),
      );

  final Process _process;
  final List<int> _bytes = [];
  final StringBuffer _log = StringBuffer();

  String get log => '$_log';

  Future<({int exitCode, String output})> request(List<String> args) async {
    final int out = args.indexOf('--output');
    Directory('${_ws.path}/${args[out + 1]}').parent
        .createSync(recursive: true);
    final Uint8List payload = encodeWorkRequestForTest(
      arguments: args,
      inputs: const {},
    );
    _process.stdin
      ..add(encodeVarintForTest(payload.length))
      ..add(payload);
    await _process.stdin.flush();
    while (true) {
      final ({int at, int value})? length = _varint(_bytes, 0);
      if (length != null && _bytes.length >= length.at + length.value) {
        final List<int> frame = _bytes.sublist(
          length.at,
          length.at + length.value,
        );
        _bytes.removeRange(0, length.at + length.value);
        return _response(frame);
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<int> close() async {
    await _process.stdin.close();
    return await _process.exitCode;
  }

  static ({int at, int value})? _varint(List<int> bytes, int start) {
    var value = 0;
    var at = start;
    for (var shift = 0; at < bytes.length; shift += 7) {
      final int byte = bytes[at++];
      value |= (byte & 0x7f) << shift;
      if (byte < 0x80) return (at: at, value: value);
    }
    return null;
  }

  /// The exit code (field 1) and output (field 2) of a `WorkResponse`.
  static ({int exitCode, String output}) _response(List<int> frame) {
    var exitCode = 0;
    var output = '';
    var at = 0;
    while (at < frame.length) {
      final ({int at, int value}) tag = _varint(frame, at)!;
      final ({int at, int value}) value = _varint(frame, tag.at)!;
      at = value.at;
      if (tag.value & 7 == 2) {
        if (tag.value >> 3 == 2) {
          output = utf8.decode(frame.sublist(at, at + value.value));
        }
        at += value.value;
      } else if (tag.value >> 3 == 1) {
        exitCode = value.value;
      }
    }
    return (exitCode: exitCode, output: output);
  }
}

/// A plugin's platform interface, as `package:plugin_platform_interface`
/// shapes one: the class every implementation extends, with a named token.
const _pluginInterface = '''
abstract class PlatformInterface {
  PlatformInterface({required Object token}) : _token = token;

  final Object _token;

  Object get token => _token;
}
''';

/// A package that extends it with a `super(...)` initializer, as every
/// `*_platform_interface` package does.
const _pluginPlatform = '''
import 'package:plugin/plugin.dart';

abstract class CookiePlatform extends PlatformInterface {
  CookiePlatform() : super(token: _token);

  static final Object _token = Object();
}
''';

void _writeClosure() {
  _write('leaf/lib/leaf.dart', _leaf);
  _write('leaf/lib/src/shapes.dart', _shapes);
  _write('leaf/lib/mixins.dart', _mixins);
  _write('mid/lib/mid.dart', _mid);
  _write('top/lib/top.dart', _top);
  _write('app/main.dart', _main);
}

void main(List<String> args) {
  final runfiles = Runfiles.create();
  final tools = jsonDecode(
    File(runfiles.rlocation(args.single)).readAsStringSync(),
  ) as Map<String, dynamic>;
  String tool(String key) =>
      File(runfiles.rlocation(tools[key] as String)).absolute.path;
  _tool = tool('module_compiler');
  _dartaotruntime = tool('dartaotruntime');
  _platform = tool('platform');
  _dart = tool('dart');

  setUp(() {
    _ws = Directory.systemTemp.createTempSync('module_compiler_test_');
    _writeClosure();
  });

  tearDown(() {
    _ws.deleteSync(recursive: true);
  });

  group('an outline', () {
    // What an edit to `leaf.dart` does to the module's outline: only an edit
    // a dependant can observe changes it, so only that edit recompiles the
    // dependants. The kernel changes with every one of them.
    final edits = <String, (String Function(String), bool)>{
      'a body edit of a function': (
        (s) => s.replaceFirst("'hello ", "'good day "),
        false,
      ),
      'a body edit of a method': (
        (s) => s.replaceFirst('count += 1;', 'count += 2;'),
        false,
      ),
      'a body edit of a private function': (
        (s) => s.replaceFirst('n * 2', 'n + n'),
        false,
      ),
      'a comment that moves every line': (
        (s) => '// A comment.\n// And another.\n$s',
        false,
      ),
      'a doc comment': (
        (s) =>
            s.replaceFirst('/// Greets [name].', '/// Says hello to [name].'),
        false,
      ),
      'an initializer of the same type': (
        (s) => s.replaceFirst('[1, 2, 3]', '[4, 5]'),
        false,
      ),
      'a changed signature': (
        (s) => s.replaceFirst(
          'String greet(String name,',
          'String greet(Object name,',
        ),
        true,
      ),
      'a changed default value': (
        (s) => s.replaceFirst("punctuation = '!'", "punctuation = '?'"),
        true,
      ),
      'a changed const value': (
        (s) => s.replaceFirst('defaultSides = 4', 'defaultSides = 5'),
        true,
      ),
      'an initializer that changes the inferred type': (
        (s) => s
            .replaceFirst('[1, 2, 3]', '[1.5]')
            .replaceFirst('List<int> cache', 'cache'),
        true,
      ),
      'a new public function': ((s) => '$s\nint added() => 1;\n', true),
      // Private members are part of the outline: a dependant's classes can
      // inherit them.
      'a new private function': ((s) => '$s\nint _added() => 1;\n', true),
    };
    for (final MapEntry<String, (String Function(String), bool)> edit
        in edits.entries) {
      final (String Function(String) apply, bool changes) = edit.value;
      test(
        '${changes ? 'changes' : 'is byte-identical'} after ${edit.key}',
        () {
          _compile(_moduleArgs('leaf'));
          final Uint8List outline = _read('out/leaf.koutline/outline.dill');
          final Uint8List kernel = _read('out/leaf.kmod/1.dill');
          final String edited = apply(_leaf);
          expect(edited, isNot(_leaf), reason: 'the edit must apply');
          _write('leaf/lib/leaf.dart', edited);
          _compile(_moduleArgs('leaf', out: 'edited'));
          expect(
            _read('edited/leaf.koutline/outline.dill'),
            changes ? isNot(outline) : outline,
          );
          expect(_read('edited/leaf.kmod/1.dill'), isNot(kernel));
        },
      );
    }

    test('keeps a mixin whole, so a body edit of one changes it', () {
      _compile(_moduleArgs('leaf'));
      final Uint8List outline = _read('out/leaf.koutline/outline.dill');
      _write(
        'leaf/lib/mixins.dart',
        _mixins.replaceFirst('toUpperCase', 'toLowerCase'),
      );
      _compile(_moduleArgs('leaf', out: 'edited'));
      expect(_read('edited/leaf.koutline/outline.dill'), isNot(outline));
    });
  });

  group('a closed outline', () {
    const closed = ['--write-closure'];

    Map<String, dynamic> index(String name) =>
        jsonDecode(_text('out/$name.koutline/index.json'))
            as Map<String, dynamic>;

    test('carries the modules its declarations name, and no others', () {
      _compile(_moduleArgs('leaf', extra: closed));
      _compile(_moduleArgs('mid', deps: ['leaf'], extra: closed));
      _compile(_moduleArgs('top', deps: ['mid'], extra: closed));
      expect(index('leaf')['closure'], isEmpty);
      expect(index('leaf')['refs'], isEmpty);
      // `mid` mixes in `Loud` and keeps a const `Point`: it names `leaf`.
      expect(index('mid')['closure'], [index('leaf')['id']]);
      expect(index('mid')['refs'], [
        'package:leaf/mixins.dart',
        'package:leaf/src/shapes.dart',
      ]);
      // `top` uses `mid` in a body only: its outline names nothing.
      expect(index('top')['closure'], isEmpty);
      expect(index('top')['refs'], isEmpty);
      final id = index('leaf')['id'] as String;
      expect(
        _read('out/mid.koutline/closure/$id/outline.dill'),
        _read('out/leaf.koutline/outline.dill'),
      );
    });

    test('a dependant compiles against a module whose imports it does not '
        'carry', () {
      // `body` imports `leaf` and uses it in a body only: its outline names
      // nothing of `leaf`, so a dependant has no `leaf` to bind its import to.
      _write('body/lib/body.dart', '''
import 'package:leaf/leaf.dart';

String shout() => greet('body');
''');
      _write('user/lib/user.dart', '''
import 'package:body/body.dart';

String twice() => shout() + shout();
''');
      _compile(_moduleArgs('leaf', extra: closed));
      _compile(_moduleArgs('body', deps: ['leaf'], extra: closed));
      expect(index('body')['closure'], isEmpty);
      _compile(_moduleArgs('user', deps: ['body'], extra: closed));
      _compile(
        _moduleArgs(
          'user',
          deps: ['leaf', 'body'],
          out: 'full',
          inputs: {'leaf': 'out/leaf.koutline', 'body': 'out/body.koutline'},
        ),
      );
      for (final String dill in _dills('full/user.kmod')) {
        expect(_read('out/user.kmod/$dill'), _read('full/user.kmod/$dill'));
      }
    });

    test('a library only another library of its module imports, and one a '
        'facade re-exports, stay loadable', () {
      // The shape of `material_color_utilities`: `result.dart` is reached by
      // the facade's export and by `impl.dart`'s import only, and a dependant
      // names `Result` in a signature.
      _write('facade/lib/src/result.dart', '''
class Result {
  const Result();

  int get v => 7;
}
''');
      _write('facade/lib/src/impl.dart', """
import 'result.dart';

Future<Result> runImpl() async => const Result();
""");
      _write('facade/lib/facade.dart', """
export 'src/impl.dart';
export 'src/result.dart';
""");
      _write('client/lib/client.dart', """
import 'package:facade/facade.dart';

Future<Result> client() async {
  final Result r = await runImpl();
  return r;
}
""");
      _compile(_moduleArgs('facade', extra: closed));
      _compile(_moduleArgs('client', deps: ['facade'], extra: closed));
      _compile(
        _moduleArgs(
          'client',
          deps: ['facade'],
          out: 'full',
          inputs: {'facade': 'out/facade.koutline'},
        ),
      );
      for (final String dill in _dills('full/client.kmod')) {
        expect(_read('out/client.kmod/$dill'), _read('full/client.kmod/$dill'));
      }
    });

    test('an export of a library of another module is carried', () {
      // `reexport` only re-exports `Point` from `leaf`: a dependant that
      // names `Point` binds it through `reexport`'s outline.
      _write('reexport/lib/reexport.dart', """
export 'package:leaf/src/shapes.dart';
""");
      _write('client/lib/client.dart', """
import 'package:reexport/reexport.dart';

const Point origin = Point(0, 0);
""");
      _compile(_moduleArgs('leaf', extra: closed));
      _compile(_moduleArgs('reexport', deps: ['leaf'], extra: closed));
      expect(index('reexport')['closure'], [index('leaf')['id']]);
      expect(index('reexport')['refs'], ['package:leaf/src/shapes.dart']);
      _compile(_moduleArgs('client', deps: ['reexport'], extra: closed));
    });

    test('a static module is carried by no outline, and a dependant that '
        'declares it compiles to the same bytes', () {
      _compile(_moduleArgs('leaf', extra: ['--static-outline']));
      expect(index('leaf')['static'], isTrue);
      _compile(_moduleArgs('mid', deps: ['leaf'], extra: closed));
      // `mid` names `leaf`'s classes, and carries none of it.
      expect(index('mid')['closure'], isEmpty);
      expect(index('mid')['refs'], isNotEmpty);
      final carried = Directory('${_ws.path}/out/mid.koutline/closure');
      expect(
        carried.existsSync() ? carried.listSync() : <FileSystemEntity>[],
        isEmpty,
      );
      _compile(_moduleArgs('top', deps: ['leaf', 'mid'], extra: closed));
      _compile(
        _moduleArgs(
          'top',
          deps: ['leaf', 'mid'],
          out: 'full',
          inputs: {'leaf': 'out/leaf.koutline', 'mid': 'out/mid.koutline'},
        ),
      );
      for (final String dill in _dills('full/top.kmod')) {
        expect(_read('out/top.kmod/$dill'), _read('full/top.kmod/$dill'));
      }
    });

    test('compiles a dependant to the bytes the whole closure gives', () {
      _compile(_moduleArgs('leaf', extra: closed));
      _compile(_moduleArgs('mid', deps: ['leaf'], extra: closed));
      _compile(_moduleArgs('top', deps: ['leaf', 'mid']));
      _compile(
        _moduleArgs(
          'top',
          deps: ['mid'],
          out: 'direct',
          inputs: {'mid': 'out/mid.koutline'},
        ),
      );
      expect(_dills('direct/top.kmod'), _dills('out/top.kmod'));
      for (final String dill in _dills('out/top.kmod')) {
        expect(_read('direct/top.kmod/$dill'), _read('out/top.kmod/$dill'));
      }
      expect(
        _read('direct/top.koutline/outline.dill'),
        _read('out/top.koutline/outline.dill'),
      );
    });

    test('a dependant reads a carried module, and its unused list keeps the '
        'carrier', () {
      _compile(_moduleArgs('leaf', extra: closed));
      _compile(_moduleArgs('mid', deps: ['leaf'], extra: closed));
      // `top` builds on `Speaker`, which mixes in a carried `Loud`.
      _write('top/lib/top.dart', """
import 'package:mid/mid.dart';

class Loudest extends Speaker {
  const Loudest();
}
""");
      _compile(_moduleArgs('top', deps: ['mid'], extra: closed));
      expect(_text('out/top.unused'), '');
    });

    test(
      'a dependant of a closed outline that is not read leaves it unused',
      () {
        _write('top/lib/top.dart', "String headline() => 'alone';\n");
        _compile(_moduleArgs('leaf', extra: closed));
        _compile(_moduleArgs('mid', deps: ['leaf'], extra: closed));
        _compile(_moduleArgs('top', deps: ['mid'], extra: closed));
        expect(_text('out/top.unused'), 'out/mid.koutline\n');
      },
    );

    test(
      'an outline that records no refs carries every module it was given',
      () {
        _write('top/lib/top.dart', '''
import 'package:mid/mid.dart';

class Loudest extends Speaker {
  const Loudest();
}
''');
        _compile(_moduleArgs('leaf'));
        _compile(_moduleArgs('mid', deps: ['leaf']));
        _compile(_moduleArgs('top', deps: ['leaf', 'mid'], extra: closed));
        expect(index('top')['closure'], hasLength(2));
      },
    );
  });

  test('kernels are byte-identical compiled against outlines and against '
      'full kernels', () {
    _compile(_moduleArgs('leaf'));
    _compile(_moduleArgs('mid', deps: ['leaf']));
    _compile(_moduleArgs('top', deps: ['leaf', 'mid']));
    // Each dependency once more as its whole kernels in one file, named by an
    // index as an outline is.
    for (final name in ['leaf', 'mid']) {
      final bytes = BytesBuilder();
      for (final String dill in _dills('out/$name.kmod')) {
        bytes.add(_read('out/$name.kmod/$dill'));
      }
      File('${_ws.path}/out/$name.full/full.dill')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(bytes.takeBytes());
      _write(
        'out/$name.full/index.json',
        jsonEncode({
          'version': 2,
          'outline': 'full.dill',
          'excluded': <String>[],
        }),
      );
    }
    const full = {'leaf': 'out/leaf.full', 'mid': 'out/mid.full'};
    _compile(_moduleArgs('mid', deps: ['leaf'], out: 'full', inputs: full));
    _compile(
      _moduleArgs('top', deps: ['leaf', 'mid'], out: 'full', inputs: full),
    );
    for (final name in ['mid', 'top']) {
      expect(_dills('full/$name.kmod'), _dills('out/$name.kmod'));
      for (final String dill in _dills('out/$name.kmod')) {
        expect(
          _read('full/$name.kmod/$dill'),
          _read('out/$name.kmod/$dill'),
          reason: '$name $dill',
        );
      }
      expect(
        _read('full/$name.koutline/outline.dill'),
        _read('out/$name.koutline/outline.dill'),
      );
    }
  });

  test('a linked closure runs, with the position of a mixed-in member', () {
    _compile(_moduleArgs('leaf'));
    _compile(_moduleArgs('mid', deps: ['leaf']));
    _compile(_moduleArgs('top', deps: ['leaf', 'mid']));
    _compile(_entryArgs('app/main.dart', deps: ['leaf', 'mid', 'top']));
    final ProcessResult result = _runLinked('out/entry.kmod', [
      'out/leaf.kmod',
      'out/mid.kmod',
      'out/top.kmod',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final List<String> lines = const LineSplitter().convert(
      result.stdout as String,
    );
    expect(lines[0], 'HELLO TOP! 8 0 1');
    expect(lines[1], 'nothing to shout');
    // The frame of the member `Speaker` took from `Loud`, in another module.
    expect(lines[2], contains('package:leaf/mixins.dart:3:23'));
  });

  group('an entry point a dependency module defines', () {
    // An app's `lib/main.dart` that its library lists: the entry names it by
    // its `package:` URI and declares no file for it.
    List<String> linkedEntry(List<String> deps) => [
      ..._common('out/entry.package_config.json', deps),
      for (final String dep in deps) ...['--input-kmod', 'out/$dep.koutline'],
      '--source',
      'package:app/main.dart',
      '--no-drop',
      '--output',
      'out/entry.kmod',
      '--excluded-output',
      'out/entry.excluded',
      '--unused-inputs-list',
      'out/entry.unused',
    ];

    setUp(() {
      _write(
        'app/lib/main.dart',
        _main.replaceFirst(
          'void main() {',
          "void main() {\n  print(StackTrace.current.toString().split('\\n').first);",
        ),
      );
    });

    test("runs that library's main, under its package: URI, compiled once", () {
      _compile(_moduleArgs('leaf'));
      _compile(_moduleArgs('mid', deps: ['leaf']));
      _compile(_moduleArgs('top', deps: ['leaf', 'mid']));
      _compile(_moduleArgs('app', deps: ['leaf', 'mid', 'top']));
      _compile(linkedEntry(['leaf', 'mid', 'top', 'app']));
      // The entry defines no library: `main.dart` is the app module's.
      final index = jsonDecode(_text('out/entry.kmod/index.json')) as Map;
      final kernel = (index['sccs'] as List).single as Map;
      expect(kernel['imports'], ['app/lib/main.dart']);
      // The app module is used: the program's `main` is there.
      expect(_text('out/entry.unused'), isNot(contains('app.koutline')));
      final ProcessResult result = _runLinked('out/entry.kmod', [
        'out/app.kmod',
        'out/leaf.kmod',
        'out/mid.kmod',
        'out/top.kmod',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final List<String> lines = const LineSplitter().convert(
        result.stdout as String,
      );
      expect(lines[0], contains('main (package:app/main.dart:5:'));
      expect(lines[1], 'HELLO TOP! 8 0 1');
    });

    test('fails when the library declares no main', () {
      _write('app/lib/main.dart', "String notMain() => 'x';\n");
      _compile(_moduleArgs('leaf'));
      _compile(_moduleArgs('app', deps: ['leaf']));
      final ProcessResult result = _run(linkedEntry(['leaf', 'app']));
      expect(result.exitCode, 1);
      expect(
        result.stderr,
        contains(
          'the entry point package:app/main.dart declares no '
          'top-level `main`',
        ),
      );
    });

    test('fails when no dependency module defines it', () {
      _compile(_moduleArgs('leaf'));
      final ProcessResult result = _run(linkedEntry(['leaf']));
      expect(result.exitCode, isNot(0));
    });
  });

  test('the same request gives the same bytes in a worker and by itself, '
      'whatever order names the inputs', () async {
    _compile(_moduleArgs('leaf'));
    _compile(_moduleArgs('mid', deps: ['leaf']));
    _compile(_moduleArgs('top', deps: ['leaf', 'mid']));
    final Process worker = await Process.start(_dartaotruntime, [
      _tool,
      '--persistent_worker',
    ], workingDirectory: _ws.path);
    final responses = <int>[];
    worker.stdout.listen(responses.addAll);
    Future<void> request(List<String> args) async {
      final int out = args.indexOf('--output');
      Directory('${_ws.path}/${args[out + 1]}').parent
          .createSync(recursive: true);
      final Uint8List payload = encodeWorkRequestForTest(
        arguments: args,
        inputs: const {},
      );
      final int before = responses.length;
      worker.stdin
        ..add(encodeVarintForTest(payload.length))
        ..add(payload);
      await worker.stdin.flush();
      while (responses.length == before) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    await request(_moduleArgs('leaf', out: 'warm'));
    await request(_moduleArgs('mid', deps: ['leaf'], out: 'warm'));
    // The dependencies named in the other order.
    await request(_moduleArgs('top', deps: ['mid', 'leaf'], out: 'warm'));
    await worker.stdin.close();
    expect(await worker.exitCode, 0);
    for (final name in ['leaf', 'mid', 'top']) {
      for (final String dill in _dills('out/$name.kmod')) {
        expect(
          _read('warm/$name.kmod/$dill'),
          _read('out/$name.kmod/$dill'),
          reason: '$name $dill',
        );
      }
      expect(
        _read('warm/$name.koutline/outline.dill'),
        _read('out/$name.koutline/outline.dill'),
      );
    }
  });

  group('a worker that keeps the front end state', () {
    setUp(() {
      _write('plugin/lib/plugin.dart', _pluginInterface);
      _write('platform/lib/platform.dart', _pluginPlatform);
      // One module in two configurations, as `bazel-out/k8-dbg` and
      // `bazel-out/k8-dbg-ST-<hash>` hold it in one build: the same
      // libraries, in outlines under two paths.
      _compile(_moduleArgs('plugin', out: 'x'));
      _compile(_moduleArgs('plugin', out: 'y'));
      _compile(_moduleArgs('platform', deps: ['plugin'], out: 'x'));
    });

    // The shortest sequence of the crash that `e2e/android_plugins` showed
    // in a worker (`Null check operator used on a null value` in
    // `InferenceVisitorImpl.visitInternalSuperInitializer`): each
    // configuration's outline loaded twice, alternating. The last request
    // reused the first outline of `x` while the library's references pointed
    // into the outline of `y` loaded after it.
    test('compiles a module against one configuration after the other, '
        'alternating, as by itself', () async {
      final _Worker worker = await _Worker.start();
      for (final (int i, String config) in ['y', 'x', 'y', 'x'].indexed) {
        final ({int exitCode, String output}) result = await worker.request(
          _moduleArgs(
            'platform',
            deps: ['plugin'],
            out: 'w$i',
            inputs: {'plugin': '$config/plugin.koutline'},
          ),
        );
        expect(result.exitCode, 0, reason: 'request $i: ${result.output}');
        for (final String dill in _dills('x/platform.kmod')) {
          expect(
            _read('w$i/platform.kmod/$dill'),
            _read('x/platform.kmod/$dill'),
            reason: 'request $i, $dill',
          );
        }
      }
      expect(await worker.close(), 0);
      expect(worker.log, isNot(contains('module_compiler:')));
    });

    test('compiles a request again from a fresh state when the kept one '
        'throws, and says so in its log', () async {
      final _Worker worker = await _Worker.start();
      final ({int exitCode, String output}) poisoned = await worker.request(
        _moduleArgs(
          'platform',
          deps: ['plugin'],
          out: 'w0',
          inputs: {'plugin': 'x/plugin.koutline'},
          extra: ['--poison-state-for-test'],
        ),
      );
      expect(poisoned.exitCode, 0, reason: poisoned.output);
      final ({int exitCode, String output}) result = await worker.request(
        _moduleArgs(
          'platform',
          deps: ['plugin'],
          out: 'w1',
          inputs: {'plugin': 'x/plugin.koutline'},
        ),
      );
      expect(result.exitCode, 0, reason: result.output);
      // One line for whoever builds, without the trace.
      expect(
        result.output,
        'module_compiler: recovered from an internal front-end error in '
        'w1/platform.kmod by compiling it again from a fresh state; the '
        'details are in the DartKernel worker log (bazel-workers/ in the '
        'output base). Please report it.\n',
      );
      for (final String dill in _dills('x/platform.kmod')) {
        expect(_read('w1/platform.kmod/$dill'), _read('x/platform.kmod/$dill'));
      }
      // The state the retry made is a good one: the next request uses it.
      final ({int exitCode, String output}) next = await worker.request(
        _moduleArgs(
          'platform',
          deps: ['plugin'],
          out: 'w2',
          inputs: {'plugin': 'x/plugin.koutline'},
        ),
      );
      expect(next.exitCode, 0, reason: next.output);
      expect(await worker.close(), 0);
      final String log = worker.log;
      expect(log, contains('an internal error of the front end'));
      expect(log, contains('poisoned by a test'));
      expect(log, contains('request: w1/platform.kmod'));
      expect(log, contains('served before: w0/platform.kmod'));
      expect(
        'an internal error of the front end'.allMatches(log),
        hasLength(1),
      );
    });

    test('fails a request that throws from a fresh state too, with both '
        'traces', () async {
      _write(
        'bad/plugin.koutline/index.json',
        '{"version": 2, "outline": "outline.dill", "excluded": []}\n',
      );
      _write('bad/plugin.koutline/outline.dill', 'not a kernel file');
      final _Worker worker = await _Worker.start();
      final ({int exitCode, String output}) result = await worker.request(
        _moduleArgs(
          'platform',
          deps: ['plugin'],
          out: 'w0',
          inputs: {'plugin': 'bad/plugin.koutline'},
        ),
      );
      expect(result.exitCode, 1);
      expect(
        result.output,
        contains('the same request from a fresh state failed too'),
      );
      expect(await worker.close(), 0);
      expect(worker.log, isNot(contains('an internal error of the front end')));
    });

    group('with --worker-timing', () {
      /// The request for `platform` against the outline of `plugin` in `x`,
      /// into [out], with the extra arguments [extra].
      List<String> platform(String out, [List<String> extra = const []]) =>
          _moduleArgs(
            'platform',
            deps: ['plugin'],
            out: out,
            inputs: {'plugin': 'x/plugin.koutline'},
            extra: extra,
          );

      /// The start of the line for a request into [out] that compiled, up to
      /// its facts.
      String phases(String out) =>
          'module_compiler: timing $out/platform.kmod '
          r'total=\d+ms read=\d+ms init=\d+ms compile=\d+ms check=\d+ms '
          r'write=\d+ms';
      const rss = r'rss=\d+MB';

      test('writes one line per request: the phases, and whether the state '
          'was kept or why it started over', () async {
        final _Worker worker = await _Worker.start(flags: ['--worker-timing']);
        // Two environments stay loaded; a third evicts the oldest.
        for (final (String out, List<String> extra) in [
          ('w0', const <String>[]),
          ('w1', const <String>[]),
          ('w2', ['-Da=1']),
          ('w3', ['-Db=1']),
          ('w4', const <String>[]),
        ]) {
          final ({int exitCode, String output}) result = await worker.request(
            platform(out, extra),
          );
          expect(result.exitCode, 0, reason: '$out: ${result.output}');
        }
        expect(await worker.close(), 0);
        expect(const LineSplitter().convert(worker.log), [
          matches(
            RegExp(
              '^${phases('w0')} state=fresh outlines=1 passes=1 loaded=1 '
              'exit=0 $rss '
              r'reason=cold-start: the first request of this worker$',
            ),
          ),
          matches(
            RegExp(
              '^${phases('w1')} state=kept outlines=1 passes=1 loaded=0 '
              'exit=0 $rss\$',
            ),
          ),
          matches(
            RegExp(
              '^${phases('w2')} state=fresh outlines=1 passes=1 loaded=1 '
              'exit=0 $rss reason=new: the first request for this target '
              r'and environment \(the worker keeps 2\)$',
            ),
          ),
          matches(
            RegExp(
              '^${phases('w3')} state=fresh outlines=1 evicted=1 passes=1 '
              'loaded=1 exit=0 $rss reason=new: ',
            ),
          ),
          matches(
            RegExp(
              '^${phases('w4')} state=fresh outlines=1 evicted=1 passes=1 '
              'loaded=1 exit=0 $rss reason=evicted: requests for 2 other '
              'targets or environments came since '
              r'\(the worker keeps 2\)$',
            ),
          ),
        ]);
      });

      test('names a retry from a fresh state, and a state the memory '
          'budget dropped', () async {
        final _Worker worker = await _Worker.start(
          flags: ['--worker-timing', '--max-rss-mb=1'],
        );
        for (final (String out, List<String> extra) in [
          ('w0', ['--poison-state-for-test']),
          ('w1', const <String>[]),
        ]) {
          final ({int exitCode, String output}) result = await worker.request(
            platform(out, extra),
          );
          expect(result.exitCode, 0, reason: '$out: ${result.output}');
        }
        expect(await worker.close(), 0);
        final List<String> lines = [
          for (final String line in const LineSplitter().convert(worker.log))
            if (line.startsWith('module_compiler: timing ')) line,
        ];
        expect(lines, [
          matches(RegExp(' dropped=all exit=0 $rss reason=cold-start: ')),
          matches(
            RegExp(
              r' state=fresh .* reason=max-rss: the worker held \d+ MB '
              r'after a request, over --max-rss-mb=1$',
            ),
          ),
        ]);

        // Without the budget, the poisoned state is kept and the next
        // request compiles again from a fresh one.
        final _Worker again = await _Worker.start(flags: ['--worker-timing']);
        for (final (String out, List<String> extra) in [
          ('w2', ['--poison-state-for-test']),
          ('w3', const <String>[]),
        ]) {
          final ({int exitCode, String output}) result = await again.request(
            platform(out, extra),
          );
          expect(result.exitCode, 0, reason: '$out: ${result.output}');
        }
        expect(await again.close(), 0);
        expect(
          [
            for (final String line in const LineSplitter().convert(again.log))
              if (line.startsWith('module_compiler: timing ')) line,
          ].last,
          matches(
            RegExp(
              r'^module_compiler: timing w3/platform\.kmod total=\d+ms '
              r'read=\d+ms failed=\d+ms init=\d+ms .* state=fresh .* '
              'reason=retry: an internal front-end error, compiled again '
              'from a fresh state '
              r'\(Bad state: the front-end state was poisoned by a test\)$',
            ),
          ),
        );
      });

      test('over --evict-others-above-mb, as the rules pass it, drops the '
          'states of other environments and never the one in use, with the '
          'last one given', () async {
        final _Worker worker = await _Worker.start(
          flags: [
            '--worker-timing',
            '--evict-others-above-mb=1',
            '--evict-others-above-mb=100',
          ],
        );
        // Each request says what the worker holds after it, in MB.
        for (final (String out, List<String> extra) in [
          ('w0', ['--rss-mb-for-test', '50']),
          ('w1', ['-Da=1', '--rss-mb-for-test', '150']),
          ('w2', ['-Da=1', '--rss-mb-for-test', '150']),
          ('w3', ['-Da=1', '--rss-mb-for-test', '150']),
          ('w4', ['--rss-mb-for-test', '50']),
        ]) {
          final ({int exitCode, String output}) result = await worker.request(
            platform(out, extra),
          );
          expect(result.exitCode, 0, reason: '$out: ${result.output}');
        }
        expect(await worker.close(), 0);
        expect(const LineSplitter().convert(worker.log), [
          matches(RegExp('^${phases('w0')} state=fresh .* exit=0 rss=50MB ')),
          // Over it with two states: the other environment's goes.
          matches(
            RegExp(
              '^${phases('w1')} state=fresh .* dropped=others exit=0 '
              'rss=150MB reason=new: ',
            ),
          ),
          // Over it with only the state in use: that one stays.
          matches(
            RegExp(
              '^${phases('w2')} state=kept .* loaded=0 exit=0 rss=150MB\$',
            ),
          ),
          matches(
            RegExp(
              '^${phases('w3')} state=kept .* loaded=0 exit=0 rss=150MB\$',
            ),
          ),
          matches(
            RegExp(
              '^${phases('w4')} state=fresh .* reason=max-rss: the worker '
              'held 150 MB after a request, over '
              r'--evict-others-above-mb=100$',
            ),
          ),
        ]);
      });

      test('over an explicit --max-rss-mb, drops the states of other '
          'environments first, and the one in use only when it is alone, '
          'with the last one given, whatever --evict-others-above-mb '
          'says', () async {
        final _Worker worker = await _Worker.start(
          flags: [
            '--worker-timing',
            '--evict-others-above-mb=2048',
            '--max-rss-mb=1',
            '--max-rss-mb=100',
          ],
        );
        // Each request says what the worker holds after it, in MB.
        for (final (String out, List<String> extra) in [
          ('w0', ['--rss-mb-for-test', '50']),
          ('w1', ['-Da=1', '--rss-mb-for-test', '150']),
          ('w2', ['-Da=1', '--rss-mb-for-test', '50']),
          ('w3', ['--rss-mb-for-test', '150']),
          ('w4', ['--rss-mb-for-test', '150']),
          ('w5', ['--rss-mb-for-test', '50']),
        ]) {
          final ({int exitCode, String output}) result = await worker.request(
            platform(out, extra),
          );
          expect(result.exitCode, 0, reason: '$out: ${result.output}');
        }
        expect(await worker.close(), 0);
        const dropped =
            'reason=max-rss: the worker held 150 MB after a request, over '
            r'--max-rss-mb=100$';
        expect(const LineSplitter().convert(worker.log), [
          // Within budget: the state stays.
          matches(RegExp('^${phases('w0')} state=fresh .* exit=0 rss=50MB ')),
          // Over it with two states: the other environment's goes.
          matches(
            RegExp(
              '^${phases('w1')} state=fresh .* dropped=others exit=0 '
              'rss=150MB reason=new: ',
            ),
          ),
          matches(RegExp('^${phases('w2')} state=kept ')),
          matches(RegExp('^${phases('w3')} state=fresh .* $dropped')),
          // Over it with only the state in use: that one goes too.
          matches(RegExp('^${phases('w4')} state=kept .* dropped=all ')),
          matches(RegExp('^${phases('w5')} state=fresh .* $dropped')),
        ]);
      });

      test('is on in a compile by itself with $_timingEnv=1, and writes '
          'nothing without it', () {
        final ProcessResult on = _run(
          platform('w0'),
          environment: {_timingEnv: '1'},
        );
        expect(on.exitCode, 0, reason: '${on.stderr}');
        expect(
          on.stderr,
          matches(
            RegExp(
              '^${phases('w0')} state=fresh .* reason=cold-start: the first '
              r'request of this worker\n$',
            ),
          ),
        );
        final ProcessResult off = _run(
          platform('w1'),
          environment: {_timingEnv: ''},
        );
        expect(off.exitCode, 0, reason: '${off.stderr}');
        expect(off.stderr, isEmpty);
      });
    });
  });

  group('a worker that keeps a module', () {
    // `kbig` has enough sources for the worker to keep it (the flag sets the
    // bar at 4); `kdep`, its dependency, has too few, and compiles on the
    // shared state.
    const keep = '--keep-module-min-sources=4';

    setUp(() {
      _write('kdep/lib/kdep.dart', '''
export 'src/shape.dart';

const int depConst = 1;

int depFn(int x) {
  return x + 1;
}
''');
      _write('kdep/lib/src/shape.dart', '''
class Shape {
  const Shape() : tag = 'shape';

  final String tag;
}

class Square extends Shape {
  const Square();
}
''');
      _write('kbig/lib/kbig.dart', '''
export 'src/f0.dart';
export 'src/f1.dart';
export 'src/f2.dart';
export 'src/f3.dart';
export 'src/mixin.dart';
export 'src/use_se.dart';
export 'src/uses_mixin.dart';
''');
      for (var i = 0; i < 4; i++) {
        final calls = i > 0 ? 'fn${i - 1}(x) + api${i - 1}() + ' : '';
        _write('kbig/lib/src/f$i.dart', '''
import 'package:kdep/kdep.dart';
${i > 0 ? "import 'f${i - 1}.dart';" : ''}
${i == 2 ? "part 'p2.dart';" : ''}

class C$i extends Square {
  const C$i();

  int m(int x) {
    final list = <int>[for (var i = 0; i < x; i++) i * $i];
    return list.fold(depConst, (a, b) => a + b);
  }
}

const k$i = C$i();

int fn$i(int x) {
  return ${calls}depFn(x) + k$i.tag.length;
}

int api$i() => $i;
''');
      }
      _write('kbig/lib/src/p2.dart', '''
part of 'f2.dart';

int inPart() {
  return 7;
}
''');
      // A chain of const constructors over three libraries, used by a
      // fourth: an edit to the first changes the fourth's constant.
      _write('kbig/lib/src/sb.dart', '''
class SB {
  const SB() : v = 1;

  final int v;
}
''');
      _write('kbig/lib/src/sd.dart', '''
import 'sb.dart';

class SD extends SB {
  const SD();
}
''');
      _write('kbig/lib/src/se.dart', '''
import 'sd.dart';

class SE extends SD {
  const SE();
}
''');
      _write('kbig/lib/src/use_se.dart', '''
import 'se.dart';

const se = SE();

int useSe() {
  return se.v;
}
''');
      _write('kbig/lib/src/mixin.dart', '''
mixin M {
  int mm() {
    return 1;
  }
}
''');
      _write('kbig/lib/src/uses_mixin.dart', '''
import 'mixin.dart';

class UsesM with M {}
''');
      _compile(_digestArgs('kdep'));
    });

    /// The request for `kbig` into [out], against `out`'s `kdep`.
    List<String> big(String out, [List<String> extra = const []]) => [
      ..._moduleArgs(
        'kbig',
        deps: ['kdep'],
        out: out,
        inputs: {'kdep': 'out/kdep.koutline'},
        extra: extra,
      ),
      '--output-library-digests',
      '$out/kbig.klib',
      '--name-shards',
      '8',
      for (final FileSystemEntity entity in Directory(
        '${_ws.path}/kbig/lib',
      ).listSync(recursive: true))
        if (entity.path.endsWith('.dart')) ...[
          '--library-digest',
          entity.path.substring('${_ws.path}/'.length),
        ],
      '--input-library-digests',
      'out/kdep.koutline',
      'out/kdep.klib',
    ];

    /// The outputs of `kbig` in `kept` that are not what `cold` has.
    List<String> outputDifferences() => [
      for (final tree in ['kbig.kmod', 'kbig.koutline', 'kbig.klib'])
        if (!_sameTree('cold/$tree', 'kept/$tree')) tree,
      for (final file in ['kbig.unused', 'kbig.excluded'])
        if (_text('kept/$file') != _text('cold/$file')) file,
    ];

    /// The timing lines of `kbig`'s requests into `kept` in [worker]'s log.
    List<String> bigLines(_Worker worker) => [
      for (final String line in const LineSplitter().convert(worker.log))
        if (line.startsWith('module_compiler: timing kept/kbig.kmod ')) line,
    ];

    test('compiles only what an edit changed, and writes what a compile from '
        'a fresh state writes, byte for byte', () async {
      final _Worker worker = await _Worker.start(
        flags: ['--worker-timing', keep],
      );
      final expected = <Matcher>[];

      /// Compiles `kbig` by itself into `cold` and in the worker into
      /// `kept`, and compares every output; the worker's timing line for it
      /// must match [line]. With [between], the worker compiles `kdep` (on
      /// its shared state) first.
      Future<void> step(
        String name,
        Matcher line, {
        bool between = false,
      }) async {
        if (between) {
          final ({int exitCode, String output}) other = await worker.request(
            _moduleArgs('kdep', out: 'between'),
          );
          expect(other.exitCode, 0, reason: '$name: ${other.output}');
        }
        _compile(big('cold'));
        final ({int exitCode, String output}) result = await worker.request(
          big('kept'),
        );
        expect(result.exitCode, 0, reason: '$name: ${result.output}');
        for (final tree in ['kbig.kmod', 'kbig.koutline', 'kbig.klib']) {
          expect(
            _sameTree('cold/$tree', 'kept/$tree'),
            isTrue,
            reason: '$name: $tree',
          );
        }
        for (final file in ['kbig.unused', 'kbig.excluded']) {
          expect(_text('kept/$file'), _text('cold/$file'), reason: name);
        }
        expected.add(line);
      }

      // Eleven libraries: the barrel, f0 to f3, the const chain's four and
      // the mixin's two; the part is f2's. Each is a kernel of its own, and
      // the write serializes the kernel and the digest of each library the
      // compile did not reuse, and the outline when a digest changed.
      Matcher kept(int changed, int reused, {required bool outline}) => matches(
        RegExp(
          ' state=module-kept .*changed=$changed .*reused=$reused '
          'kernels=${11 - reused}/11 digests=${11 - reused}/11 '
          'outline=${outline ? 'written' : 'kept'} ',
        ),
      );
      Matcher inputs([int libraries = 11]) => matches(
        RegExp(
          ' state=module-fresh .* kernels=$libraries/$libraries '
          'digests=$libraries/$libraries outline=written '
          ".* reason=module-inputs: an input other than the module's own "
          'sources changed ',
        ),
      );

      await step(
        'first',
        matches(
          RegExp(
            ' state=module-fresh .* kernels=11/11 digests=11/11 '
            'outline=written .* reason=module-new: ',
          ),
        ),
      );
      // A body: that library alone, with another module's request between.
      _edit('kbig/lib/src/f3.dart', 'i * 3]', 'i * 33]');
      await step('body', kept(1, 10, outline: false), between: true);
      // An outline other libraries of the module use: those, and what
      // imports them, are compiled again.
      _edit('kbig/lib/src/f1.dart', 'int api1() => 1;', 'int api1() => 11;');
      await step('outline', kept(1, 7, outline: true));
      // A part file.
      _edit('kbig/lib/src/p2.dart', 'return 7;', 'return 77;');
      await step('part', kept(1, 10, outline: false));
      // The first constructor of a const chain: the constant at its end.
      _edit('kbig/lib/src/sb.dart', 'v = 1', 'v = 2');
      await step('const', kept(1, 6, outline: true));
      // A mixin's body: the class that mixes it in, and the barrel, too. A
      // library that declares a mixin keeps its bodies in its outline.
      _edit('kbig/lib/src/mixin.dart', 'return 1;', 'return 11;');
      await step('mixin', kept(1, 8, outline: true));
      // A file added, then deleted: the module starts over.
      _write(
        'kbig/lib/src/added.dart',
        "import 'f0.dart';\n\nint added() => fn0(1);\n",
      );
      await step('added', inputs(12));
      File('${_ws.path}/kbig/lib/src/added.dart').deleteSync();
      await step('deleted', inputs());
      // A dependency's outline: the const its super class gives.
      _edit('kdep/lib/src/shape.dart', "tag = 'shape'", "tag = 'square'");
      _compile(_digestArgs('kdep'));
      await step('dependency', inputs());
      _edit('kbig/lib/src/f0.dart', 'i * 0]', 'i * 10]');
      await step('again', kept(1, 10, outline: false), between: true);
      expect(await worker.close(), 0);
      expect(bigLines(worker), expected);
    });

    test('a dependency edit compiled from a seed of the last kernels writes '
        'the kernels of a compile that starts over', () async {
      final _Worker worker = await _Worker.start(
        flags: [
          '--worker-timing',
          keep,
          '--dep-edit-seed',
          '--verify-dep-edit',
          '--dep-edit-closure-percent=100',
        ],
      );
      // `infer` takes its type from the dependency; `infer2` imports `infer`
      // and nothing of the dependency, and its kernel holds the target of
      // `toInt` that the type decides.
      _append('kdep/lib/kdep.dart', 'int depInf() => 1;');
      _write('kbig/lib/src/infer.dart', '''
import 'package:kdep/kdep.dart';

var inferred = depInf();
''');
      _write('kbig/lib/src/infer2.dart', '''
import 'infer.dart';

int useInferred() => inferred.toInt();
''');
      _compile(_digestArgs('kdep'));
      Future<void> step(String name) async {
        _compile(_digestArgs('kdep'));
        _compile(big('cold'));
        final ({int exitCode, String output}) result = await worker.request(
          big('kept'),
        );
        expect(result.exitCode, 0, reason: '$name: ${result.output}');
        expect(outputDifferences(), isEmpty, reason: name);
      }

      await step('first');
      _append('kdep/lib/kdep.dart', 'int depOther() => 2;');
      await step('a function nothing uses');
      _edit('kdep/lib/src/shape.dart', "tag = 'shape'", "tag = 'square'");
      await step('the const a super class gives');
      _edit(
        'kdep/lib/kdep.dart',
        'int depInf() => 1;',
        'double depInf() => 1.5;',
      );
      await step('a type an own library infers, and what imports it');
      _edit('kdep/lib/kdep.dart', 'int depOther() => 2;', '');
      await step('a function removed');
      expect(await worker.close(), 0);
      bigLines(worker).forEach(stderr.writeln);
      expect(bigLines(worker).skip(1), [
        for (var i = 0; i < 4; i++) contains(' seed=used '),
      ]);
    });

    test('a dependency edit compiled from a seed writes the kernels of a '
        'compile that starts over, for modules of import cycles', () async {
      final _Worker worker = await _Worker.start(
        flags: [
          '--worker-timing',
          keep,
          '--dep-edit-seed',
          '--verify-dep-edit',
          '--dep-edit-closure-percent=100',
        ],
      );
      _writeCycleRings('kbig/lib/src/cyc');
      _writeMixedRing('kbig/lib/src/mixed');
      // No mixin: a library that can be mixed in is always compiled again,
      // which would count as a kernel written again.
      _edit('kbig/lib/kbig.dart', "export 'src/mixin.dart';\n", '');
      _edit('kbig/lib/kbig.dart', "export 'src/uses_mixin.dart';\n", '');
      File('${_ws.path}/kbig/lib/src/mixin.dart').deleteSync();
      File('${_ws.path}/kbig/lib/src/uses_mixin.dart').deleteSync();
      // A library outside every cycle, the only one that uses `depSolo`.
      _append('kdep/lib/kdep.dart', 'int depSolo() => 1;');
      _write('kbig/lib/src/solo.dart', '''
import 'package:kdep/kdep.dart';

num solo() => depSolo();
''');
      _compile(_digestArgs('kdep'));
      Future<void> step(String name) async {
        _compile(_digestArgs('kdep'));
        _compile(big('cold'));
        final ({int exitCode, String output}) result = await worker.request(
          big('kept'),
        );
        expect(result.exitCode, 0, reason: '$name: ${result.output}');
        expect(outputDifferences(), isEmpty, reason: name);
        expect(
          _differingKernels('cold/kbig.kmod', 'kept/kbig.kmod'),
          isEmpty,
          reason: name,
        );
      }

      await step('first');
      _append('kdep/lib/kdep.dart', 'int depOther() => 2;');
      await step('a function nothing uses');
      _edit(
        'kdep/lib/kdep.dart',
        'int depSolo() => 1;',
        'double depSolo() => 1;',
      );
      await step('what one library outside the cycles uses');
      _edit('kdep/lib/src/shape.dart', "tag = 'shape'", "tag = 'square'");
      await step('the const a super class gives');
      _edit(
        'kdep/lib/kdep.dart',
        'int depFn(int x) {',
        'int depFn(int x, [int y = 0]) {',
      );
      await step('a signature the cycles call');
      _edit('kdep/lib/kdep.dart', 'int depOther() => 2;', '');
      await step('a function removed');
      expect(await worker.close(), 0);
      bigLines(worker).forEach(stderr.writeln);
      expect(bigLines(worker).skip(1), [
        for (var i = 0; i < 5; i++) contains(' seed=used '),
      ]);
      // An edit nothing uses writes no kernel, and one of a library outside
      // the cycles writes that library's alone.
      expect(bigLines(worker)[1], contains(' kernels=0/'));
      expect(bigLines(worker)[2], contains(' kernels=1/'));
      // A kernel of libraries the seed did not compile again is copied from
      // the last bytes, never written from the libraries a kernel was read
      // into (a cycle's libraries order differently there): only the groups
      // of recompiled libraries are serialized.
      for (final String line in bigLines(worker).skip(1)) {
        final int serialized = int.parse(
          RegExp(r' kernels=(\d+)/').firstMatch(line)![1]!,
        );
        final int recompiled = int.parse(
          RegExp(r' seedrecompiled=(\d+) ').firstMatch(line)![1]!,
        );
        expect(serialized, lessThanOrEqualTo(recompiled), reason: line);
      }
    });

    test('a seed of many libraries writes the kernels of a compile that starts '
        'over (RDF_SEED_LIBS sets how many)', () async {
      final int count =
          int.tryParse(Platform.environment['RDF_SEED_LIBS'] ?? '') ?? 40;
      // The first library of every ten uses the dependency. The other nine
      // import the one before (RDF_SEED_CHAIN=1, the default: what imports
      // an invalidated library is compiled again too) or stand alone.
      final chain = Platform.environment['RDF_SEED_CHAIN'] != '0';
      for (var i = 0; i < count; i++) {
        final head = i % 10 == 0;
        final uses = head ? 'depFn($i)' : 'l${i - 1}Value() + 1';
        _write('kscale/lib/l$i.dart', '''
${head ? "import 'package:kdep/kdep.dart';" : (chain ? "import 'l${i - 1}.dart';" : '')}

class K$i {
  const K$i();

  int run(int x) {
    final list = <int>[for (var j = 0; j < x; j++) j * $i];
    return list.fold(${head || chain ? uses : '$i'}, (a, b) => a + b);
  }
}

int l${i}Value() => ${head || chain ? uses : '$i'};
''');
      }
      List<String> scale(String out) => [
        ..._moduleArgs(
          'kscale',
          deps: ['kdep'],
          out: out,
          inputs: {'kdep': 'out/kdep.koutline'},
        ),
        '--output-library-digests',
        '$out/kscale.klib',
        '--name-shards',
        '8',
        for (final entity in Directory(
          '${_ws.path}/kscale/lib',
        ).listSync(recursive: true))
          if (entity.path.endsWith('.dart')) ...[
            '--library-digest',
            _relative(entity, null),
          ],
        '--input-library-digests',
        'out/kdep.koutline',
        'out/kdep.klib',
      ];
      final _Worker worker = await _Worker.start(
        flags: [
          '--worker-timing',
          keep,
          '--dep-edit-seed',
          '--verify-dep-edit',
          '--dep-edit-closure-percent=100',
        ],
      );
      _compile(_digestArgs('kdep'));
      expect((await worker.request(scale('kept'))).exitCode, 0);
      _append('kdep/lib/kdep.dart', 'int depAdded() => 3;');
      _compile(_digestArgs('kdep'));
      _compile(scale('cold'));
      final ({int exitCode, String output}) result = await worker.request(
        scale('kept'),
      );
      expect(result.exitCode, 0, reason: result.output);
      expect(_sameTree('cold/kscale.kmod', 'kept/kscale.kmod'), isTrue);
      expect(await worker.close(), 0);
      final List<String> lines = [
        for (final String line in const LineSplitter().convert(worker.log))
          if (line.startsWith('module_compiler: timing kept/kscale.kmod '))
            line,
      ];
      lines.forEach(stderr.writeln);
      expect(lines.last, contains(' seed=used '));
    });

    test('a seeded compile writes the kernels of a compile that starts over, '
        'over a randomized series of edits (RDF_SERIES_SEED, '
        'RDF_SERIES_STEPS, RDF_SERIES_RULE)', () async {
      final Map<String, String> env = Platform.environment;
      final int seed = int.tryParse(env['RDF_SERIES_SEED'] ?? '') ?? 1;
      final int stepCount = int.tryParse(env['RDF_SERIES_STEPS'] ?? '') ?? 6;
      final String rule = env['RDF_SERIES_RULE'] ?? 'used';
      const more = 'kdep/lib/src/more.dart';
      _edit(
        'kdep/lib/kdep.dart',
        "export 'src/shape.dart';",
        "export 'src/shape.dart';\nexport 'src/more.dart';",
      );
      const mix = 'kdep/lib/src/mix.dart';
      _edit(
        'kdep/lib/kdep.dart',
        "export 'src/more.dart';",
        "export 'src/more.dart';\nexport 'src/mix.dart';",
      );
      _write(mix, '''
mixin Mx2 {
  int m2() => 1;
}
''');
      _write(more, '''
const int depK = 1;

enum Mode { a, b }

class Base {
  const Base();

  int get v => 1;
}

int depInf() => 1;

class Box {
  const Box();
  int dflt([int x = 1]) => x;
  Object operator +(int o) => o;
}

Box makeBox() => const Box();

class Top1 {}

class Top2 {}

class Leaf1 extends Top1 {}

class Leaf2 extends Top2 {}

Leaf1 makeLeaf1() => Leaf1();

Leaf2 makeLeaf2() => Leaf2();

class Gen<T> {
  T? v;
}

typedef Num = int;

mixin Mx {
  int mm() => 1;
}

class Dp {
  const Dp({this.x = 1});

  final int x;
}
''');
      const own = 'kbig/lib/src';
      _write('$own/u_print.dart', '''
import 'package:kdep/kdep.dart';

void uPrint() {
  print('p');
}
''');
      _write(
        '$own/own_show.dart',
        "export 'package:kdep/kdep.dart' show print;\n",
      );
      _write('$own/u_show.dart', '''
import 'own_show.dart';

void uShow() {
  print('s');
}
''');
      _write(
        '$own/own_hide.dart',
        "export 'package:kdep/kdep.dart' hide depHidden;\n",
      );
      _write('$own/u_hide.dart', '''
import 'own_hide.dart';

int uHide() => depK + 1;
''');
      _write('$own/own_ext.dart', '''
extension OnNum on num {
  String describe() => 'num';
}
''');
      _write('$own/u_ext.dart', '''
import 'package:kdep/kdep.dart';
import 'own_ext.dart';

String uExt() => 1.describe();
''');
      _write('$own/u_infer.dart', '''
import 'package:kdep/kdep.dart';

var inferred = depInf();
''');
      _write('$own/u_const.dart', '''
import 'package:kdep/kdep.dart';

const int c = depK + 1;
const Mode m = Mode.a;

int sw(Mode x) {
  switch (x) {
    case Mode.a:
      return 1;
    default:
      return c;
  }
}
''');
      _write('$own/u_sub.dart', '''
import 'package:kdep/kdep.dart';

class Sub extends Base {
  const Sub();
}

Object subW() => const Sub().v;
''');
      _write('$own/cond_a.dart', "String condName() => 'a';\n");
      _write('$own/cond_b.dart', "String condName() => 'b';\n");
      _write('$own/u_cond.dart', '''
import 'cond_a.dart' if (FLAG == 'true') 'cond_b.dart';

String uCond() => condName();
''');
      // Each of these names what a class or a typedef of the dependency
      // gives it without naming the class: an extension target a member now
      // wins over, a type inferred from a supertype, an operator, a bound.
      _write('$own/own_box.dart', '''
import 'package:kdep/kdep.dart';

extension OnBox on Box {
  String describe() => 'ext';
}
''');
      _write('$own/u_box.dart', '''
import 'package:kdep/kdep.dart';
import 'own_box.dart';

String uBox() => makeBox().describe();
''');
      _write('$own/u_op.dart', '''
import 'package:kdep/kdep.dart';

var plusR = makeBox() + 1;
''');
      _write('$own/u_dflt.dart', '''
import 'package:kdep/kdep.dart';

var dfltR = makeBox().dflt();
''');
      _write('$own/u_lub.dart', '''
import 'package:kdep/kdep.dart';

var lubs = [makeLeaf1(), makeLeaf2()];
''');
      _write('$own/u_gen.dart', '''
import 'package:kdep/kdep.dart';

Gen<int> gen = Gen<int>();
''');
      _write('$own/u_typedef.dart', '''
import 'package:kdep/kdep.dart';

Num? nv;
var nl = nv;
''');
      // What a front end copies out of a dependency into the kernel of a
      // library that names none of it: a mixin applied (its members, with
      // their file offsets, become members of the application class), an
      // application class's forwarding constructors, a super parameter's
      // default value.
      _write('$own/u_mx.dart', '''
import 'package:kdep/kdep.dart';

class UM extends Leaf1 with Mx {}

int umm() => UM().mm();
''');
      _write('$own/u_mx2.dart', '''
import 'u_mx.dart';

class UM2 extends UM {}

int umm2() => UM2().mm();
''');
      _write('$own/u_app.dart', '''
import 'package:kdep/kdep.dart';

class FW = Leaf1 with Mx2;

class FP = Dp with Mx2;

const FP fp = FP(x: 2);

''');
      _write('$own/u_sp.dart', '''
import 'package:kdep/kdep.dart';

class OS extends Dp {
  const OS({super.x});
}

const OS os = OS();
''');
      String infer2({required bool part}) =>
          '''
import 'u_infer.dart';
${part ? "part 'u_infer2_p.dart';" : ''}

int useInferred() => inferred.toInt();
''';
      _write('$own/u_infer2.dart', infer2(part: false));
      // Import cycles of 2 to 10 libraries, which call the dependency.
      _writeCycleRings('$own/cyc');
      // The fixture, to start every replay from.
      final snapshot = <String, String>{
        for (final String dir in ['kdep', 'kbig'])
          for (final FileSystemEntity entity in Directory(
            '${_ws.path}/$dir',
          ).listSync(recursive: true))
            if (entity is File)
              _relative(entity, null): entity.readAsStringSync(),
      };
      final names = <String>[
        'addUnused',
        'dropUnused',
        'shadowPrint',
        'extInt',
        'inferType',
        'constBump',
        'enumAdd',
        'baseSig',
        'hiddenAdd',
        'boxMember',
        'lubAdd',
        'boundAdd',
        'opSig',
        'dfltBump',
        'typedefBump',
        'mixShift',
        'ownBody',
        'ringBody',
        'ringDep',
        'addLib',
        'addPart',
        'flipFlag',
      ];
      final random = Random(seed);
      final String? given = switch (env['RDF_SERIES_SEQ']) {
        final String text when text.isNotEmpty => text,
        _ => null,
      };
      final List<List<String>> series = given != null
          ? [for (final step in given.split(',')) step.split('+')]
          : [
              for (var i = 0; i < stepCount; i++)
                [
                  for (var j = 0; j <= random.nextInt(2); j++)
                    names[random.nextInt(names.length)],
                ],
            ];
      void reset() {
        for (final dir in ['kdep', 'kbig', 'out', 'cold', 'kept']) {
          final directory = Directory('${_ws.path}/$dir');
          if (directory.existsSync()) directory.deleteSync(recursive: true);
        }
        snapshot.forEach(_write);
        _compile(_digestArgs('kdep'));
      }

      // Applies the edit [name] to the files, toggling what it did before.
      void apply(String name, Map<String, int> at) {
        final int n = at[name] = (at[name] ?? 0) + 1;
        final bool on = n.isOdd;
        void toggle(String text) =>
            on ? _append(more, text) : _edit(more, '\n$text', '');
        switch (name) {
          case 'addUnused':
            final int unused = at['unused'] = (at['unused'] ?? 0) + 1;
            _append(more, 'int depUnused$unused() => $unused;');
          case 'dropUnused':
            final int unused = at['unused'] ?? 0;
            if (unused == 0) return;
            _edit(more, '\nint depUnused$unused() => $unused;', '');
            at['unused'] = unused - 1;
          case 'shadowPrint':
            toggle('void print(Object? o) {}');
          case 'extInt':
            toggle(
              "extension OnInt on int {\n  String describe() => 'dep';\n}",
            );
          case 'inferType':
            on
                ? _edit(more, 'int depInf() => 1;', 'double depInf() => 1.5;')
                : _edit(more, 'double depInf() => 1.5;', 'int depInf() => 1;');
          case 'constBump':
            _edit(more, 'const int depK = $n;', 'const int depK = ${n + 1};');
          case 'enumAdd':
            on
                ? _edit(more, 'enum Mode { a, b }', 'enum Mode { a, b, c }')
                : _edit(more, 'enum Mode { a, b, c }', 'enum Mode { a, b }');
          case 'baseSig':
            on
                ? _edit(more, 'int get v => 1;', 'num get v => 1;')
                : _edit(more, 'num get v => 1;', 'int get v => 1;');
          case 'hiddenAdd':
            toggle('int depHidden() => 1;');
          case 'boxMember':
            on
                ? _edit(
                    more,
                    '  const Box();\n',
                    "  const Box();\n  String describe() => 'member';\n",
                  )
                : _edit(more, "  String describe() => 'member';\n", '');
          case 'lubAdd':
            on
                ? _edit(
                    more,
                    'class Top1 {}\n\nclass Top2 {}',
                    'class Top0 {}\n\nclass Top1 extends Top0 {}\n\n'
                        'class Top2 extends Top0 {}',
                  )
                : _edit(
                    more,
                    'class Top0 {}\n\nclass Top1 extends Top0 {}\n\n'
                        'class Top2 extends Top0 {}',
                    'class Top1 {}\n\nclass Top2 {}',
                  );
          case 'mixShift':
            on
                ? _edit(mix, 'mixin Mx2', '// shifted\nmixin Mx2')
                : _edit(mix, '// shifted\nmixin Mx2', 'mixin Mx2');
          case 'boundAdd':
            on
                ? _edit(more, 'class Gen<T> {', 'class Gen<T extends num> {')
                : _edit(more, 'class Gen<T extends num> {', 'class Gen<T> {');
          case 'opSig':
            on
                ? _edit(more, 'Object operator +', 'int operator +')
                : _edit(more, 'int operator +', 'Object operator +');
          case 'dfltBump':
            on
                ? _edit(more, 'int x = 1]', 'int x = 2]')
                : _edit(more, 'int x = 2]', 'int x = 1]');
          case 'typedefBump':
            on
                ? _edit(more, 'typedef Num = int;', 'typedef Num = num;')
                : _edit(more, 'typedef Num = num;', 'typedef Num = int;');
          case 'ringBody':
            _append('$own/cyc/r0_3_1.dart', 'int ringBody$n() => $n;');
          case 'ringDep':
            on
                ? _edit(
                    'kdep/lib/kdep.dart',
                    'int depFn(int x) {',
                    'int depFn(int x, [int y = 0]) {',
                  )
                : _edit(
                    'kdep/lib/kdep.dart',
                    'int depFn(int x, [int y = 0]) {',
                    'int depFn(int x) {',
                  );
          case 'ownBody':
            _append('$own/f1.dart', 'int ownBody$n() => $n;');
          case 'addLib':
            on
                ? _write(
                    '$own/added.dart',
                    "import 'f0.dart';\n\nint added() => fn0(1);\n",
                  )
                : File('${_ws.path}/$own/added.dart').deleteSync();
          case 'addPart':
            if (on) {
              _write('$own/u_infer2.dart', infer2(part: true));
              _write(
                '$own/u_infer2_p.dart',
                "part of 'u_infer2.dart';\n\nint inP() => 1;\n",
              );
            } else {
              _write('$own/u_infer2.dart', infer2(part: false));
              File('${_ws.path}/$own/u_infer2_p.dart').deleteSync();
            }
        }
      }

      // Runs [steps] from the fixture; the outcome of each step, and the
      // index of the first step whose seeded kernels differ (-1 for none).
      Future<(List<String>, int)> run(List<List<String>> steps) async {
        reset();
        final _Worker worker = await _Worker.start(
          flags: [
            '--worker-timing',
            keep,
            '--dep-edit-seed',
            '--dep-edit-rule=$rule',
          ],
        );
        final at = <String, int>{};
        final outcomes = <String>[];
        var diff = -1;
        for (final (int i, List<String> step) in [
          <String>[],
          ...steps,
        ].indexed) {
          for (final name in step) {
            apply(name, at);
          }
          final List<String> flag = (at['flipFlag'] ?? 0).isOdd
              ? ['-DFLAG=true']
              : const [];
          _compile(_digestArgs('kdep'));
          _compile(big('cold', flag));
          final ({int exitCode, String output}) result = await worker.request(
            big('kept', flag),
          );
          expect(result.exitCode, 0, reason: '$i $step: ${result.output}');
          final List<String> differing = outputDifferences();
          final String line = bigLines(worker)[i];
          String fact(String key) =>
              RegExp(' $key=([^ ]*)').firstMatch(line)?[1] ?? '-';
          if (differing.isNotEmpty && diff < 0) diff = i;
          // `seed=<ms>ms` is the time the decision took, whatever it was:
          // only `seed=<rule>` says the request was compiled from a seed.
          final how = line.contains(' seedskip=')
              ? 'skip ${fact('seedskip')}'
              : line.contains(' seed=$rule ')
              ? 'seeded'
              : 'no-seed ${fact('state')}';
          final String? keepTo = Platform.environment['RDF_SERIES_KEEP'];
          if (differing.contains('kbig.kmod') && keepTo != null) {
            Directory('$keepTo/$i').createSync(recursive: true);
            for (final side in ['cold', 'kept']) {
              for (final (k, List<int> bytes) in _kernelsOf(
                '$side/kbig.kmod',
              ).indexed) {
                File('$keepTo/$i/$side-$k.dill').writeAsBytesSync(bytes);
              }
            }
          }
          final which = differing.contains('kbig.kmod')
              ? ' [${_differingKernels('cold/kbig.kmod', 'kept/kbig.kmod')}]'
              : '';
          outcomes.add(
            '${differing.isEmpty ? 'same' : 'DIFF ${differing.join(',')}$which'} '
            '$how affected=${fact('seedaffected')} '
            'closure=${fact('seedclosure')} '
            'recompiled=${fact('seedrecompiled')}',
          );
        }
        expect(await worker.close(), 0);
        return (outcomes, diff);
      }

      // A candidate that no longer compiles has no difference to keep.
      Future<int> differsAt(List<List<String>> candidate) async {
        try {
          return (await run(candidate)).$2;
        } on TestFailure {
          return -1;
        }
      }

      final (List<String> outcomes, int diff) = await run(series);
      for (final (int i, String outcome) in outcomes.indexed) {
        stderr.writeln(
          'series seed=$seed rule=$rule step $i '
          '${i == 0 ? 'initial' : series[i - 1].join('+')}: $outcome',
        );
      }
      if (diff < 0) return;
      // The seeded outputs differ: keep the seed and the sequence, and cut
      // the sequence down to what still differs.
      List<List<String>> minimal = series.sublist(0, diff);
      for (var i = 0; i < minimal.length;) {
        final candidate = [...minimal]..removeAt(i);
        if (await differsAt(candidate) >= 0) {
          minimal = candidate;
        } else {
          i++;
        }
      }
      for (var i = 0; i < minimal.length; i++) {
        for (var j = 0; j < minimal[i].length && minimal[i].length > 1;) {
          final candidate = [...minimal];
          candidate[i] = [...minimal[i]]..removeAt(j);
          if (await differsAt(candidate) >= 0) {
            minimal = candidate;
          } else {
            j++;
          }
        }
      }
      fail(
        'rule=$rule seed=$seed: the seeded outputs differ at step $diff '
        '(${series[diff - 1].join('+')}); sequence '
        '${series.map((s) => s.join('+')).join(', ')}; minimal reproducer '
        '${minimal.map((s) => s.join('+')).join(', ')}',
      );
    });

    test('--verify-dep-edit fails a seeded compile that differs from one from '
        'scratch, and passes the rule that does not', () async {
      _write('kbig/lib/src/u_print.dart', '''
import 'package:kdep/kdep.dart';

void uPrint() {
  print('p');
}
''');
      Future<({int exitCode, String output})> shadow(String rule) async {
        final String base = _text('kdep/lib/kdep.dart');
        final _Worker worker = await _Worker.start(
          flags: [
            keep,
            '--dep-edit-seed',
            '--verify-dep-edit',
            '--dep-edit-closure-percent=100',
            '--dep-edit-rule=$rule',
          ],
        );
        _compile(_digestArgs('kdep'));
        expect((await worker.request(big('kept'))).exitCode, 0);
        // A name `dart:core` has, now a dependency's: a library that names
        // nothing that changed finds it.
        _append('kdep/lib/kdep.dart', 'void print(Object? o) {}');
        _compile(_digestArgs('kdep'));
        final ({int exitCode, String output}) result = await worker.request(
          big('kept'),
        );
        await worker.close();
        _write('kdep/lib/kdep.dart', base);
        return result;
      }

      final ({int exitCode, String output}) hole = await shadow(
        'used-no-negative',
      );
      expect(hole.exitCode, isNot(0));
      expect(
        hole.output,
        allOf(
          contains('--verify-dep-edit: the compile of'),
          contains('differs from a compile from scratch'),
          contains('seed: '),
          contains('dependency libraries changed: '),
        ),
      );
      final ({int exitCode, String output}) sound = await shadow('used');
      expect(sound.exitCode, 0, reason: sound.output);
    });

    test('a seed that cannot decide starts over and says why', () async {
      final _Worker worker = await _Worker.start(
        flags: [
          '--worker-timing',
          keep,
          '--dep-edit-seed',
          '--dep-edit-rule=direct',
          '--dep-edit-closure-percent=30',
        ],
      );
      Future<String> step(List<String> Function(String out) args) async {
        _compile(_digestArgs('kdep'));
        _compile(args('cold'));
        final ({int exitCode, String output}) result = await worker.request(
          args('kept'),
        );
        expect(result.exitCode, 0, reason: result.output);
        expect(_sameTree('cold/kbig.kmod', 'kept/kbig.kmod'), isTrue);
        return bigLines(worker).last;
      }

      _compile(_digestArgs('kdep'));
      await step(big);
      // The module itself changed (a define): the seed is not of this module.
      _append('kdep/lib/kdep.dart', 'int depA() => 1;');
      expect(
        await step((out) => big(out, ['-DFLAG=true'])),
        contains(' seedskip=own-key:'),
      );
      // A dependency edit that the importers of a library reach most of the
      // module with.
      _append('kdep/lib/kdep.dart', 'int depB() => 2;');
      expect(
        await step((out) => big(out, ['-DFLAG=true'])),
        contains(' seedskip=closure:'),
      );
      // A module whose libraries were never scanned for what they use (the
      // request has no library digests).
      List<String> plain(String out) => _moduleArgs(
        'kbig',
        deps: ['kdep'],
        out: out,
        inputs: {'kdep': 'out/kdep.koutline'},
      );
      await step(plain);
      _append('kdep/lib/kdep.dart', 'int depC() => 3;');
      expect(await step(plain), contains(' seedskip=no-used-sets:'));
      expect(await worker.close(), 0);
    });

    test('starts over after a request that fails, which fails as by '
        'itself', () async {
      final _Worker worker = await _Worker.start(
        flags: ['--worker-timing', keep],
      );
      expect((await worker.request(big('kept'))).exitCode, 0);
      _edit('kbig/lib/src/f2.dart', 'i * 2]', 'i * nope]');
      final ProcessResult cold = _run(big('cold'));
      final ({int exitCode, String output}) failed = await worker.request(
        big('kept'),
      );
      expect(cold.exitCode, isNot(0));
      expect(failed.exitCode, cold.exitCode);
      expect(failed.output, contains('nope'));
      _edit('kbig/lib/src/f2.dart', 'i * nope]', 'i * 2]');
      _compile(big('cold'));
      expect((await worker.request(big('kept'))).exitCode, 0);
      expect(_sameTree('cold/kbig.kmod', 'kept/kbig.kmod'), isTrue);
      expect(await worker.close(), 0);
      expect(bigLines(worker), [
        matches(' state=module-fresh '),
        matches(RegExp(' state=module-kept .* exit=1 ')),
        matches(RegExp(' state=module-fresh .* exit=0 .* reason=module-new: ')),
      ]);
    });

    test('outlives --evict-others-above-mb, and not --max-rss-mb', () async {
      final _Worker soft = await _Worker.start(
        flags: ['--worker-timing', keep, '--evict-others-above-mb=100'],
      );
      final _Worker hard = await _Worker.start(
        flags: ['--worker-timing', keep, '--max-rss-mb=100'],
      );
      for (final worker in [soft, hard]) {
        for (final List<String> args in [
          big('kept', ['--rss-mb-for-test', '50']),
          // Another module, after which the worker holds too much.
          _moduleArgs(
            'kdep',
            out: 'between',
            extra: ['--rss-mb-for-test', '150'],
          ),
          big('kept', ['--rss-mb-for-test', '50']),
        ]) {
          final ({int exitCode, String output}) result = await worker.request(
            args,
          );
          expect(result.exitCode, 0, reason: result.output);
        }
        expect(await worker.close(), 0);
      }
      expect(bigLines(soft), [
        matches(' state=module-fresh '),
        matches(' state=module-kept '),
      ]);
      expect(bigLines(hard), [
        matches(' state=module-fresh '),
        matches(
          RegExp(
            ' state=module-fresh .* reason=max-rss: the worker held 150 MB '
            r'after a request, over --max-rss-mb=100$',
          ),
        ),
      ]);
    });

    test('keeps several modules within --module-budget-mb, and one with 0, '
        'each answering for itself', () async {
      // `kdep` has two sources, so a bar of 2 keeps it too.
      const both = '--keep-module-min-sources=2';
      final _Worker several = await _Worker.start(
        flags: ['--worker-timing', both],
      );
      final _Worker single = await _Worker.start(
        flags: ['--worker-timing', both, '--module-budget-mb=0'],
      );
      _compile(big('cold'));
      _compile(_moduleArgs('kdep', out: 'cold'));
      for (final worker in [several, single]) {
        for (final List<String> args in [
          big('kept'),
          _moduleArgs('kdep', out: 'between'),
          big('kept'),
          _moduleArgs('kdep', out: 'between'),
        ]) {
          final ({int exitCode, String output}) result = await worker.request(
            args,
          );
          expect(result.exitCode, 0, reason: result.output);
        }
        expect(await worker.close(), 0);
        expect(_sameTree('cold/kbig.kmod', 'kept/kbig.kmod'), isTrue);
        expect(_sameTree('cold/kdep.kmod', 'between/kdep.kmod'), isTrue);
      }
      expect(bigLines(several), [
        matches(' state=module-fresh '),
        matches(' state=module-kept '),
      ]);
      expect(bigLines(single), [
        matches(' state=module-fresh '),
        matches(
          RegExp(
            ' state=module-fresh .* reason=module-evicted: other kept '
            r'modules came since and the worker keeps up to 0 MB of modules$',
          ),
        ),
      ]);
    });

    test('rejects a --module-kb-per-source that is not positive, naming '
        'the flag', () async {
      for (final value in ['0', '-5']) {
        final ProcessResult result = await Process.run(_dartaotruntime, [
          _tool,
          '--module-kb-per-source=$value',
        ], workingDirectory: _ws.path);
        expect(result.exitCode, isNot(0), reason: value);
        expect(
          '${result.stderr}',
          contains('--module-kb-per-source must be a positive number'),
        );
      }
    });

    test('drops the oldest module once the modules cost more than the budget, '
        'and keeps both within it', () async {
      const both = '--keep-module-min-sources=2';
      // Every source costs 1 MB, so the two modules cost at least 3 MB or
      // more together (`kdep` has two sources, `kbig` more).
      final _Worker over = await _Worker.start(
        flags: [
          '--worker-timing',
          both,
          '--module-kb-per-source=1024',
          '--module-budget-mb=4',
        ],
      );
      final _Worker within = await _Worker.start(
        flags: [
          '--worker-timing',
          both,
          '--module-kb-per-source=1024',
          '--module-budget-mb=4096',
        ],
      );
      _compile(big('cold'));
      for (final worker in [over, within]) {
        for (final List<String> args in [
          big('kept'),
          _moduleArgs('kdep', out: 'between'),
          big('kept'),
        ]) {
          final ({int exitCode, String output}) result = await worker.request(
            args,
          );
          expect(result.exitCode, 0, reason: result.output);
        }
        expect(await worker.close(), 0);
        expect(_sameTree('cold/kbig.kmod', 'kept/kbig.kmod'), isTrue);
      }
      expect(bigLines(within), [
        matches(' state=module-fresh '),
        matches(' state=module-kept '),
      ]);
      expect(bigLines(over), [
        matches(' state=module-fresh '),
        matches(
          RegExp(
            ' state=module-fresh .* reason=module-evicted: other kept '
            r'modules came since and the worker keeps up to 4 MB of modules$',
          ),
        ),
      ]);
    });

    test('writes bundles of the same bytes from a module it keeps', () async {
      const both = '--keep-module-min-sources=2';
      final _Worker worker = await _Worker.start(
        flags: [both, '--bundle-min-kernels=2', '--bundle-kernels=3'],
      );
      _compile(big('cold'));
      for (final out in ['first', 'kept']) {
        final ({int exitCode, String output}) result = await worker.request(
          big(out),
        );
        expect(result.exitCode, 0, reason: result.output);
      }
      expect(await worker.close(), 0);
      final List<List<int>> cold = _kernelsOf('cold/kbig.kmod');
      expect(cold.length, greaterThan(3));
      for (final out in ['first', 'kept']) {
        expect(_kernelsOf('$out/kbig.kmod'), cold);
        expect(
          (jsonDecode(_text('$out/kbig.kmod/index.json'))
              as Map<String, dynamic>)['version'],
          2,
        );
      }
    });

    test('keeps no module with --keep-module-min-sources=0', () async {
      final _Worker worker = await _Worker.start(
        flags: ['--worker-timing', '--keep-module-min-sources=0'],
      );
      expect((await worker.request(big('kept'))).exitCode, 0);
      expect(await worker.close(), 0);
      expect(bigLines(worker), [matches(' state=fresh ')]);
    });
  });

  group('a module of many kernels', () {
    test(
      'rejects a --bundle-kernels that is not positive, naming the flag',
      () {
        for (final value in ['0', '-1']) {
          final ProcessResult result = Process.runSync(_dartaotruntime, [
            _tool,
            '--bundle-kernels=$value',
          ], workingDirectory: _ws.path);
          expect(result.exitCode, isNot(0), reason: value);
          expect(
            '${result.stderr}',
            contains('--bundle-kernels must be a positive number'),
          );
        }
      },
    );

    test('is written in bundles of consecutive kernels, with the same bytes '
        'as one file per kernel', () {
      _compile(_moduleArgs('leaf'));
      _compile([
        ..._moduleArgs('leaf', out: 'bundled'),
        '--bundle-min-kernels=2',
        '--bundle-kernels=2',
      ]);
      final index = jsonDecode(
        _text('bundled/leaf.kmod/index.json'),
      ) as Map<String, dynamic>;
      final List<Map<String, dynamic>> sccs = (index['sccs'] as List)
          .cast<Map<String, dynamic>>();
      expect(index['version'], 2);
      expect(sccs.length, greaterThan(2));
      expect(
        sccs.map((scc) => scc['bundle']).toSet().length,
        lessThan(sccs.length),
      );
      expect(_dills('bundled/leaf.kmod'), isEmpty);
      expect(_kernelsOf('bundled/leaf.kmod'), _kernelsOf('out/leaf.kmod'));
      // The index says the same of every kernel but where it is.
      final plain =
          jsonDecode(_text('out/leaf.kmod/index.json')) as Map<String, dynamic>;
      for (final (int i, Map<String, dynamic> scc) in sccs.indexed) {
        final Map<String, dynamic> was = ((plain['sccs'] as List)[i] as Map)
            .cast<String, dynamic>();
        for (final key in ['dill', 'defines', 'imports']) {
          expect(scc[key], was[key]);
        }
      }
      expect(_sameTree('out/leaf.koutline', 'bundled/leaf.koutline'), isTrue);
    });

    test('keeps one file per kernel below the threshold, and with 0', () {
      _compile(_moduleArgs('leaf'));
      for (final flag in [
        '--bundle-min-kernels=1000',
        '--bundle-min-kernels=0',
      ]) {
        _compile([..._moduleArgs('leaf', out: 'flag'), flag]);
        expect(_dills('flag/leaf.kmod'), _dills('out/leaf.kmod'));
        expect(_sameTree('out/leaf.kmod', 'flag/leaf.kmod'), isTrue);
      }
    });
  });

  group('a library the target cannot compile', () {
    setUp(() {
      _write('leaf/lib/web.dart', '''
import 'dart:html';

String location() => window.location.href;
''');
      _write('leaf/lib/uses_web.dart', '''
import 'web.dart';

String where() => location();
''');
      _write('mid/lib/mid_web.dart', '''
import 'package:leaf/uses_web.dart';

String midWhere() => where();
''');
    });

    test('is left out with its importers, and the rest is as if it were '
        'never listed', () {
      _compile(_moduleArgs('leaf'));
      final String sidecar = _text('out/leaf.excluded');
      expect(sidecar, contains('package:leaf/web.dart\tcompile error:'));
      expect(sidecar, contains("'dart:html' is not available"));
      expect(
        sidecar,
        contains('package:leaf/uses_web.dart\timports package:leaf/web.dart'),
      );
      final index =
          jsonDecode(_text('out/leaf.kmod/index.json')) as Map<String, dynamic>;
      final List<String> defined = [
        for (final Map<String, dynamic> scc
            in (index['sccs'] as List).cast<Map<String, dynamic>>())
          ...(scc['defines'] as List).cast<String>(),
      ];
      expect(defined, isNot(contains('leaf/lib/web.dart')));
      expect(defined, isNot(contains('leaf/lib/uses_web.dart')));
      expect(defined, contains('leaf/lib/leaf.dart'));

      // Without the two files, the same module.
      File('${_ws.path}/leaf/lib/web.dart').deleteSync();
      File('${_ws.path}/leaf/lib/uses_web.dart').deleteSync();
      _compile(_moduleArgs('leaf', out: 'clean'));
      expect(_dills('clean/leaf.kmod'), _dills('out/leaf.kmod'));
      for (final String dill in _dills('out/leaf.kmod')) {
        expect(_read('clean/leaf.kmod/$dill'), _read('out/leaf.kmod/$dill'));
      }
      expect(
        _read('clean/leaf.koutline/outline.dill'),
        _read('out/leaf.koutline/outline.dill'),
      );
    });

    test('leaves out a dependant library that imports it', () {
      _compile(_moduleArgs('leaf'));
      _compile(_moduleArgs('mid', deps: ['leaf']));
      expect(
        _text('out/mid.excluded'),
        contains(
          'package:mid/mid_web.dart\timports package:leaf/uses_web.dart',
        ),
      );
    });

    test("fails an entry that reaches it, with the front end's own error "
        'and the reason its module gave', () {
      _compile(_moduleArgs('leaf'));
      _write('app/main.dart', '''
import 'package:leaf/uses_web.dart';

void main() => print(where());
''');
      final ProcessResult result = _run(
        _entryArgs('app/main.dart', deps: ['leaf']),
      );
      expect(result.exitCode, 1);
      expect(result.stderr, contains("'dart:html' is not available"));
      expect(
        result.stderr,
        contains(
          'leaf/lib/web.dart is not in the module of out/leaf.koutline, which '
          'left it out: compile error:',
        ),
      );
    });

    test('names the reason in the outline, for the modules that import it', () {
      _compile(_moduleArgs('leaf'));
      final index = jsonDecode(
        _text('out/leaf.koutline/index.json'),
      ) as Map<String, dynamic>;
      expect(index['excluded'], [
        'leaf/lib/uses_web.dart',
        'leaf/lib/web.dart',
      ]);
      final reasons = index['reasons'] as Map<String, dynamic>;
      expect(reasons['leaf/lib/web.dart'], contains("'dart:html'"));
      _compile(_moduleArgs('mid', deps: ['leaf']));
      expect(
        _text('out/mid.excluded'),
        contains(
          'package:mid/mid_web.dart\timports package:leaf/uses_web.dart, '
          'which its module left out (imports package:leaf/web.dart',
        ),
      );
    });

    test('fails the module on an error of a library it would keep, naming '
        'that error alone', () {
      _write('leaf/lib/broken.dart', 'int broken( => 1;\n');
      _write('leaf/lib/uses_broken.dart', '''
import 'broken.dart';

int twice() => broken() * 2;
''');
      final ProcessResult result = _run(_moduleArgs('leaf'));
      expect(result.exitCode, 1);
      final stderr = result.stderr as String;
      expect(stderr, contains('leaf/lib/broken.dart:1:'));
      expect(stderr, contains('Error:'));
      // The library the target cannot compile is still only left out.
      expect(stderr, isNot(contains("'dart:html'")));
    });

    test('fails a dependency with a syntax error in its own module, not in '
        'the modules that import it', () {
      _write('leaf/lib/leaf.dart', '$_leaf\nint broken( => 1;\n');
      final ProcessResult result = _run(_moduleArgs('leaf'));
      expect(result.exitCode, 1);
      expect(result.stderr, contains('leaf/lib/leaf.dart:'));
      expect(Directory('${_ws.path}/out/leaf.koutline').existsSync(), isFalse);
    });
  });

  test('an entry with an error fails, and names it', () {
    _compile(_moduleArgs('leaf'));
    _write('app/main.dart', "int main() => 'not an int';\n");
    final ProcessResult result = _run(
      _entryArgs('app/main.dart', deps: ['leaf']),
    );
    expect(result.exitCode, 1);
    expect(result.stderr, contains("can't be returned"));
  });

  group('an import of a file the request does not declare', () {
    test('leaves the library out of a library module, naming the import, '
        'and fails an entry that reaches it', () {
      _write('leaf/lib/lost.dart', '''
import 'gone.dart';

String lost() => gone();
''');
      _compile(_moduleArgs('leaf'));
      expect(
        _text('out/leaf.excluded'),
        contains(
          "package:leaf/lost.dart\timport 'gone.dart' names "
          'leaf/lib/gone.dart, which is not an input of this compile.',
        ),
      );
      _write('app/main.dart', '''
import 'package:leaf/lost.dart';

void main() => print(lost());
''');
      final ProcessResult result = _run(
        _entryArgs('app/main.dart', deps: ['leaf']),
      );
      expect(result.exitCode, 1);
      expect(
        result.stderr,
        allOf(
          contains(
            "cannot compile package:leaf/lost.dart: import 'gone.dart' names "
            'leaf/lib/gone.dart, which is not an input of this compile.',
          ),
          contains(
            'The module of out/leaf.koutline left it out; this program '
            'reaches it.',
          ),
        ),
      );
    });

    test('fails an entry once per missing file, however many libraries '
        'reach it', () {
      for (final name in ['lost', 'also_lost']) {
        _write('leaf/lib/$name.dart', '''
import 'gone.dart';

String $name() => gone();
''');
      }
      _compile(_moduleArgs('leaf'));
      _write('app/main.dart', '''
import 'package:leaf/also_lost.dart';
import 'package:leaf/lost.dart';

void main() => print(lost() + also_lost());
''');
      final ProcessResult result = _run(
        _entryArgs('app/main.dart', deps: ['leaf']),
      );
      expect(result.exitCode, 1);
      final stderr = result.stderr as String;
      expect(
        stderr,
        contains(
          "cannot compile package:leaf/also_lost.dart: import 'gone.dart' "
          'names leaf/lib/gone.dart, which is not an input of this compile.',
        ),
      );
      expect(
        stderr,
        contains('1 more library reaches leaf/lib/gone.dart the same way.'),
      );
      expect(stderr, isNot(contains('cannot compile package:leaf/lost.dart')));
      expect(
        stderr,
        contains('a directory with a BUILD file of its own is a package'),
      );
    });

    test("leaves out a library naming a file a dependency's package does "
        'not have', () {
      _compile(_moduleArgs('leaf'));
      _write('mid/lib/mid.dart', '''
import 'package:leaf/absent.dart';

String announce(String name) => name;
''');
      _compile(_moduleArgs('mid', deps: ['leaf']));
      expect(
        _text('out/mid.excluded'),
        contains(
          "package:mid/mid.dart\timport 'package:leaf/absent.dart' names "
          'leaf/lib/absent.dart, which is not an input of this compile.',
        ),
      );
    });

    test('fails an entry whose own source imports it, naming the source and '
        'the import', () {
      _compile(_moduleArgs('leaf'));
      _write('app/main.dart', '''
import 'package:leaf/absent.dart';

void main() {}
''');
      final ProcessResult result = _run(
        _entryArgs('app/main.dart', deps: ['leaf']),
      );
      expect(result.exitCode, 1);
      expect(
        result.stderr,
        contains(
          'cannot compile org-dartlang-root:///app/main.dart: import '
          "'package:leaf/absent.dart' names leaf/lib/absent.dart, which is "
          'not an input of this compile.',
        ),
      );
    });

    test('fails the module when its package is not in the package config, '
        "with the front end's own error", () {
      _write('leaf/lib/stray.dart', '''
import 'package:nowhere/nowhere.dart';

String stray() => nowhere();
''');
      final ProcessResult result = _run(_moduleArgs('leaf'));
      expect(result.exitCode, 1);
      expect(result.stderr, contains("Couldn't resolve the package 'nowhere'"));
    });
  });

  group("an import that reaches a dependency's source by another URI", () {
    test('is refused in a library, naming the URI to use', () {
      _compile(_moduleArgs('leaf'));
      _write('mid/lib/mid.dart', '''
import 'org-dartlang-root:///leaf/lib/leaf.dart';

String announce(String name) => greet(name);
''');
      final ProcessResult result = _run(_moduleArgs('mid', deps: ['leaf']));
      expect(result.exitCode, 1);
      expect(
        result.stderr,
        contains(
          'cannot compile package:mid/mid.dart: import '
          "'org-dartlang-root:///leaf/lib/leaf.dart' reaches a source its "
          "dependencies define under 'package:leaf/leaf.dart'; import that "
          'instead.',
        ),
      );
    });

    test('is refused in an entry, naming the URI as written', () {
      _compile(_moduleArgs('leaf'));
      _write('app/main.dart', '''
import '../leaf/lib/leaf.dart';

void main() => print(greet('entry'));
''');
      final ProcessResult result = _run(
        _entryArgs('app/main.dart', deps: ['leaf']),
      );
      expect(result.exitCode, 1);
      expect(
        result.stderr,
        contains(
          'cannot compile org-dartlang-root:///app/main.dart: import '
          "'../leaf/lib/leaf.dart' reaches a source its dependencies define "
          "under 'package:leaf/leaf.dart'; import that instead.",
        ),
      );
    });
  });

  test('a define keeps its commas, from the request and from a file', () {
    _write('leaf/lib/leaf.dart', '''
const String fromRequest = String.fromEnvironment('greeting');
const String fromFile = String.fromEnvironment('farewell');
const String overridden = String.fromEnvironment('both');
''');
    _write('app/main.dart', r'''
import 'package:leaf/leaf.dart';

void main() => print('$fromRequest|$fromFile|$overridden');
''');
    _write('defines.txt', '-Dfarewell=bye, now\n-Dboth=file\n');
    const defines = [
      '--define-file',
      'defines.txt',
      '-Dgreeting=a,b=c, d',
      '-Dboth=request',
    ];
    _compile(_moduleArgs('leaf', extra: defines));
    _compile(_entryArgs('app/main.dart', deps: ['leaf'], extra: defines));
    final ProcessResult result = _runLinked('out/entry.kmod', [
      'out/leaf.kmod',
    ]);
    expect(_lines(result), 'a,b=c, d|bye, now|request\n');
  });

  test('a module that imports a package it does not depend on directly is '
      'refused under the layering check', () {
    _compile(_moduleArgs('leaf'));
    _compile(_moduleArgs('mid', deps: ['leaf']));
    final ProcessResult result = _run(
      _moduleArgs(
        'top',
        deps: ['leaf', 'mid'],
        extra: [
          '--check-imports',
          '--target-label',
          '//top',
          '--own-package',
          'top',
          '--direct-package',
          'leaf',
        ],
      ),
    );
    expect(result.exitCode, 1);
    expect(
      result.stderr,
      contains(
        "//top: top/lib/top.dart imports 'package:mid/mid.dart', but package "
        "'mid' is not a direct dependency of //top",
      ),
    );
  });

  test('a closed outline names the missing dependency of an import no direct '
      'dependency provides', () {
    _compile(_moduleArgs('leaf', extra: ['--write-closure']));
    _compile(_moduleArgs('mid', deps: ['leaf'], extra: ['--write-closure']));
    // `top` imports `mid` but declares `leaf` only: under closed outlines a
    // transitive outline is no longer an input, so `mid` does not resolve.
    final List<String> args = _moduleArgs(
      'top',
      deps: ['leaf', 'mid'],
      extra: [
        '--write-closure',
        '--check-imports',
        '--target-label',
        '//top',
        '--own-package',
        'top',
        '--direct-package',
        'leaf',
      ],
    );
    // The package config lists `mid`, as Bazel's does for the whole closure,
    // but no outline of it is an input.
    final int at = args.indexOf('out/mid.koutline');
    args.removeRange(at - 1, at + 1);
    final ProcessResult result = _run(args);
    expect(result.exitCode, 1);
    expect(
      result.stderr,
      contains(
        "//top: top/lib/top.dart imports 'package:mid/mid.dart', but package "
        "'mid' is not a direct dependency of //top, only of something it "
        "depends on. Add the target that provides package 'mid' to //top's "
        'deps.',
      ),
    );
  });

  test('the layering check reads the branch of a conditional import the '
      'target does not take', () {
    _compile(_moduleArgs('leaf'));
    _compile(_moduleArgs('mid', deps: ['leaf']));
    _write('top/lib/top.dart', '''
import 'package:leaf/leaf.dart'
    if (dart.library.html) 'package:mid/mid.dart';

String headline() => greet('top');
''');
    final ProcessResult result = _run(
      _moduleArgs(
        'top',
        deps: ['leaf', 'mid'],
        extra: [
          '--check-imports',
          '--target-label',
          '//top',
          '--own-package',
          'top',
          '--direct-package',
          'leaf',
        ],
      ),
    );
    expect(result.exitCode, 1);
    expect(
      result.stderr,
      contains(
        "//top: top/lib/top.dart imports 'package:mid/mid.dart', but package "
        "'mid' is not a direct dependency of //top",
      ),
    );
    // With `mid` a direct dependency, the module compiles.
    _compile(
      _moduleArgs(
        'top',
        deps: ['leaf', 'mid'],
        out: 'allowed',
        inputs: {'leaf': 'out/leaf.koutline', 'mid': 'out/mid.koutline'},
        extra: [
          '--check-imports',
          '--target-label',
          '//top',
          '--own-package',
          'top',
          '--direct-package',
          'leaf',
          '--direct-package',
          'mid',
        ],
      ),
    );
  });

  test('a module whose own source imports a refused dart: library is '
      'refused under the layering check', () {
    _write('leaf/lib/reflect.dart', "import 'dart:mirrors';\n");
    final ProcessResult result = _run(
      _moduleArgs(
        'leaf',
        extra: [
          '--check-imports',
          '--target-label',
          '//leaf',
          '--own-package',
          'leaf',
          '--refused-library',
          'dart:mirrors',
        ],
      ),
    );
    expect(result.exitCode, 1);
    expect(
      result.stderr,
      contains(
        "//leaf: leaf/lib/reflect.dart imports 'dart:mirrors', which "
        '//dart:refused_dart_libraries refuses.',
      ),
    );
    // Without the setting the module compiles.
    _compile(
      _moduleArgs('leaf', extra: ['--check-imports', '--own-package', 'leaf']),
    );
  });

  test('a source directory compiles every file under it, named by its '
      'path under the URI prefix', () {
    final List<String> args = _moduleArgs('leaf');
    final request = <String>[
      for (var i = 0; i < args.length; i++)
        if (args[i] == '--source' || args[i] == '--input-source')
          ...[]
        else if (i > 0 &&
            (args[i - 1] == '--source' || args[i - 1] == '--input-source'))
          ...[]
        else
          args[i],
      '--source-dir',
      'package:leaf/',
      'leaf/lib',
    ];
    _compile(request);
    _compile(_moduleArgs('mid', deps: ['leaf']));
    _compile(_moduleArgs('top', deps: ['leaf', 'mid']));
    _compile(_entryArgs('app/main.dart', deps: ['leaf', 'mid', 'top']));
    final ProcessResult result = _runLinked('out/entry.kmod', [
      'out/leaf.kmod',
      'out/mid.kmod',
      'out/top.kmod',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      const LineSplitter().convert(result.stdout as String).first,
      'HELLO TOP! 8 0 1',
    );
  });

  test('an entry embeds its native-assets mapping, which the linked program '
      'resolves an @Native function by', () {
    _write('app/main.dart', '''
import 'dart:ffi';

@Native<Int32 Function()>(symbol: '${Platform.isWindows ? '_getpid' : 'getpid'}', assetId: 'package:app/pid')
external int getpid();

void main() => print(getpid() > 0 ? 'resolved' : 'zero');
''');
    _write(
      'abi.dart',
      'import "dart:ffi";\nvoid main() => print(Abi.current());\n',
    );
    final String abi =
        (Process.runSync(_dart, ['abi.dart'], workingDirectory: _ws.path).stdout
                as String)
            .trim();
    // The asset names a library that is nowhere: the VM only looks for it
    // when the mapping is in the program. Without one it finds the symbol in
    // the process.
    final lost = '${_ws.path}/nowhere/libpid.so';
    _write('native_assets.yaml', '''
format-version: [1, 0, 0]
native-assets:
  $abi:
    'package:app/pid': [absolute, '$lost']
''');
    _compile(_moduleArgs('leaf'));
    _compile(_entryArgs('app/main.dart', deps: ['leaf']));
    final ProcessResult unmapped = _runLinked('out/entry.kmod', []);
    expect(unmapped.exitCode, 0, reason: '${unmapped.stderr}');
    expect(_lines(unmapped), 'resolved\n');
    _compile(_moduleArgs('leaf', out: 'mapped'));
    _compile(
      _entryArgs(
        'app/main.dart',
        deps: ['leaf'],
        out: 'mapped',
        extra: ['--native-assets', 'native_assets.yaml'],
      ),
    );
    final ProcessResult mapped = _runLinked('mapped/entry.kmod', []);
    expect(mapped.exitCode, isNot(0));
    expect(
      mapped.stderr,
      anyOf(contains(lost), contains(lost.replaceAll('/', r'\'))),
    );
  });

  test('a library module refuses a native-assets mapping', () {
    _write(
      'native_assets.yaml',
      'format-version: [1, 0, 0]\nnative-assets: {}\n',
    );
    final ProcessResult result = _run(
      _moduleArgs('leaf', extra: ['--native-assets', 'native_assets.yaml']),
    );
    expect(result.exitCode, 64);
    expect(result.stderr, contains('--native-assets is an entry option'));
  });

  test('the unused-inputs list names the dependencies the front end did '
      'not need', () {
    _write('top/lib/top.dart', "String headline() => 'alone';\n");
    _compile(_moduleArgs('leaf'));
    _compile(_moduleArgs('mid', deps: ['leaf']));
    _compile(_moduleArgs('top', deps: ['leaf', 'mid']));
    expect(_text('out/top.unused'), 'out/leaf.koutline\nout/mid.koutline\n');
    expect(_text('out/mid.unused'), '');
  });

  test('the unused-inputs list keeps the dependency whose super class const '
      'constructor a constant of the module ran', () {
    _write('base/lib/base.dart', '''
class Base {
  const Base();

  final int value = 42;
}
''');
    _write('tone/lib/tone.dart', '''
mixin Tone {}
''');
    _write('sub/lib/sub.dart', '''
import 'package:base/base.dart';
import 'package:tone/tone.dart';

class Sub extends Base with Tone {
  const Sub();
}
''');
    _write('user/lib/user.dart', '''
import 'package:sub/sub.dart';

const Object sub = Sub();
''');
    _compile(_moduleArgs('base'));
    _compile(_moduleArgs('tone'));
    _compile(_moduleArgs('sub', deps: ['base', 'tone']));
    _compile(_moduleArgs('user', deps: ['base', 'sub', 'tone']));
    expect(_text('out/user.unused'), '');
  });

  test('the unused-inputs list keeps the dependency whose super class const '
      'constructor a constant in a body or a non-const initializer ran', () {
    // The module's outline drops bodies and non-const initializers, and it
    // is written before the unused inputs are: the constants must be read
    // before.
    _write('base/lib/base.dart', '''
class Base {
  const Base();

  final int value = 42;
}
''');
    _write('sub/lib/sub.dart', '''
import 'package:base/base.dart';

class Sub extends Base {
  const Sub();
}
''');
    _write('body/lib/body.dart', '''
import 'package:sub/sub.dart';

Object sub() => const Sub();
''');
    _write('field/lib/field.dart', '''
import 'package:sub/sub.dart';

final Object sub = const Sub();
''');
    _compile(_moduleArgs('base'));
    _compile(_moduleArgs('sub', deps: ['base']));
    _compile(_moduleArgs('body', deps: ['base', 'sub']));
    _compile(_moduleArgs('field', deps: ['base', 'sub']));
    expect(_text('out/body.unused'), '');
    expect(_text('out/field.unused'), '');
  });

  group('library digests', () {
    // `core`'s libraries: `a.dart` (with a part) and `b.dart` name nothing
    // of each other; `c.dart` names `b.dart`'s class in a signature; the
    // barrel exports all three.
    setUp(() {
      _write('core/lib/a.dart', '''
part 'a_part.dart';

class A {
  const A();

  int get one => 1;
}

const int k = 1;
''');
      _write('core/lib/a_part.dart', '''
part of 'a.dart';

int partValue() => 3;
''');
      _write('core/lib/b.dart', '''
class B {
  int get two => 2;
}
''');
      _write('core/lib/c.dart', '''
import 'b.dart';

B makeB() => B();
''');
      _write('core/lib/core.dart', '''
export 'a.dart';
export 'b.dart';
export 'c.dart';
''');
      _write('direct/lib/direct.dart', '''
import 'package:core/a.dart';

int useA() => const A().one + k;
''');
      _write('barrel/lib/barrel.dart', '''
import 'package:core/core.dart';

int useA() => const A().one;
''');
      _write('reach/lib/reach.dart', '''
import 'package:core/c.dart';

Object useC() => makeB();
''');
    });

    test('name each file of the module, with what it is', () {
      _compile(_digestArgs('core'));
      expect(
        _text('out/core.klib/.libraries'),
        '.shards\t64\n'
        'core/lib/a.dart\tlibrary\n'
        'core/lib/a_part.dart\tpart\n'
        'core/lib/b.dart\tlibrary\n'
        'core/lib/c.dart\tlibrary\n'
        'core/lib/core.dart\tlibrary\n',
      );
      expect(
        _text('out/core.klib/core/lib/a_part.dart'),
        'part of core/lib/a.dart\n',
      );
      expect(
        _text('out/core.klib/core/lib/b.dart'),
        matches(r'^[0-9a-f]{64}\n$'),
      );
    });

    // Bazel names every path with `/`, on every host; a key given with
    // Windows' `\` is the same key, and the module writes and lists it,
    // and a dependant names its digest, with `/`.
    test('name each digest with `/` between segments, whatever the request '
        'used', () {
      // The request with Windows' separator in each digest path it names.
      List<String> windows(List<String> args) {
        const flags = {'--library-digest', '--output-library-digests'};
        final List<String> out = List.of(args);
        for (var i = 1; i < out.length; i++) {
          if (flags.contains(out[i - 1]) ||
              (i > 1 && out[i - 2] == '--input-library-digests')) {
            out[i] = out[i].replaceAll('/', r'\');
          }
        }
        return out;
      }

      _compile(windows(_digestArgs('core')));
      expect(
        _text('out/core.klib/.libraries'),
        '.shards\t64\n'
        'core/lib/a.dart\tlibrary\n'
        'core/lib/a_part.dart\tpart\n'
        'core/lib/b.dart\tlibrary\n'
        'core/lib/c.dart\tlibrary\n'
        'core/lib/core.dart\tlibrary\n',
      );
      expect(
        _text('out/core.klib/core/lib/b.dart'),
        matches(r'^[0-9a-f]{64}\n$'),
      );
      _compile(
        windows(_digestArgs('direct', deps: ['core'], digestDeps: ['core'])),
      );
      final Set<String> unused = _unused('direct');
      expect(unused, contains('out/core.koutline'));
      expect(unused.where((line) => line.contains(r'\')), isEmpty);
      expect(_unusedKeys('direct'), {
        'core/lib/a_part.dart',
        'core/lib/b.dart',
        'core/lib/c.dart',
        'core/lib/core.dart',
      });
    });

    test('write each exported name in the shard of its hash, with what it '
        'names and the library that exports it', () {
      _compile(_digestArgs('core'));
      final List<String> all = [
        for (var i = 0; i < 64; i++)
          ..._text('out/core.klib/.names/$i').split('\n'),
      ]..removeWhere((line) => line.isEmpty);
      expect(
        all.where((line) => line.startsWith('makeB\t')),
        unorderedEquals([
          'makeB\tfunction\tpackage:core/c.dart\tcore/lib/c.dart',
          'makeB\tfunction\tpackage:core/c.dart\tcore/lib/core.dart',
        ]),
      );
      expect(
        all.where((line) => line.startsWith('k\t')),
        unorderedEquals([
          'k\tconst\tpackage:core/a.dart\tcore/lib/a.dart',
          'k\tconst\tpackage:core/a.dart\tcore/lib/core.dart',
        ]),
      );
      expect(_text('out/core.klib/.extensions'), '');
    });

    test('change for an edit to the outline of their library only', () {
      _compile(_digestArgs('core'));
      String digest(String out, String file) =>
          _text('$out/core.klib/core/lib/$file');
      final edits = <String, (String, String Function(String))>{
        'a body edit': ('a.dart', (s) => s.replaceFirst('=> 1;', '=> 2;')),
        'a body edit in a part': (
          'a_part.dart',
          (s) => s.replaceFirst('=> 3;', '=> 4;'),
        ),
        'a new getter': (
          'b.dart',
          (s) => s.replaceFirst(
            'int get two',
            'int get three => 3;\n  int get two',
          ),
        ),
        'a changed const value': (
          'a.dart',
          (s) => s.replaceFirst('k = 1', 'k = 2'),
        ),
        'a new function in a part': (
          'a_part.dart',
          (s) => '$s\nint added() => 1;\n',
        ),
      };
      final changes = <String, Set<String>>{
        'a body edit': {},
        'a body edit in a part': {},
        'a new getter': {'b.dart'},
        'a changed const value': {'a.dart'},
        // The part's own digest names its library; the library's changes.
        // The barrel's does not: what it exports is in the name shards.
        'a new function in a part': {'a.dart'},
      };
      final Map<String, String> original = {
        for (final String file in ['a.dart', 'a_part.dart', 'b.dart'])
          file: _text('core/lib/$file'),
      };
      for (final MapEntry(key: String name, value: (String file, edit))
          in edits.entries) {
        original.forEach((f, text) => _write('core/lib/$f', text));
        _write('core/lib/$file', edit(original[file]!));
        expect(_text('core/lib/$file'), isNot(original[file]), reason: name);
        _compile(_digestArgs('core', out: 'edited'));
        for (final f in [
          'a.dart',
          'a_part.dart',
          'b.dart',
          'c.dart',
          'core.dart',
        ]) {
          expect(
            digest('edited', f),
            changes[name]!.contains(f)
                ? isNot(digest('out', f))
                : digest('out', f),
            reason: '$name: $f',
          );
        }
        expect(
          _text('edited/core.klib/.libraries'),
          _text('out/core.klib/.libraries'),
        );
        // A new name changes its shard, and only that one.
        final changed = <int>{
          for (var i = 0; i < 64; i++)
            if (_text('edited/core.klib/.names/$i') !=
                _text('out/core.klib/.names/$i'))
              i,
        };
        expect(
          changed,
          name == 'a new function in a part' ? hasLength(1) : isEmpty,
          reason: name,
        );
      }
    });

    test('let the unused-inputs list name a module a dependant needs, with '
        'the digest of each library it did not use', () {
      _compile(_digestArgs('core'));
      _compile(_digestArgs('direct', deps: ['core'], digestDeps: ['core']));
      final Set<String> unused = _unused('direct');
      expect(unused, contains('out/core.koutline'));
      expect(_unusedKeys('direct'), {
        'core/lib/a_part.dart',
        'core/lib/b.dart',
        'core/lib/c.dart',
        'core/lib/core.dart',
      });
      expect(unused, isNot(contains('out/core.klib/.libraries')));
      expect(unused, isNot(contains('out/core.klib/.extensions')));
      // The shards of the names it looks up are used; the others are not.
      final Set<int> looked = {
        for (final String name in ['import', 'int', 'A', 'k'])
          _shardOf(name, 64),
      };
      expect(_unusedShards('direct'), {
        for (var i = 0; i < 64; i++)
          if (!looked.contains(i)) i,
      });
      // Without the digests as inputs, the module stands for them all.
      _compile(
        _moduleArgs(
          'direct',
          deps: ['core'],
          out: 'plain',
          inputs: {'core': 'out/core.koutline'},
        ),
      );
      expect(_text('plain/direct.unused'), '');
    });

    test(
      'keep the digest of a library an outline the dependant used names',
      () {
        _compile(_digestArgs('core'));
        _compile(_digestArgs('reach', deps: ['core'], digestDeps: ['core']));
        expect(_unused('reach'), contains('out/core.koutline'));
        expect(_unusedKeys('reach'), {
          'core/lib/a.dart',
          'core/lib/a_part.dart',
          'core/lib/core.dart',
        });
      },
    );

    // The front end marks every library a barrel exports as needed when it
    // builds the scope of the barrel's importer, whatever the importer uses.
    // The importer uses what it names and looks up, as any other does.
    test('keep only the digest of the library a dependant uses through a '
        'barrel', () {
      _compile(_digestArgs('core'));
      _compile(_digestArgs('barrel', deps: ['core'], digestDeps: ['core']));
      expect(_unused('barrel'), contains('out/core.koutline'));
      expect(_unusedKeys('barrel'), {
        'core/lib/a_part.dart',
        'core/lib/b.dart',
        'core/lib/c.dart',
        'core/lib/core.dart',
      });
    });

    test('keep the digest of the library whose super class const '
        'constructor a constant of the dependant ran', () {
      _write('core/lib/base.dart', '''
class Base {
  const Base();

  final int value = 42;
}
''');
      _write('core/lib/sub.dart', '''
import 'base.dart';

class Sub extends Base {
  const Sub();
}
''');
      _write('user/lib/user.dart', '''
import 'package:core/sub.dart';

Object sub() => const Sub();
''');
      _compile(_digestArgs('core'));
      _compile(_digestArgs('user', deps: ['core'], digestDeps: ['core']));
      expect(_unused('user'), contains('out/core.koutline'));
      expect(_unusedKeys('user'), isNot(contains('core/lib/base.dart')));
      expect(_unusedKeys('user'), isNot(contains('core/lib/sub.dart')));
      expect(_unusedKeys('user'), contains('core/lib/b.dart'));
      // And that digest follows the field initializer.
      final String before = _text('out/core.klib/core/lib/base.dart');
      _write(
        'core/lib/base.dart',
        _text('core/lib/base.dart').replaceFirst('42', '43'),
      );
      _compile(_digestArgs('core', out: 'edited'));
      expect(_text('edited/core.klib/core/lib/base.dart'), isNot(before));
    });

    test('a dependant compiled again after an edit to a library it did not '
        'use is byte-identical', () {
      _compile(_digestArgs('core'));
      _compile(_digestArgs('direct', deps: ['core'], digestDeps: ['core']));
      expect(_unusedKeys('direct'), contains('core/lib/b.dart'));
      _write(
        'core/lib/b.dart',
        _text('core/lib/b.dart')
            .replaceFirst('int get two', 'int get three => 3;\n  int get two'),
      );
      _compile(_digestArgs('core', out: 'edited'));
      expect(
        _text('edited/core.klib/core/lib/b.dart'),
        isNot(_text('out/core.klib/core/lib/b.dart')),
      );
      expect(
        _text('edited/core.klib/core/lib/a.dart'),
        _text('out/core.klib/core/lib/a.dart'),
      );
      expect(_recompile('direct'), _Recompiled.same);
    });

    test('a worker reaches what an edited library names, through a library '
        'it kept loaded', () async {
      // `user` uses `core`'s `d.dart`, and `link`, whose outline names
      // `core`'s `B`; after an edit, `B` names `E`. The worker keeps `link`'s
      // outline loaded across the edit.
      _write('core/lib/d.dart', 'int d() => 4;\n');
      _write('core/lib/e.dart', 'class E {}\n');
      _write('link/lib/link.dart', '''
import 'package:core/b.dart';

B makeB() => B();
''');
      _write('user/lib/user.dart', '''
import 'package:core/d.dart';
import 'package:link/link.dart';

int useD() => d();

Object useLink() => makeB();
''');
      final _Worker worker = await _Worker.start();
      Future<void> compile(List<String> args) async {
        final ({int exitCode, String output}) result = await worker.request(
          args,
        );
        expect(result.exitCode, 0, reason: result.output);
      }

      List<String> userArgs() =>
          _digestArgs('user', deps: ['core', 'link'], digestDeps: ['core']);
      await compile(_digestArgs('core'));
      await compile(_moduleArgs('link', deps: ['core']));
      await compile(userArgs());
      expect(_unused('user'), contains('out/core.koutline'));
      expect(_unusedKeys('user'), {
        'core/lib/a.dart',
        'core/lib/a_part.dart',
        'core/lib/core.dart',
        'core/lib/e.dart',
      });
      _write('core/lib/b.dart', '''
import 'e.dart';

class B {
  E get e => E();
}
''');
      await compile(_digestArgs('core'));
      await compile(userArgs());
      expect(_unusedKeys('user'), {
        'core/lib/a.dart',
        'core/lib/a_part.dart',
        'core/lib/core.dart',
      });
      expect(await worker.close(), 0);
    });

    // Each edit below changes what the dependant compiles to, or makes it
    // fail: Bazel must rerun it. The dependant imports `core`'s barrel and
    // reaches the edited library only through it, or not at all.
    group('rerun a dependant for', () {
      void expectRerun(
        String user,
        void Function() edit, {
        required _Recompiled expected,
        List<String> deps = const ['core'],
      }) {
        expect(
          _rerunsAfter(user, edit, deps: deps),
          isTrue,
          reason: 'Bazel would skip $user',
        );
        expect(_recompile(user, deps: deps), expected);
      }

      test('a changed signature of a function it calls', () {
        _write('user/lib/user.dart', '''
import 'package:core/core.dart';

Object useC() => makeB().two;
''');
        expectRerun(
          'user',
          () => _edit('core/lib/b.dart', 'int get two', 'num get two'),
          expected: _Recompiled.changed,
        );
      });

      test('a changed constant it folds', () {
        _write('user/lib/user.dart', '''
import 'package:core/core.dart';

const int twice = k * 2;

int useK() => twice;
''');
        expectRerun(
          'user',
          () => _edit('core/lib/a.dart', 'k = 1', 'k = 2'),
          expected: _Recompiled.changed,
        );
      });

      test("an edit to a super class's const constructor a constant of it "
          'ran', () {
        _write('core/lib/base.dart', '''
class Base {
  const Base();

  final int value = 42;
}
''');
        _write('core/lib/sub.dart', '''
import 'base.dart';

class Sub extends Base {
  const Sub();
}
''');
        _edit('core/lib/core.dart', "export 'c.dart';", '''
export 'c.dart';
export 'sub.dart';''');
        _write('user/lib/user.dart', '''
import 'package:core/core.dart';

const Object sub = Sub();
''');
        expectRerun(
          'user',
          () => _edit('core/lib/base.dart', '42', '43'),
          expected: _Recompiled.changed,
        );
      });

      test('a new name that conflicts with one it imports from elsewhere', () {
        _write('other/lib/other.dart', 'int foo() => 1;\n');
        _write('user/lib/user.dart', '''
import 'package:core/core.dart';
import 'package:other/other.dart';

int useFoo() => foo();
''');
        expectRerun(
          'user',
          () => _append('core/lib/b.dart', 'int foo() => 2;\n'),
          deps: ['core', 'other'],
          expected: _Recompiled.fails,
        );
      });

      test('a new name that conflicts through an import prefix it shares, '
          'with a name it declares itself', () {
        _write('other/lib/other.dart', 'int foo() => 1;\n');
        _write('user/lib/user.dart', '''
import 'package:core/core.dart' as p;
import 'package:other/other.dart' as p;

int foo() => 0;

int useFoo() => p.foo();
''');
        expectRerun(
          'user',
          () => _append('core/lib/b.dart', 'int foo() => 2;\n'),
          deps: ['core', 'other'],
          expected: _Recompiled.fails,
        );
      });

      test('a new name that shadows a dart:core one it uses', () {
        _write('user/lib/user.dart', '''
import 'package:core/core.dart';

bool same() => identical(1, 1);
''');
        expectRerun(
          'user',
          () => _append(
            'core/lib/b.dart',
            'bool identical(Object? a, Object? b) => false;\n',
          ),
          expected: _Recompiled.changed,
        );
      });

      test('a new name that an unqualified use of an inherited member now '
          'finds', () {
        _edit('core/lib/b.dart', 'int get two => 2;', '''
int get two => 2;

  int get size => 1;''');
        _write('user/lib/user.dart', '''
import 'package:core/core.dart';

class MyB extends B {
  int twice() => size * 2;
}
''');
        expectRerun(
          'user',
          () => _append('core/lib/c.dart', 'int size = 7;\n'),
          expected: _Recompiled.changed,
        );
      });

      test('a new extension more specific than the one it uses', () {
        _append('core/lib/a.dart', '''
extension OnObject on Object {
  int tag() => 1;
}
''');
        _write('user/lib/user.dart', '''
import 'package:core/core.dart';

int useTag() => 'x'.tag();
''');
        expectRerun(
          'user',
          () => _append('core/lib/b.dart', '''
extension OnString on String {
  int tag() => 2;
}
'''),
          expected: _Recompiled.changed,
        );
      });

      test('an edit to an extension it does not use that makes it apply', () {
        _append('core/lib/a.dart', '''
extension OnObject on Object {
  int tag() => 1;
}
''');
        _append('core/lib/b.dart', '''
extension OnInt on int {
  int tag() => 2;
}
''');
        _write('user/lib/user.dart', '''
import 'package:core/core.dart';

int useTag() => 'x'.tag();
''');
        expectRerun(
          'user',
          () => _edit('core/lib/b.dart', 'on int', 'on String'),
          expected: _Recompiled.changed,
        );
      });

      test('a new name in a library it re-exports', () {
        _write('user/lib/user.dart', '''
export 'package:core/core.dart';

int own() => 1;
''');
        expectRerun(
          'user',
          () => _append('core/lib/b.dart', 'int added() => 1;\n'),
          expected: _Recompiled.changed,
        );
      });
    });

    // The edits a barrel's importer that uses `a.dart` alone need not see.
    group('skip a dependant that reaches the edited library only through a '
        'barrel, for', () {
      void expectSkip(void Function() edit) {
        expect(
          _rerunsAfter('barrel', edit),
          isFalse,
          reason: 'Bazel would rerun barrel',
        );
        expect(_recompile('barrel'), _Recompiled.same);
      }

      test('a body edit', () {
        expectSkip(() => _edit('core/lib/b.dart', '=> 2;', '=> 3;'));
      });

      test('a getter added to a class', () {
        expectSkip(
          () => _edit(
            'core/lib/b.dart',
            'int get two',
            'int get three => 3;\n  int get two',
          ),
        );
      });

      test('a new top-level function', () {
        // `addedFunction`'s shard holds none of the names `barrel` looks
        // up, as the expectation below checks.
        expect({
          for (final String name in ['import', 'int', 'A']) _shardOf(name, 64),
        }, isNot(contains(_shardOf('addedFunction', 64))));
        expectSkip(
          () => _append('core/lib/b.dart', 'int addedFunction() => 1;\n'),
        );
      });
    });
  });
  group("a flavour's fix-up of a module compiled without its environment", () {
    // `reader` reads the environment; `user` folds one of `reader`'s
    // environment constants into its own; `bystander` uses a library of
    // `reader` that reads nothing.
    setUp(() {
      _write('reader/lib/reader.dart', '''
const String api = String.fromEnvironment('API', defaultValue: 'none');
const bool hasX = bool.hasEnvironment('X');
''');
      _write('reader/lib/tools.dart', '''
int twice(int x) => x * 2;
''');
      _write('user/lib/user.dart', r"""
import 'package:reader/reader.dart';

const String banner = 'api=$api x=$hasX';
""");
      _write('bystander/lib/bystander.dart', '''
import 'package:reader/tools.dart';

int four() => twice(2);
''');
      _write('app/main.dart', r"""
import 'package:bystander/bystander.dart';
import 'package:user/user.dart';

void main() => print('$banner ${four()}');
""");
    });

    const modules = {
      'reader': <String>[],
      'user': ['reader'],
      'bystander': ['reader'],
    };

    /// The request for [name] into [out] with [defines], its digests and
    /// its dependencies' digests.
    List<String> request(String name, String out, List<String> defines) => [
      ..._digestArgs(
        name,
        deps: modules[name]!,
        digestDeps: modules[name]!,
        out: out,
      ),
      ...defines,
    ];

    /// The shared modules, compiled without the flavour's environment, each
    /// recording what it read.
    void shared() {
      for (final String name in modules.keys) {
        _compile([
          ...request(name, 'shared', []),
          '--output-env-record',
          'shared/$name.env',
        ]);
      }
    }

    /// Fixes each module up for [defines] into `flavour`, compiles it the
    /// way a build without sharing does into `direct`, and returns the
    /// marker of each fix-up after checking that both wrote the same bytes.
    Map<String, String> fixUp(List<String> defines) {
      final markers = <String, String>{};
      for (final String name in modules.keys) {
        _compile([
          ...request(name, 'flavour', defines),
          '--fixup-of',
          'shared/$name.kmod',
          'shared/$name.koutline',
          'shared/$name.excluded',
          'shared/$name.unused',
          'shared/$name.env',
          'shared/$name.klib',
          '--fixup-marker',
          'flavour/$name.fixup',
          for (final String dep in modules[name]!) ...[
            '--fixup-dep',
            'flavour/$dep.koutline',
            'flavour/$dep.fixup',
            'shared/$dep.koutline',
            '--fixup-dep-digests',
            'flavour/$dep.koutline',
            'shared/$dep.klib',
          ],
        ]);
        _compile(request(name, 'direct', defines));
        markers[name] = _text('flavour/$name.fixup').trim();
        for (final tree in ['kmod', 'koutline', 'klib']) {
          expect(
            _sameTree('flavour/$name.$tree', 'direct/$name.$tree'),
            isTrue,
            reason: '$name.$tree for $defines',
          );
        }
        expect(
          _text('flavour/$name.excluded'),
          _text('direct/$name.excluded'),
          reason: name,
        );
      }
      return markers;
    }

    /// What the program linked from `flavour`'s modules prints.
    String run(List<String> defines) {
      _compile([
        ..._entryArgs(
          'app/main.dart',
          deps: ['reader', 'user', 'bystander'],
          out: 'flavour',
        ),
        ...defines,
      ]);
      return _lines(
        _runLinked('flavour/entry.kmod', [
          for (final String name in ['reader', 'user', 'bystander'])
            'flavour/$name.kmod',
        ]),
      );
    }

    test('a compile records each key it reads, with the value it saw', () {
      shared();
      final reader =
          jsonDecode(_text('shared/reader.env')) as Map<String, dynamic>;
      expect(reader['all'], isFalse);
      expect(reader['read'], containsPair('API', null));
      expect(reader['read'], containsPair('X', null));
      for (final name in ['user', 'bystander']) {
        final record =
            jsonDecode(_text('shared/$name.env')) as Map<String, dynamic>;
        expect(record['all'], isFalse, reason: name);
        expect(
          (record['read'] as Map).keys,
          isNot(anyOf(contains('API'), contains('X'))),
          reason: name,
        );
      }
    });

    test('compiles again a module that reads a key the flavour sets, and '
        'one that folds its constant; copies the others', () {
      shared();
      expect(fixUp(['-DAPI=qa']), {
        'reader': 'compiled',
        'user': 'compiled',
        'bystander': 'copied',
      });
      expect(run(['-DAPI=qa']), 'api=qa x=false 4\n');
    });

    test('compiles again a module whose bool.hasEnvironment the flavour '
        'answers otherwise', () {
      shared();
      expect(fixUp(['-DX=']), {
        'reader': 'compiled',
        'user': 'compiled',
        'bystander': 'copied',
      });
      expect(run(['-DX=']), 'api=none x=true 4\n');
    });

    test('a module compiled again to the shared bytes leaves its dependants '
        'copied', () {
      shared();
      // `API`'s default, set: `reader` reads it, and compiles to the same.
      expect(fixUp(['-DAPI=none']), {
        'reader': 'compiled-same',
        'user': 'copied',
        'bystander': 'copied',
      });
      expect(run(['-DAPI=none']), 'api=none x=false 4\n');
    });

    test('copies every module when the flavour sets only keys no module '
        'reads, byte for byte what each compiles to', () {
      shared();
      expect(fixUp(['-DOTHER=1']), {
        'reader': 'copied',
        'user': 'copied',
        'bystander': 'copied',
      });
      expect(run(['-DOTHER=1']), 'api=none x=false 4\n');
    });

    test('a worker records what a compile reads on a state it reuses, and '
        'on a module it keeps', () async {
      final _Worker worker = await _Worker.start(
        flags: ['--keep-module-min-sources=2'],
      );
      // `reader` (two sources) is a kept module, compiled twice, the second
      // time reusing every library; `bystander` (one source) starts the
      // shared state.
      for (final (int i, String name) in [
        'reader',
        'reader',
        'bystander',
      ].indexed) {
        final ({int exitCode, String output}) result = await worker.request([
          ...request(name, 'w', []),
          '--output-env-record',
          'w/$name.$i.env',
        ]);
        expect(result.exitCode, 0, reason: result.output);
      }
      for (final i in [0, 1]) {
        final record =
            jsonDecode(_text('w/reader.$i.env')) as Map<String, dynamic>;
        expect(record['all'], isFalse, reason: '$i');
        expect(record['read'], containsPair('API', null), reason: '$i');
      }
      // `user` (one source) compiles on the shared state `bystander`
      // started, which holds an equal environment: the front end reads the
      // map of that state.
      final ({int exitCode, String output}) user = await worker.request([
        ...request('user', 'w', []),
        '--output-env-record',
        'w/user.env',
      ]);
      expect(user.exitCode, 0, reason: user.output);
      expect(
        (jsonDecode(_text('w/user.env')) as Map<String, dynamic>)['all'],
        isFalse,
      );
      expect(await worker.close(), 0);
    });
  });

  group('the product build of a module is the test build of every module that '
      'reads no `dart.vm.product`', () {
    // `reader` reads `dart.vm.product`; `user` folds it into its own
    // constant; `bystander` uses a library of `reader` that reads nothing;
    // `plain` imports none of them and asserts; `awaiter` has an `await for`,
    // the one construct the VM target lowers by `dart.vm.product`.
    setUp(() {
      _write('reader/lib/reader.dart', '''
const bool isProduct = bool.fromEnvironment('dart.vm.product');
''');
      _write('reader/lib/tools.dart', '''
int twice(int x) => x * 2;
''');
      _write('user/lib/user.dart', r"""
import 'package:reader/reader.dart';

const String banner = 'product=$isProduct';
""");
      _write('bystander/lib/bystander.dart', '''
import 'package:reader/tools.dart';

int four() => twice(2);
''');
      _write('plain/lib/plain.dart', '''
int checked(int x) {
  assert(x > 0, 'positive');
  return x;
}
''');
      _write('awaiter/lib/awaiter.dart', '''
Future<int> sum(Stream<int> values) async {
  var total = 0;
  await for (final int value in values) {
    total += value;
  }
  return total;
}
''');
      _write('app/main.dart', r"""
import 'package:awaiter/awaiter.dart';
import 'package:bystander/bystander.dart';
import 'package:plain/plain.dart';
import 'package:user/user.dart';

Future<void> main() async {
  final int total = await sum(Stream.fromIterable([1, 2]));
  print('$banner ${four()} ${checked(1)} $total');
}
""");
    });

    const modules = {
      'reader': <String>[],
      'user': ['reader'],
      'bystander': ['reader'],
      'plain': <String>[],
      'awaiter': <String>[],
    };

    List<String> request(String name, String out, bool product) => [
      ..._digestArgs(
        name,
        deps: modules[name]!,
        digestDeps: modules[name]!,
        out: out,
      ),
      '-Ddart.vm.product=$product',
    ];

    /// The binary configuration's modules (product), each with its record.
    void shared() {
      for (final String name in modules.keys) {
        _compile([
          ...request(name, 'shared', true),
          '--output-env-record',
          'shared/$name.env',
        ]);
      }
    }

    /// The test configuration's modules (not product), fixed up from the
    /// product ones into `flavour` and compiled directly into `direct`:
    /// each marker, after checking both wrote the same bytes.
    Map<String, String> fixUp() {
      final markers = <String, String>{};
      for (final String name in modules.keys) {
        _compile([
          ...request(name, 'flavour', false),
          '--fixup-of',
          'shared/$name.kmod',
          'shared/$name.koutline',
          'shared/$name.excluded',
          'shared/$name.unused',
          'shared/$name.env',
          'shared/$name.klib',
          '--fixup-marker',
          'flavour/$name.fixup',
          for (final String dep in modules[name]!) ...[
            '--fixup-dep',
            'flavour/$dep.koutline',
            'flavour/$dep.fixup',
            'shared/$dep.koutline',
            '--fixup-dep-digests',
            'flavour/$dep.koutline',
            'shared/$dep.klib',
          ],
        ]);
        _compile(request(name, 'direct', false));
        markers[name] = _text('flavour/$name.fixup').trim();
        for (final tree in ['kmod', 'koutline', 'klib']) {
          expect(
            _sameTree('flavour/$name.$tree', 'direct/$name.$tree'),
            isTrue,
            reason: '$name.$tree',
          );
        }
        expect(
          _text('flavour/$name.excluded'),
          _text('direct/$name.excluded'),
          reason: name,
        );
      }
      return markers;
    }

    test('a compile records the `dart.vm.product` it reads, and an `await '
        'for` as a read of it, and no other module does', () {
      shared();
      final reader =
          jsonDecode(_text('shared/reader.env')) as Map<String, dynamic>;
      expect(reader['all'], isFalse);
      expect(reader['read'], containsPair('dart.vm.product', 'true'));
      final awaiter =
          jsonDecode(_text('shared/awaiter.env')) as Map<String, dynamic>;
      expect(awaiter['all'], isFalse);
      expect(awaiter['read'], containsPair('dart.vm.product', 'true'));
      for (final name in ['user', 'bystander', 'plain']) {
        final record =
            jsonDecode(_text('shared/$name.env')) as Map<String, dynamic>;
        expect(record['all'], isFalse, reason: name);
        expect(
          (record['read'] as Map).keys,
          isNot(contains('dart.vm.product')),
          reason: name,
        );
      }
    });

    test('compiles again the module that reads it and the one that folds '
        'it or lowers an `await for`, and copies the others, byte for byte what a direct compile '
        'writes', () {
      shared();
      expect(fixUp(), {
        'reader': 'compiled',
        'user': 'compiled',
        'bystander': 'copied',
        'plain': 'copied',
        'awaiter': 'compiled',
      });
      _compile([
        ..._entryArgs(
          'app/main.dart',
          deps: ['reader', 'user', 'bystander', 'plain', 'awaiter'],
          out: 'flavour',
        ),
        '-Ddart.vm.product=false',
      ]);
      expect(
        _lines(
          _runLinked('flavour/entry.kmod', [
            for (final String name in modules.keys) 'flavour/$name.kmod',
          ]),
        ),
        'product=false 4 1 3\n',
      );
    });
  });
}

const _timingEnv = 'RULES_DART_WORKER_TIMING';
