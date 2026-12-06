import 'package:perf/src/gate.dart';
import 'package:perf/src/ledger.dart';
import 'package:test/test.dart';

Row _row(
  String id,
  List<double> runs, {
  bool noisy = false,
  String status = 'ok',
  Map<String, int> m = const {},
}) => Row(
  date: 'd',
  tool: 'rules_dart',
  sdk: 'x',
  corpus: 'app61k',
  flow: id,
  state: 's',
  id: id,
  unit: 's',
  runs: runs,
  notes: '',
  noisy: noisy,
  status: status,
  mnemonics: m,
);

Night _night(
  int day,
  String id,
  double median, {
  Outcome? out,
  bool noisy = false,
}) => Night(
  date: '2026-12-${day.toString().padLeft(2, '0')}',
  sha: 'sha$day',
  rows: [
    _row(id, [median - 0.2, median, median + 0.2], noisy: noisy),
  ],
  outcomes: out == null ? const {} : {id: out},
);

// Recorded-shaped medians of a 60 s flow with about 2% spread.
const _spread = [60.0, 61.1, 59.4, 60.6, 59.8, 60.3, 61.0, 59.7];

List<Night> _history([String id = 'f']) => [
  for (var i = 0; i < _spread.length; i++) _night(i + 1, id, _spread[i]),
];

FlowVerdict _one(
  Night tonight,
  List<Night> h, {
  Map<String, double> pinned = const {},
}) => judge(tonight, h, pinned: pinned).single;

void main() {
  test('a night inside the noise passes', () {
    final v = _one(_night(20, 'f', 61.5), _history());
    expect(v.outcome, Outcome.pass);
    expect(v.nights, 8);
  });

  test('a slowdown over the margin and the floor is red', () {
    final v = _one(_night(20, 'f', 70), _history());
    expect(v.red, isTrue);
    expect(v.reasons.single, contains('slower'));
    expect(v.delta, closeTo(0.166, 0.01));
  });

  test('a big percentage under the floor in seconds passes', () {
    final h = _history('s');
    // Base 1 s flow: 40% slower is 0.4 s, under the 3 s floor.
    final small = [for (var i = 1; i <= 8; i++) _night(i, 's', 1.0)];
    expect(_one(_night(20, 's', 1.4), small).outcome, Outcome.pass);
    expect(h, isNotEmpty);
  });

  test('fewer than minNights is collecting, never red', () {
    final v = _one(_night(20, 'f', 500), _history().take(3).toList());
    expect(v.outcome, Outcome.collecting);
    expect(v.reasons.single, contains('3 of 5'));
  });

  test(
    'a noisy night is unusable, not red; a noisy history night is skipped',
    () {
      expect(
        _one(_night(20, 'f', 500, noisy: true), _history()).outcome,
        Outcome.unusable,
      );
      final h = [..._history(), _night(9, 'f', 300, noisy: true)];
      expect(_one(_night(20, 'f', 61), h).nights, 8);
    },
  );

  test('a night the gate failed never becomes the baseline', () {
    final h = [..._history(), _night(9, 'f', 80, out: Outcome.fail)];
    final v = _one(_night(20, 'f', 80), h);
    expect(v.red, isTrue);
    expect(v.baseline, closeTo(60.45, 0.5));
  });

  test('only the last window nights count', () {
    final h = [for (var i = 1; i <= 20; i++) _night(i, 'f', i <= 6 ? 30 : 60)];
    final v = judge(
      _night(25, 'f', 61),
      h,
      config: const GateConfig(window: 14),
    ).single;
    expect(v.nights, 14);
    expect(v.baseline, 60);
  });

  test('a noisy history widens the threshold', () {
    final wild = [
      for (var i = 0; i < 8; i++) _night(i + 1, 'f', i.isEven ? 50 : 70),
    ];
    final v = _one(_night(20, 'f', 74), wild);
    expect(v.margin! > 0.10, isTrue);
    expect(v.outcome, Outcome.pass);
  });

  test('the pinned budget catches a slow creep the baseline follows', () {
    final h = [for (var i = 1; i <= 8; i++) _night(i, 'f', 78)];
    final v = _one(_night(20, 'f', 78.5), h, pinned: {'f': 60});
    expect(v.red, isTrue);
    expect(v.reasons.single, contains('over the budget'));
  });

  test('a new action mnemonic is red', () {
    final h = [
      for (var i = 1; i <= 6; i++)
        Night(
          date: '2026-12-0$i',
          sha: 's$i',
          rows: [
            _row('f', [60, 60, 60], m: {'DartKernel': 2}),
          ],
        ),
    ];
    final t = Night(
      date: '2026-12-20',
      sha: 'x',
      rows: [
        _row('f', [60, 60, 60], m: {'DartKernel (cached)': 2, 'DartAot': 1}),
      ],
    );
    final v = _one(t, h);
    expect(v.reasons.single, 'new action mnemonics: DartAot');
  });

  test('a flow that did not run is unusable', () {
    final t = Night(
      date: 'd',
      sha: 'x',
      rows: [_row('f', [], status: 'failed')],
    );
    expect(_one(t, _history()).outcome, Outcome.unusable);
  });

  test('summary puts red first and names the sha and the last green sha', () {
    final h = _history()..add(_night(9, 'f', 60, out: Outcome.pass));
    final tonight = Night(
      date: '2026-12-20',
      sha: 'abc',
      rows: [
        _row('a', [60, 60, 60]),
        _row('f', [70, 70, 70]),
      ],
    );
    final vs = judge(tonight, [..._history('a'), ...h]);
    final md = summaryTable(vs, sha: 'abc', since: lastGreenSha(h));
    expect(md, contains('RED, 1 flow'));
    expect(md.indexOf('| f |'), lessThan(md.indexOf('| a |')));
    expect(md, contains('since the last green night `sha9`'));
    expect(verdictJson(vs, sha: 'abc'), contains('"id": "f"'));
  });

  test('a night round-trips through json', () {
    final n = recorded(_night(3, 'f', 60), [
      const FlowVerdict('f', Outcome.pass, []),
    ]);
    final back = Night.fromJson(n.toJson());
    expect(back.outcomes['f'], Outcome.pass);
    expect(back.row('f')!.median, 60);
  });
}
