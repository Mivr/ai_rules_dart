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
    _row(id, [median - 0.01, median, median + 0.01], noisy: noisy),
  ],
  outcomes: out == null ? const {} : {id: out},
);

// Recorded-shaped medians of a 60 s flow with about 2% spread.
const _spread = [60.0, 61.1, 59.4, 60.6, 59.8, 60.3, 61.0, 59.7];

List<Night> _history([String id = 'f']) => [
  for (var i = 0; i < _spread.length; i++)
    _night(i + 1, id, _spread[i], out: Outcome.pass),
];

// A 1.2 s edit flow with about 3% spread.
const _small = [1.2, 1.23, 1.18, 1.21, 1.19, 1.22, 1.2, 1.24];

List<Night> _smallHistory() => [
  for (var i = 0; i < _small.length; i++)
    _night(i + 1, 's', _small[i], out: Outcome.pass),
];

FlowVerdict _one(
  Night tonight,
  List<Night> h, {
  Map<String, double> pinned = const {},
  Map<String, String> accepted = const {},
}) => judge(tonight, h, pinned: pinned, accepted: accepted).single;

/// [h] plus a night 9 on which the flow was suspect, so a red night is
/// confirmed (red on 2 of the last 3).
List<Night> _confirmed(List<Night> h, String id) => [
  ...h,
  _night(19, id, 80, out: Outcome.suspect),
];

