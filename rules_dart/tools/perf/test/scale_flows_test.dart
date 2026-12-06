import 'dart:io';

import 'package:perf/src/flow.dart';
import 'package:perf/src/flows/catalogue.dart';
import 'package:perf/src/flows/common.dart';
import 'package:perf/src/flows/scale.dart';
import 'package:test/test.dart';

void main() {
  final flows = {for (final f in scaleFlows()) f.id: f as BazelFlow};

  test('the scale flow ids, registered once in the catalogue', () {
    expect(flows.keys, [
      'dart.body.2m.rules',
      'dart.api.2m.rules',
      'dart.cold_body.2m.rules',
      'flutter.2m.rules',
      'flutter.cold.2m.rules',
    ]);
    final ids = [for (final f in catalogue()) f.id];
    expect(ids.toSet(), hasLength(ids.length));
    expect(ids, containsAll(flows.keys));
  });

  test('the T2 graphs are 10,000 libraries of about 200 lines', () {
    expect(dart2m.libraries, 10000);
    expect(dart2m.layers, 500);
    expect(dart2m.methods, 30);
    expect(dart2m.binary, isTrue);
    expect(flutter2m.flutter, isTrue);
    expect(flutter2m.methods, 30);
  });

  test('targets, edits and cold flags', () {
    expect(flows['dart.body.2m.rules']!.targets, ['//bin:kernel']);
    expect(flows['dart.body.2m.rules']!.edits.single.kind, EditKind.body);
    expect(flows['dart.api.2m.rules']!.edits.single.kind, EditKind.api);
    expect(flows['flutter.2m.rules']!.command, ['build', '-c', 'dbg']);
    expect(flows['flutter.2m.rules']!.targets, ['//app:app']);
    final cold = {
      for (final f in flows.values)
        if (f.coldServer) f.id,
    };
    expect(cold, {'dart.cold_body.2m.rules', 'flutter.cold.2m.rules'});
    for (final f in flows.values) {
      expect(f.warm, !f.coldServer);
    }
  });

  test('the flows run only when named: --flows=all leaves them out', () {
    for (final f in flows.values) {
      expect(f.tags, containsAll(['heavy', '2m', 'on_request']));
    }
  });

  group('planScratch', () {
    const t2 = 'tier-10000-libraries';
    test('nothing there: generate', () {
      for (final reuse in [true, false]) {
        expect(
          planScratch(reuse: reuse, stamp: null, want: t2, exists: false),
          ScratchPlan.generate,
        );
      }
    });
    test('an earlier T2 workspace: kept with the flag, else wiped', () {
      expect(
        planScratch(reuse: true, stamp: t2, want: t2, exists: true),
        ScratchPlan.reuse,
      );
      expect(
        planScratch(reuse: false, stamp: t2, want: t2, exists: true),
        ScratchPlan.wipe,
      );
    });
    test('a scratch of another tier is refused, naming both', () {
      expect(
        () => planScratch(
          reuse: true,
          stamp: 'tier-2000-libraries',
          want: t2,
          exists: true,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('tier-2000-libraries'), contains(t2)),
          ),
        ),
      );
    });
    test('without the flag another tier is not a refusal', () {
      expect(
        planScratch(
          reuse: false,
          stamp: 'tier-2000-libraries',
          want: t2,
          exists: false,
        ),
        ScratchPlan.generate,
      );
    });
  });

  test('a cold-server run shuts the server down before the edit', () async {
    final dir = Directory.systemTemp.createTempSync('scale_flow');
    addTearDown(() => dir.deleteSync(recursive: true));
    final src = File('${dir.path}/ws/x.dart')
      ..createSync(recursive: true)
      ..writeAsStringSync('int f(int x) {\n  return x;\n}\n');
    final log = File('${dir.path}/calls.log');
    final fake = File('${dir.path}/bazel.sh')
      ..writeAsStringSync(
        '#!/bin/sh\n'
        'echo "\$1 edited=\$(grep -c benchEdit ${src.path})" >> ${log.path}\n'
        'echo "INFO: Elapsed time: 1.5s" >&2\n',
      );
    final c = Ctx(
      repo: dir.path,
      scratch: dir.path,
      bazel: ['sh', fake.path],
      stockEnv: const {},
      runs: 1,
      noisyLoad: 1000,
      profile: false,
    );
    final f = BazelFlow(
      id: 'fake.cold.rules',
      tool: 'rules_dart',
      corpus: 'c',
      flow: 'cold_server_edit',
      state: 'edit_body',
      tags: const {},
      workspace: (_) async => '${dir.path}/ws',
      command: const ['build'],
      targets: const ['//x'],
      edits: const [EditSpec('x.dart', EditKind.body, anchor: 'int f(')],
      warmUp: false,
      coldServer: true,
    );
    await f.setUp(c);
    await f.prepare(c, 0);
    final m = await f.measure(c, 0);
    await f.tearDown(c);
    expect(log.readAsLinesSync(), ['shutdown edited=0', 'build edited=1']);
    expect(m.value, 1.5);
    expect(src.readAsStringSync(), contains('return x'));
    expect(src.readAsStringSync(), isNot(contains('benchEdit')));
  }, skip: Platform.isWindows ? 'the fake Bazel is a POSIX sh script' : null);
}
