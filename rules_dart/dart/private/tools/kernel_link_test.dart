// Tests the `kernel_link` persistent worker's top-level error handler: a
// request that fails before linking still gets an answered response, and the
// error is also written to stderr (Bazel keeps worker stderr in the worker
// log). And its timing line (`--worker-timing`): one per request, naming what
// the caches served and why they dropped what they kept, and none when off.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';

late String _toolDillPath;
late String _dartBin;
late Directory _tmp;

void main(List<String> args) {
  final r = Runfiles.create();
  if (args.length >= 2) {
    _toolDillPath = r.rlocation(args[0]);
    // `kernel_link` is an AOT snapshot: `dartaotruntime`, next to `dart`, runs it.
    final String dart = r.rlocation(args[1]);
    _dartBin =
        '${File(dart).parent.path}/dartaotruntime'
        '${Platform.isWindows ? '.exe' : ''}';
  } else {
    _toolDillPath = '';
    _dartBin = '';
  }

  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('kernel_link_test.');
  });

  tearDown(() {
    _tmp.deleteSync(recursive: true);
  });

  test(
    'persistent worker answers a failing request and logs to stderr',
    skip: _toolDillPath.isEmpty ? 'kernel_link worker not in runfiles' : null,
    () async {
      final Process proc = await Process.start(_dartBin, [
        _toolDillPath,
        '--persistent_worker',
      ]);
      final Future<String> stderrFuture = proc.stderr
          .transform(utf8.decoder)
          .join();
      // A `@`-file that does not exist: param expansion throws before any
      // linking runs, exercising the worker's top-level handler.
      proc.stdin.add(
        _requestFrameForTest(['@${_tmp.path}/no-such-param-file.txt'], 5),
      );
      await proc.stdin.flush();
      final (
        int code,
        String output,
        int requestId,
      ) = await _readResponseForTest(StreamIterator(proc.stdout))
          .timeout(const Duration(minutes: 2));
      expect(requestId, 5);
      expect(code, 1);
      expect(output, contains('unhandled exception'));
      await proc.stdin.close();
      expect(await proc.exitCode, 0);
      expect(await stderrFuture, contains('unhandled exception'));
    },
  );

  group('a module whose kernels are bundled', () {
    final String? skip = _toolDillPath.isEmpty
        ? 'kernel_link worker not in runfiles'
        : null;

    /// A module `dep` of three kernels, `a` (imports `b`), `b` and `c`, and an
    /// entry that imports `a`: one file per kernel when [bundled] is false,
    /// else `a` and `b` in one bundle and `c` in another.
    List<String> write({
      required bool bundled,
      int offsetOfB = 3,
      bool dropOffsetOfB = false,
    }) {
      final name = bundled ? 'bundled' : 'plain';
      File('${_tmp.path}/$name/entry/index.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '{"version": 1, "sccs": [{"dill": "entry.dill", "defines": [], '
          '"imports": ["dep/lib/a.dart"]}]}',
        );
      File('${_tmp.path}/$name/entry/entry.dill').writeAsStringSync('E');
      const kernels = [
        ('0.dill', 'dep/lib/a.dart', ['dep/lib/b.dart'], 'AAA'),
        ('1.dill', 'dep/lib/b.dart', <String>[], 'BB'),
        ('2.dill', 'dep/lib/c.dart', <String>[], 'C'),
      ];
      final entries = <Map<String, Object>>[];
      for (final (
            int i,
            (String dill, String key, List<String> imports, String bytes),
          )
          in kernels.indexed) {
        entries.add({
          'dill': dill,
          'defines': [key],
          'imports': imports,
          if (bundled) ...{
            'bundle': i < 2 ? 'k0.bin' : 'k1.bin',
            if (!(dropOffsetOfB && i == 1)) 'offset': i == 1 ? offsetOfB : 0,
            'length': bytes.length,
          },
        });
        if (!bundled) {
          File('${_tmp.path}/$name/dep/$dill')
            ..createSync(recursive: true)
            ..writeAsStringSync(bytes);
        }
      }
      if (bundled) {
        File('${_tmp.path}/$name/dep/k0.bin')
          ..createSync(recursive: true)
          ..writeAsStringSync('AAABB');
        File('${_tmp.path}/$name/dep/k1.bin').writeAsStringSync('C');
      }
      File('${_tmp.path}/$name/dep/index.json').writeAsStringSync(
        jsonEncode({'version': bundled ? 2 : 1, 'sccs': entries}),
      );
      return [
        '${_tmp.path}/$name/out.dill',
        '${_tmp.path}/$name/entry',
        '${_tmp.path}/$name/dep',
      ];
    }

    test(
      'links the same bytes as a module of one file per kernel',
      skip: skip,
      () async {
        for (final bundled in [false, true]) {
          final List<String> args = write(bundled: bundled);
          final ProcessResult result = await Process.run(_dartBin, [
            _toolDillPath,
            ...args,
          ]);
          expect(result.exitCode, 0, reason: '${result.stderr}');
        }
        final List<int> plain = File('${_tmp.path}/plain/out.dill')
            .readAsBytesSync();
        final List<int> bundled = File('${_tmp.path}/bundled/out.dill')
            .readAsBytesSync();
        // The entry and the two kernels it reaches; `c` is not reached.
        expect(
          utf8.decode(plain),
          allOf(
            startsWith('E'),
            contains('AAA'),
            contains('BB'),
            isNot(contains('C')),
          ),
        );
        expect(bundled, plain);
      },
    );

    test(
      'names the kernel an index puts outside its bundle',
      skip: skip,
      () async {
        final List<String> args = write(bundled: true, offsetOfB: 9);
        final ProcessResult result = await Process.run(_dartBin, [
          _toolDillPath,
          ...args,
        ]);
        expect(result.exitCode, isNot(0));
        expect('${result.stderr}', contains('the index lists'));
        expect('${result.stderr}', contains('dep:1.dill'));
      },
    );

    test(
      'a missing offset fails naming the kernel and its bundle',
      skip: skip,
      () async {
        final List<String> args = write(bundled: true, dropOffsetOfB: true);
        final ProcessResult result = await Process.run(_dartBin, [
          _toolDillPath,
          ...args,
        ]);
        expect(result.exitCode, isNot(0));
        expect('${result.stderr}', contains('dep:1.dill'));
        expect('${result.stderr}', contains('dep/k0.bin'));
        expect('${result.stderr}', isNot(contains("type 'Null'")));
      },
    );
  });

  group('with --worker-timing', () {
    final String? skip = _toolDillPath.isEmpty
        ? 'kernel_link worker not in runfiles'
        : null;

    /// Writes an entry module that imports the one library of a dependency
    /// module, and returns the link's arguments.
    List<String> writeModules() {
      File('${_tmp.path}/entry/index.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '{"version": 1, "sccs": [{"dill": "entry.dill", "defines": [], '
          '"imports": ["dep/lib/a.dart"]}]}',
        );
      File('${_tmp.path}/entry/entry.dill').writeAsStringSync('entry');
      File('${_tmp.path}/dep/index.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '{"version": 1, "sccs": [{"dill": "0.dill", '
          '"defines": ["dep/lib/a.dart"], "imports": []}]}',
        );
      File('${_tmp.path}/dep/0.dill').writeAsStringSync('dep');
      return [
        '${_tmp.path}/out.dill',
        '${_tmp.path}/entry',
        '${_tmp.path}/dep',
      ];
    }

    /// Each input's digest, as Bazel sends it: [dep] for the dependency's
    /// kernel.
    Map<String, Uint8List> digests(int dep) => {
      for (final (String path, int digest) in [
        ('entry/index.json', 1),
        ('entry/entry.dill', 2),
        ('dep/index.json', 3),
        ('dep/0.dill', dep),
      ])
        '${_tmp.path}/$path': Uint8List.fromList([digest]),
    };

    test(
      'writes one line per request: the phases, what the caches did, and '
      'why they dropped what they kept',
      skip: skip,
      () async {
        final List<String> args = writeModules();
        final Process proc = await Process.start(_dartBin, [
          _toolDillPath,
          '--persistent_worker',
          '--worker-timing',
        ]);
        final Future<String> stderrFuture = proc.stderr
            .transform(utf8.decoder)
            .join();
        final responses = StreamIterator<List<int>>(proc.stdout);
        for (final (int id, int dep) in [(1, 4), (2, 4), (3, 5)]) {
          proc.stdin.add(_requestFrameForTest(args, id, inputs: digests(dep)));
          await proc.stdin.flush();
          final (
            int code,
            String output,
            int requestId,
          ) = await _readResponseForTest(responses)
              .timeout(const Duration(minutes: 2));
          expect((code, output, requestId), (0, '', id));
        }
        await proc.stdin.close();
        expect(await proc.exitCode, 0);
        expect(File('${_tmp.path}/out.dill').readAsStringSync(), 'entrydep');
        final List<String> lines = const LineSplitter().convert(
          await stderrFuture,
        );
        final phases =
            'kernel_link: timing ${RegExp.escape(args.first)} '
            r'total=\d+ms index=\d+ms walk=\d+ms read=\d+ms write=\d+ms '
            'kernels=2';
        expect(lines, [
          matches(
            RegExp(
              '^$phases hits=0 reads=4 stale=0 evicted=0 uncacheable=0 '
              'cache=0MB exit=0 '
              r'reason=cold-start: the first request of this worker$',
            ),
          ),
          matches(
            RegExp(
              '^$phases hits=4 reads=0 stale=0 evicted=0 uncacheable=0 '
              r'cache=0MB exit=0$',
            ),
          ),
          matches(
            RegExp(
              '^$phases hits=3 reads=1 stale=1 evicted=0 uncacheable=0 '
              'cache=0MB exit=0 '
              r'reason=changed: 1 cached inputs had new contents$',
            ),
          ),
        ]);
      },
    );

    /// Links [args] [times] times in one worker started with [flags], each
    /// request with the digests [digests] gives for [dep], and returns the
    /// worker's timing lines.
    Future<List<String>> linkInWorker(
      List<String> args, {
      List<String> flags = const [],
      int times = 2,
      int dep = 4,
    }) async {
      final Process proc = await Process.start(_dartBin, [
        _toolDillPath,
        '--persistent_worker',
        '--worker-timing',
        ...flags,
      ]);
      final Future<String> stderrFuture = proc.stderr
          .transform(utf8.decoder)
          .join();
      final responses = StreamIterator<List<int>>(proc.stdout);
      for (var id = 1; id <= times; id++) {
        proc.stdin.add(_requestFrameForTest(args, id, inputs: digests(dep)));
        await proc.stdin.flush();
        final (
          int code,
          String output,
          int requestId,
        ) = await _readResponseForTest(responses)
            .timeout(const Duration(minutes: 2));
        expect((code, output, requestId), (0, '', id));
      }
      await proc.stdin.close();
      expect(await proc.exitCode, 0);
      return const LineSplitter().convert(await stderrFuture);
    }

    test(
      'keeps a kernel of an app-sized link, which a 128 MB budget did not',
      skip: skip,
      () async {
        final List<String> args = writeModules();
        // A kernel over the old 16 MB single-kernel limit (a sixteenth of the
        // old 128 MB budget would not hold the kernels of a 60k-file app).
        final big = Uint8List(20 << 20);
        File('${_tmp.path}/dep/0.dill').writeAsBytesSync(big);
        final List<String> lines = await linkInWorker(args);
        expect(lines, [
          matches(RegExp(' hits=0 reads=4 stale=0 evicted=0 uncacheable=0 ')),
          matches(RegExp(' hits=4 reads=0 stale=0 evicted=0 uncacheable=0 ')),
        ]);
        expect(
          File('${_tmp.path}/out.dill').lengthSync(),
          'entry'.length + big.length,
        );
      },
    );

    test(
      'keeps no more than --max-cache-mb, the last one given',
      skip: skip,
      () async {
        final List<String> args = writeModules();
        File('${_tmp.path}/dep/0.dill').writeAsBytesSync(Uint8List(2 << 20));
        final List<String> lines = await linkInWorker(
          args,
          flags: ['--max-cache-mb=64', '--max-cache-mb=1'],
        );
        expect(lines, [
          matches(RegExp(' hits=0 reads=4 stale=0 evicted=0 uncacheable=1 ')),
          matches(
            RegExp(
              ' hits=3 reads=1 stale=0 evicted=0 uncacheable=1 .* '
              r'reason=uncacheable: 1 inputs over the size limits$',
            ),
          ),
        ]);
        final List<String> none = await linkInWorker(
          args,
          flags: ['--max-cache-mb=0'],
        );
        expect(none.last, matches(RegExp(' hits=0 reads=4 .* uncacheable=4 ')));
        expect(
          File('${_tmp.path}/out.dill').lengthSync(),
          'entry'.length + (2 << 20),
        );
      },
    );

    test('writes nothing when it is off', skip: skip, () async {
      final List<String> args = writeModules();
      final Process proc = await Process.start(_dartBin, [
        _toolDillPath,
        '--persistent_worker',
      ]);
      final Future<String> stderrFuture = proc.stderr
          .transform(utf8.decoder)
          .join();
      proc.stdin.add(_requestFrameForTest(args, 1, inputs: digests(4)));
      await proc.stdin.flush();
      final (int code, _, _) = await _readResponseForTest(
        StreamIterator<List<int>>(proc.stdout),
      ).timeout(const Duration(minutes: 2));
      expect(code, 0);
      await proc.stdin.close();
      expect(await proc.exitCode, 0);
      expect(await stderrFuture, isEmpty);
    });

    test(
      'is on by itself with $_timingEnv=1, and off without it',
      skip: skip,
      () async {
        final List<String> args = writeModules();
        final ProcessResult on = await Process.run(
          _dartBin,
          [_toolDillPath, ...args],
          environment: {_timingEnv: '1'},
        );
        expect(on.exitCode, 0, reason: '${on.stderr}');
        expect(
          on.stderr,
          matches(
            RegExp(
              r'^kernel_link: timing \S+ total=\d+ms .* exit=0 '
              r'reason=cold-start: the first request of this worker\n$',
            ),
          ),
        );
        final ProcessResult off = await Process.run(
          _dartBin,
          [_toolDillPath, ...args],
          environment: {_timingEnv: ''},
        );
        expect(off.exitCode, 0, reason: '${off.stderr}');
        expect(off.stderr, isEmpty);
      },
    );
  });
}

const _timingEnv = 'RULES_DART_WORKER_TIMING';

void _writeVarintForTest(BytesBuilder out, int value) {
  var rest = value;
  while (rest >= 0x80) {
    out.addByte((rest & 0x7f) | 0x80);
    rest >>= 7;
  }
  out.addByte(rest);
}

/// One framed `WorkRequest` carrying [arguments] and the digest of each of
/// [inputs] as request [requestId].
Uint8List _requestFrameForTest(
  List<String> arguments,
  int requestId, {
  Map<String, Uint8List> inputs = const {},
}) {
  final message = BytesBuilder();
  for (final argument in arguments) {
    message.addByte(0x0a);
    final Uint8List bytes = utf8.encode(argument);
    _writeVarintForTest(message, bytes.length);
    message.add(bytes);
  }
  for (final MapEntry<String, Uint8List> input in inputs.entries) {
    final entry = BytesBuilder()..addByte(0x0a);
    final Uint8List path = utf8.encode(input.key);
    _writeVarintForTest(entry, path.length);
    entry
      ..add(path)
      ..addByte(0x12);
    _writeVarintForTest(entry, input.value.length);
    entry.add(input.value);
    final Uint8List bytes = entry.toBytes();
    message.addByte(0x12);
    _writeVarintForTest(message, bytes.length);
    message.add(bytes);
  }
  message.addByte(0x18);
  _writeVarintForTest(message, requestId);
  final frame = BytesBuilder();
  final Uint8List payload = message.toBytes();
  _writeVarintForTest(frame, payload.length);
  frame.add(payload);
  return frame.toBytes();
}

/// Reads one framed `WorkResponse` from [it] as (exit code, output, request
/// id). Bytes after the response are dropped, so [it] serves one worker that
/// answers one request at a time.
Future<(int, String, int)> _readResponseForTest(
  StreamIterator<List<int>> it,
) async {
  final buf = <int>[];
  var pos = 0;
  Future<int> byte() async {
    while (pos >= buf.length) {
      if (!await it.moveNext()) {
        throw StateError('worker stdout ended mid-response');
      }
      buf.addAll(it.current);
    }
    return buf[pos++];
  }

  Future<int> varint() async {
    var result = 0;
    var shift = 0;
    while (true) {
      final int b = await byte();
      result |= (b & 0x7f) << shift;
      if (b < 0x80) return result;
      shift += 7;
    }
  }

  Future<Uint8List> bytes(int n) async {
    final out = <int>[];
    while (out.length < n) {
      out.add(await byte());
    }
    return Uint8List.fromList(out);
  }

  final Uint8List payload = await bytes(await varint());
  var exitCode = 0;
  var output = '';
  var requestId = 0;
  var p = 0;
  int v() {
    var r = 0;
    var s = 0;
    while (true) {
      final int b = payload[p++];
      r |= (b & 0x7f) << s;
      if (b < 0x80) return r;
      s += 7;
    }
  }

  while (p < payload.length) {
    switch (v()) {
      case 0x08:
        exitCode = v();
      case 0x12:
        final int n = v();
        output = utf8.decode(payload.sublist(p, p + n));
        p += n;
      case 0x18:
        requestId = v();
      default:
        throw StateError('unexpected WorkResponse field');
    }
  }
  return (exitCode, output, requestId);
}