void main() {
  test('a night inside the noise passes', () {
    final v = _one(_night(20, 'f', 61.5), _history());
    expect(v.outcome, Outcome.pass);
    expect(v.nights, 8);
  });

  test('red once is suspect, never red', () {
    final v = _one(_night(20, 'f', 70), _history());
    expect(v.outcome, Outcome.suspect);
    expect(v.red, isFalse);
    expect(v.reasons.first, contains('1 of the last 3'));
    expect(v.reasons.last, contains('slower'));
    expect(v.delta, closeTo(0.166, 0.01));
  });

  test('red again within two nights is confirmed', () {
    final v = _one(_night(20, 'f', 70), _confirmed(_history(), 'f'));
    expect(v.red, isTrue);
  });

  test('red two nights ago still confirms; three nights ago does not', () {
    final two = [
      ..._history(),
      _night(18, 'f', 80, out: Outcome.fail),
      _night(19, 'f', 60, out: Outcome.pass),
    ];
    expect(_one(_night(20, 'f', 70), two).red, isTrue);
    final three = [
      ..._history(),
      _night(17, 'f', 80, out: Outcome.fail),
      _night(18, 'f', 60, out: Outcome.pass),
      _night(19, 'f', 60, out: Outcome.pass),
    ];
    expect(_one(_night(20, 'f', 70), three).outcome, Outcome.suspect);
    // Only calendar nights count: a red night 10 days ago is no confirmation
    // even when it is one of the two newest nights in the history.
    final old = [..._history(), _night(10, 'f', 80, out: Outcome.fail)];
    expect(_one(_night(20, 'f', 70), old).outcome, Outcome.suspect);
  });

  test('a 1.2 s edit flow is gated: 0.3 s and 10% over fails', () {
    final h = _confirmed(_smallHistory(), 's');
    final slow = _one(_night(20, 's', 1.6), h);
    expect(slow.red, isTrue);
    expect(slow.floor, closeTo(0.3, 0.05));
    // 12% slower but only 0.14 s: under the floor, passes.
    expect(_one(_night(20, 's', 1.36), h).outcome, Outcome.pass);
    // 0.25 s slower is 20% but still under the 0.3 s floor.
    expect(_one(_night(20, 's', 1.46), h).outcome, Outcome.pass);
  });

  test('the floor grows with the flow: 5% of a 60 s baseline is 3 s', () {
    final v = _one(_night(20, 'f', 66), _history());
    // 10% over is 66.5 s; 66 s is under it.
    expect(v.outcome, Outcome.pass);
    expect(v.floor, closeTo(3.0, 0.2));
  });

  test('fewer than minNights is collecting, never red', () {
    final v = _one(_night(20, 'f', 500), _history().take(3).toList());
    expect(v.outcome, Outcome.collecting);
    expect(v.reasons.single, contains('3 of 5'));
  });

  test('a noisy night is unusable; a noisy history night is skipped', () {
    expect(
      _one(_night(20, 'f', 500, noisy: true), _history()).outcome,
      Outcome.unusable,
    );
    final h = [..._history(), _night(9, 'f', 300, noisy: true)];
    expect(_one(_night(20, 'f', 61), h).nights, 8);
  });

  test('a red or suspect night never becomes the baseline', () {
    final h = [
      ..._history(),
      _night(18, 'f', 80, out: Outcome.fail),
      _night(19, 'f', 80, out: Outcome.suspect),
    ];
    final v = _one(_night(20, 'f', 80), h);
    expect(v.red, isTrue);
    expect(v.baseline, closeTo(60.45, 0.5));
  });

  test('only the last window nights count', () {
    final h = [
      for (var i = 1; i <= 20; i++)
        _night(i, 'f', i <= 6 ? 30 : 60, out: Outcome.pass),
    ];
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
      for (var i = 0; i < 8; i++)
        _night(i + 1, 'f', i.isEven ? 50 : 70, out: Outcome.pass),
    ];
    final v = _one(_night(20, 'f', 74), wild);
    expect(v.margin! > 0.10, isTrue);
    expect(v.outcome, Outcome.pass);
  });

  test('the pinned budget (15%) catches a creep the baseline follows', () {
    final h = [
      for (var i = 1; i <= 8; i++) _night(i, 'f', 78, out: Outcome.pass),
      _night(19, 'f', 78.2, out: Outcome.suspect),
    ];
    final v = _one(_night(20, 'f', 78.5), h, pinned: {'f': 60});
    expect(v.red, isTrue);
    expect(v.reasons.last, contains('over the budget'));
    // 12% over the pin is inside the budget.
    expect(
      _one(_night(21, 'f', 78.5), h, pinned: {'f': 70}).outcome,
      Outcome.pass,
    );
  });

  test('an accepted slowdown clears: the baseline restarts at the date', () {
    // Nights 1-8 at 60 s, then the owners accepted 70 s from night 10.
    final h = [
      ..._history(),
      _night(9, 'f', 70, out: Outcome.suspect),
      _night(10, 'f', 70, out: Outcome.fail),
      _night(11, 'f', 70, out: Outcome.fail),
    ];
    final base = _one(_night(12, 'f', 70), h);
    expect(base.red, isTrue, reason: 'without the acceptance it stays red');
    const accepted = {'f': '2026-12-10'};
    // On the accepted night and after, nothing earlier is compared with.
    final first = _one(_night(12, 'f', 70), h, accepted: accepted);
    expect(first.outcome, Outcome.collecting);
    expect(first.red, isFalse);
    expect(first.nights, 0);
    // The nights since the date count (night 10 and 11 were red, so they
    // do not; from the accepted date the passing nights do).
    final later = [
      ...h,
      for (var d = 12; d < 18; d++)
        _night(d, 'f', 70 + (d.isEven ? 0.2 : -0.2), out: Outcome.pass),
    ];
    final v = _one(_night(20, 'f', 70.3), later, accepted: accepted);
    expect(v.outcome, Outcome.pass);
    expect(v.baseline, closeTo(70, 0.3));
    expect(v.nights, 6);
  });

  test('a new action mnemonic is red once confirmed', () {
    final h = [
      for (var i = 1; i <= 6; i++)
        Night(
          date: '2026-12-0$i',
          sha: 's$i',
          rows: [
            _row('f', [60, 60, 60], m: {'DartKernel': 2}),
          ],
          outcomes: {'f': Outcome.pass},
        ),
      Night(
        date: '2026-12-19',
        sha: 's19',
        rows: [
          _row('f', [60, 60, 60], m: {'DartKernel': 2, 'DartAot': 1}),
        ],
        outcomes: {'f': Outcome.suspect},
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
    expect(v.red, isTrue);
    expect(v.reasons.last, 'new action mnemonics: DartAot');
  });

  test('a flow that did not run is unusable', () {
    final t = Night(
      date: 'd',
      sha: 'x',
      rows: [_row('f', [], status: 'failed')],
    );
    expect(_one(t, _history()).outcome, Outcome.unusable);
  });

  test('last pass is per flow and accurate about what it is', () {
    final h = [
      ..._history(),
      _night(18, 'f', 80, out: Outcome.suspect),
      _night(19, 'f', 80, out: Outcome.fail),
    ];
    final v = _one(_night(20, 'f', 80), h);
    expect(v.red, isTrue);
    expect(v.lastPass, 'sha8');
    expect(lastAllPassSha(h), 'sha8');
    expect(lastAllPassSha(_confirmed([], 'f')), isNull);
  });

  test('summary: red first, suspect counted, no issue wording for suspect', () {
    final h = [..._history('a'), ..._confirmed(_history('f'), 'f')];
    final tonight = Night(
      date: '2026-12-20',
      sha: 'abc',
      rows: [
        _row('a', [60, 60, 60]),
        _row('f', [70, 70, 70]),
        _row('s', [9, 9, 9]),
      ],
    );
    final vs = judge(tonight, h);
    final md = summaryTable(vs, sha: 'abc', allPass: lastAllPassSha(h));
    expect(md, contains('RED, 1 flow'));
    expect(md.indexOf('| f |'), lessThan(md.indexOf('| a |')));
    final j = verdictJson(vs, sha: 'abc', allPass: 'sha8');
    expect(j, contains('"last_pass"'));
    expect(j, contains('"all_pass": "sha8"'));
  });

  test('the summary says when no reference is pinned', () {
    final vs = judge(
      Night(
        date: '2026-12-20',
        sha: 'x',
        rows: [
          _row('f', [60, 60, 60]),
        ],
      ),
      _history(),
    );
    expect(
      summaryTable(vs, sha: 'x', creepChecked: false),
      contains('No pinned references: creep not checked'),
    );
    expect(summaryTable(vs, sha: 'x'), isNot(contains('creep not checked')));
  });

  group('calibration from repeated runs', () {
    List<Row> repeats(String id, List<double> medians) => [
      for (final m in medians) _row(id, [m - 0.01, m, m + 0.01]),
    ];

    test('a steady flow gets the minimum margin and no false reds', () {
      final c = calibrate(
        repeats('a', [
          60,
          60.4,
          59.7,
          60.2,
          59.9,
          60.1,
          60.3,
          59.8,
          60.0,
          60.2,
        ]),
      ).single;
      expect(c.repeats, 10);
      expect(c.margin, closeTo(0.10, 1e-9));
      expect(c.floor, closeTo(3.0, 0.3));
      expect(c.falseReds, 0);
    });

    test('a two-level flow cannot be gated: its repeats fail each other', () {
      // 50 and 70 alternating (a flow that lands in one of two states): any
      // threshold that passes the high level lets a real 20% slowdown pass.
      final c = calibrate(
        repeats('bi', [50, 70, 50, 70, 50, 70, 50, 70, 50, 70]),
      ).single;
      expect(c.falseReds, greaterThan(0));
    });

    test(
      'a noisy flow gets a wider margin that its own repeats still pass',
      () {
        final c = calibrate(
          repeats('b', [55, 62, 58, 66, 60, 64, 57, 63, 59, 65]),
        ).single;
        expect(c.margin, greaterThan(0.10));
        expect(c.falseReds, 0);
      },
    );

    test('a flow with one wild repeat is reported with a false red', () {
      final c = calibrate(
        repeats('c', [60, 60.1, 59.9, 60.2, 59.8, 60.0, 60.1, 59.9, 60.0, 95]),
      ).single;
      expect(c.falseReds, greaterThan(0));
      expect(calibrationTable([c]), contains('would fail the gate (c)'));
    });

    test('a flow that lost more than half of its rows is flagged', () {
      final rows = [
        ...repeats('f', [1, 1.01, 0.99, 1, 1, 1.02, 0.98, 1]),
        for (var i = 0; i < 9; i++) _row('f', [9, 9, 9], noisy: true),
      ];
      final c = calibrate(rows).single;
      expect(c.dropped, 9);
      expect(c.tooManyDropped, isTrue);
      expect(calibrationTable([c]), contains('lost more than half'));
    });

    test('a flow with too few repeats is left out; noisy rows are skipped', () {
      expect(calibrate(repeats('d', [1, 1, 1])), isEmpty);
      final rows = [
        ...repeats('e', [1, 1.01, 0.99, 1, 1, 1.02, 0.98, 1]),
        _row('e', [9, 9, 9], noisy: true),
      ];
      final c = calibrate(rows).single;
      expect(c.repeats, 8);
      expect(c.dropped, 1);
      expect(c.tooManyDropped, isFalse);
      expect(calibrationTable([c]), contains('| e | 8 | 1 |'));
    });
  });

  group('perf CPU pollution', () {
    Map<String, Object?> sample(double foreign, {bool job = true, int t = 0}) =>
        {
          't': t,
          'job_container': job,
          'foreign_cores': foreign,
          'util_pct': 50.0,
        };

    test('a quiet night is not polluted', () {
      final r = pollution([for (var i = 0; i < 100; i++) sample(0.1)]);
      expect((r.reason, r.note), (null, null));
    });

    test('foreign load in 20% of the job samples pollutes the night', () {
      final r = pollution([
        for (var i = 0; i < 80; i++) sample(0.1),
        for (var i = 0; i < 20; i++) sample(3.0),
      ]);
      expect(r.reason, contains('20 of 100 samples'));
    });

    test('two nights in one file: only the samples since the start count', () {
      final both = [
        for (var i = 0; i < 100; i++) sample(3.0, t: 1000 + i),
        for (var i = 0; i < 100; i++) sample(0.1, t: 5000 + i),
      ];
      expect(pollution(both).reason, contains('100 of 200 samples'));
      expect(pollution(both, since: 5000).reason, isNull);
      final other = [
        for (var i = 0; i < 100; i++) sample(0.1, t: 1000 + i),
        for (var i = 0; i < 100; i++) sample(3.0, t: 5000 + i),
      ];
      expect(pollution(other).reason, contains('100 of 200'));
      expect(pollution(other, since: 5000).reason, contains('100 of 100'));
    });

    test('unusable nights in a row count from tonight back', () {
      Night n(int d, Outcome o) => Night(
        date: '2026-12-0$d',
        sha: 's',
        rows: const [],
        outcomes: {'f': o},
      );
      final hist = [
        n(1, Outcome.pass),
        n(2, Outcome.unusable),
        n(3, Outcome.unusable),
      ];
      expect(unusableStreak({'f': Outcome.unusable}, hist), 3);
      expect(unusableStreak({'f': Outcome.pass}, hist), 0);
      expect(unusableStreak({'f': Outcome.unusable}, [n(4, Outcome.pass)]), 1);
    });

    test('a short blip under the fraction does not', () {
      final r = pollution([
        for (var i = 0; i < 90; i++) sample(0.1),
        for (var i = 0; i < 10; i++) sample(3.0),
      ]);
      expect(r.reason, isNull);
    });

    test('samples without the job (setup, teardown) are ignored', () {
      final r = pollution([
        for (var i = 0; i < 50; i++) sample(9.0, job: false),
        for (var i = 0; i < 50; i++) sample(0.0),
      ]);
      expect(r.reason, isNull);
    });

    test('samples but none during the job is an error', () {
      expect(
        () => pollution([sample(9.0, job: false)]),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('cannot find the job container'),
          ),
        ),
      );
    });

    test('samples all older than the night are an error too', () {
      expect(
        () => pollution([sample(0.1, t: 10)], since: 100),
        throwsStateError,
      );
    });

    test('an empty samples file is an error', () {
      expect(() => pollution([]), throwsStateError);
    });

    test('a polluted night makes every flow unusable, never red', () {
      final vs = judge(
        Night(
          date: '2026-12-20',
          sha: 'x',
          rows: [
            _row('f', [90, 90, 90]),
          ],
        ),
        _confirmed(_history(), 'f'),
        polluted: 'other processes used more than 0.5 cores',
      );
      expect(vs.single.outcome, Outcome.unusable);
      expect(vs.single.red, isFalse);
      expect(vs.single.reasons.single, contains('not quiet'));
    });
  });

  test('a night round-trips through json', () {
    final n = recorded(_night(3, 'f', 60), [
      const FlowVerdict('f', Outcome.suspect, []),
    ]);
    final back = Night.fromJson(n.toJson());
    expect(back.outcomes['f'], Outcome.suspect);
    expect(back.row('f')!.median, 60);
  });
}
