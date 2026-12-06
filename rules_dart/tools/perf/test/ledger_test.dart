import 'dart:io';

import 'package:perf/src/ledger.dart';
import 'package:test/test.dart';

void main() {
  test('a row survives the round trip through a file', () {
    final dir = Directory.systemTemp.createTempSync('ledger');
    addTearDown(() => dir.deleteSync(recursive: true));
    final row = Row(
      date: nowIso(),
      tool: 'stock',
      sdk: 'flutter-3.47.7+dart-3.13.5',
      corpus: 'counter',
      flow: 'debug_app_edit',
      state: 'edit_body',
      id: 'flutter.plain.stock',
      unit: 's',
      runs: [1.0, 3.0, 2.0, 5.0, 4.0],
      notes: 'flutter build bundle --debug',
      load1: [1.5, 2.5, 1, 1, 1],
      bazelServers: [0, 1, 0, 0, 0],
      noisy: true,
      mnemonics: {'DartKernel': 2},
      workers: {
        'killed_unknown': [0, 0],
      },
      extra: {
        'heap': [1, 2],
      },
    );
    appendRows('${dir.path}/rows.jsonl', [row, row]);
    final back = readRows('${dir.path}/rows.jsonl');
    expect(back, hasLength(2));
    final j = back.first.toJson();
    expect(j['wall_s'], 3.0);
    expect(j['range'], [1.0, 5.0]);
    expect(j['noisy'], isTrue);
    expect(j['mnemonics'], {'DartKernel': 2});
    expect(back.first.load1, [1.5, 2.5, 1, 1, 1]);
    expect(back.first.workers, {
      'killed_unknown': [0, 0],
    });
  });

  test('a count row reports a value, not wall seconds', () {
    final j = Row(
      date: '',
      tool: 'rules_dart',
      sdk: '',
      corpus: '',
      flow: '',
      state: '',
      id: 'x',
      unit: 'actions',
      runs: [2, 2],
      notes: '',
    ).toJson();
    expect(j['wall_s'], isNull);
    expect(j['value'], 2);
  });

  test('rows of the older writers read with their own fields', () {
    final r = Row.fromJson({
      'date': 'd',
      'tool': 'stock',
      'corpus': 'counter',
      'flow': 'test',
      'state': 'warm',
      'wall_s': null,
      'runs': <double>[],
      'notes': 'FAILED',
    });
    expect(r.status, 'failed');
    expect(r.id, 'stock/counter/test/warm');
  });

  test('the time carries its offset', () {
    expect(
      nowIso(),
      matches(RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d$')),
    );
  });

  test(
    'the arm of a row survives the round trip, and is absent without one',
    () {
      final dir = Directory.systemTemp.createTempSync('ledger');
      addTearDown(() => dir.deleteSync(recursive: true));
      Row row({String? arm}) => Row(
        date: nowIso(),
        tool: 'rules_dart',
        sdk: 'dart-3.13.5',
        corpus: 'c',
        flow: 'f',
        state: 's',
        id: 'dart.body.500k.rules',
        unit: 's',
        runs: [1, 2],
        notes: '',
        extra: {
          if (arm != null) 'position': [0, 1],
        },
        arm: arm,
      );
      appendRows('${dir.path}/rows.jsonl', [row(arm: 'watchfs'), row()]);
      final back = readRows('${dir.path}/rows.jsonl');
      expect(back[0].arm, 'watchfs');
      expect(back[0].toJson()['arm'], 'watchfs');
      expect(back[0].extra['position'], [0, 1]);
      expect(back[1].arm, isNull);
      expect(back[1].toJson().containsKey('arm'), isFalse);
    },
  );

  test('the profile figures survive the round trip, and an old row loads', () {
    final dir = Directory.systemTemp.createTempSync('ledger');
    addTearDown(() => dir.deleteSync(recursive: true));
    final row = Row(
      date: nowIso(),
      tool: 'rules_dart',
      sdk: 'dart-3.13.5',
      corpus: 'c',
      flow: 'f',
      state: 's',
      id: 'dart.bin_exe_link.body.rules',
      unit: 's',
      runs: [8.1, 8.2],
      notes: '',
      extra: {
        'critical_path_s': [
          {'DartKernel': 3.4, 'DartCompile': 3.9},
          {'DartKernel': 3.5, 'DartCompile': 3.8},
        ],
        'spawns': [
          {'DartKernel': 2},
          {'DartKernel': 2},
        ],
        'handle_diffs_s': [0.17, 0.18],
        'largest_action': [
          {'mnemonic': 'DartCompile', 'description': 'd', 's': 3.9},
          null,
        ],
        'linked_bytes': [7877072, 7877072],
        'peak_rss_mb': [2928.2, 3004.6],
      },
    );
    // A row written before the profile figures existed.
    File('${dir.path}/rows.jsonl').writeAsStringSync(
      '{"date":"d","tool":"rules_dart","sdk":"s","corpus":"c","flow":"f",'
      '"state":"s","id":"old.row","unit":"s","wall_s":1.5,"runs":[1.5],'
      '"noisy":true,"status":"ok","extra":{"client_wall_s":[1.5]},"notes":""}\n',
    );
    appendRows('${dir.path}/rows.jsonl', [row]);
    final back = readRows('${dir.path}/rows.jsonl');
    expect(back[0].id, 'old.row');
    expect(back[0].noisy, isTrue);
    expect(back[0].extra.containsKey('critical_path_s'), isFalse);
    expect(back[1].extra, row.extra);
    expect(back[1].toJson()['extra'], row.extra);
  });
}
