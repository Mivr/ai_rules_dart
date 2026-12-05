import 'dart:io';

import 'package:perf/src/flow.dart';
import 'package:perf/src/flows/analysis.dart';
import 'package:perf/src/host.dart';
import 'package:test/test.dart';

/// A fake Bazel whose `aquery` prints [a10] actions for //src10 and [a20]
/// for //src20, all of one mnemonic.
Ctx _ctx(String scratch, {required int a10, required int a20}) {
  String doc(int n) =>
      '{"actions": [${List.filled(n, '{"mnemonic": "DartKernel"}').join(',')}]}';
  return Ctx(
    repo: '/repo',
    scratch: scratch,
    bazel: [
      'sh',
      '-c',
      'case "\$*" in *20*) echo \'${doc(a20)}\';; '
          '*10*) echo \'${doc(a10)}\';; esac',
      'bazel',
    ],
    arms: const [],
    stockEnv: const {},
    runs: 1,
    noisyLoad: 8,
    host: Host(procRoot: scratch),
  );
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('persource'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('equal counts give 0 per source file, the expected result', () async {
    final c = _ctx(dir.path, a10: 3, a20: 3);
    final f = PerSourceFlow(test: false);
    await f.setUp(c);
    final m = await f.measure(c, 0);
    expect(m.value, 0);
    expect(m.extra, {'actions_10': 3, 'actions_20': 3});
  });

  test('a growing count is reported per extra source file', () async {
    final c = _ctx(dir.path, a10: 3, a20: 13);
    final f = PerSourceFlow(test: false);
    await f.setUp(c);
    expect((await f.measure(c, 0)).value, 1);
  });

  test('a probe that sees no actions fails instead of reporting 0', () async {
    final c = _ctx(dir.path, a10: 0, a20: 0);
    final f = PerSourceFlow(test: true);
    await f.setUp(c);
    expect(
      f.measure(c, 0),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('returned no actions'),
        ),
      ),
    );
  });
}
