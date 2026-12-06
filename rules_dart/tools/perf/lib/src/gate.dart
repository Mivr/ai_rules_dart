/// The nightly regression gate of the 61k-file tier: tonight's rows of each
/// flow against a baseline made of the last nights on main, not a fixed file.
///
/// The design is `rules_dart/ai-docs/performance/perf-gate-61k.md`. Every
/// number here is a parameter of [GateConfig]; the defaults are provisional
/// until the repeated runs of the reference baseline say what the noise is.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'ledger.dart';
import 'stats.dart';

/// What the gate decided about one flow.
enum Outcome {
  /// Within the threshold.
  pass,

  /// Red tonight and on at least one of the two nights before (2 of the last
  /// 3 nights): slower than the baseline by more than the margin and the
  /// floor, over the pinned budget, or an action of a new kind ran.
  fail,

  /// Red tonight, but not on either of the two nights before: one night is
  /// not enough to open an issue. Reported, never fails the run, and never a
  /// baseline.
  suspect,

  /// Fewer usable nights than [GateConfig.minNights]: nothing to compare yet.
  collecting,

  /// Tonight's run was taken above the load threshold or did not produce a
  /// number: reported, never red.
  unusable,
}

/// The knobs of the gate.
final class GateConfig {
  /// Defaults: the last 14 usable nights, at least 5 of them, fail at more
  /// than 10% (or three robust sigmas of the nights' own spread, whichever is
  /// larger) and more than max(0.3 s, 5% of the baseline, three sigmas).
  /// The floor scales with the flow, so a 1.2 s edit flow can fail (it needs
  /// to be 0.3 s and 10% slower) while a 60 s flow needs 3 s.
  const GateConfig({
    this.window = 14,
    this.minNights = 5,
    this.minMargin = 0.10,
    this.sigmas = 3.0,
    this.minFloorSeconds = 0.3,
    this.floorFraction = 0.05,
    this.budget = 0.15,
  });

  /// How many usable nights make the baseline.
  final int window;

  /// The fewest usable nights a flow needs before it can fail.
  final int minNights;

  /// The smallest allowed slowdown, as a fraction of the baseline.
  final double minMargin;

  /// How many robust sigmas of the nights' spread the margin and the floor
  /// are at least.
  final double sigmas;

  /// The smallest slowdown in seconds that can fail a flow.
  final double minFloorSeconds;

  /// The smallest slowdown that can fail a flow, as a fraction of its
  /// baseline (the floor is the larger of this and [minFloorSeconds]).
  final double floorFraction;

  /// The allowed slowdown over the pinned reference, as a fraction. It stops
  /// a slow creep that a baseline moving with the nights never sees.
  final double budget;
}

/// One night's measurement of the flows, as the gate stores it.
final class Night {
  /// A night of [rows] measured on commit [sha] at [date]; [outcomes] is what
  /// the gate decided that night (empty for the night being judged).
  Night({
    required this.date,
    required this.sha,
    required this.rows,
    this.outcomes = const {},
  });

  /// Reads a night written by [toJson].
  factory Night.fromJson(Map<String, Object?> j) => Night(
    date: j['date'] as String,
    sha: j['sha'] as String,
    rows: [
      for (final r in (j['rows'] as List? ?? const []))
        Row.fromJson((r as Map).cast<String, Object?>()),
    ],
    outcomes: {
      for (final e in ((j['outcomes'] as Map?) ?? const {}).entries)
        e.key as String: Outcome.values.byName(e.value as String),
    },
  );

  /// ISO-8601 date of the night.
  final String date;

  /// The commit of main that was measured.
  final String sha;

  /// The rows, one per flow id.
  final List<Row> rows;

  /// The outcome per flow id the gate recorded that night.
  final Map<String, Outcome> outcomes;

  /// The JSON the trend artifact keeps.
  Map<String, Object?> toJson() => {
    'date': date,
    'sha': sha,
    'rows': [for (final r in rows) r.toJson()],
    'outcomes': {for (final e in outcomes.entries) e.key: e.value.name},
  };

  /// The row of [id], or null.
  Row? row(String id) {
    for (final r in rows) {
      if (r.id == id) return r;
    }
    return null;
  }
}

/// The verdict on one flow.
final class FlowVerdict {
  /// A verdict of [outcome] on [id].
  const FlowVerdict(
    this.id,
    this.outcome,
    this.reasons, {
    this.now,
    this.baseline,
    this.margin,
    this.floor,
    this.nights = 0,
    this.lastPass,
  });

  /// The flow.
  final String id;

  /// The decision.
  final Outcome outcome;

  /// Why, one line each (empty for a pass).
  final List<String> reasons;

  /// Tonight's median in seconds.
  final double? now;

  /// The baseline median in seconds.
  final double? baseline;

  /// The fraction a slowdown had to exceed.
  final double? margin;

  /// The seconds a slowdown had to exceed.
  final double? floor;

  /// How many nights made the baseline.
  final int nights;

  /// The commit of the newest night on which THIS flow passed, or null. The
  /// nights after it had the flow red, noisy, collecting or missing, so it is
  /// where a regression can have come in, not a proven good commit for the
  /// nights between.
  final String? lastPass;

  /// Whether the flow is red (confirmed: 2 of the last 3 nights).
  bool get red => outcome == Outcome.fail;

  /// Whether the flow is red tonight but not yet confirmed.
  bool get suspect => outcome == Outcome.suspect;

  /// This verdict with another outcome and extra [before] reasons first.
  FlowVerdict as(Outcome o, {List<String> before = const [], String? pass}) =>
      FlowVerdict(
        id,
        o,
        [...before, ...reasons],
        now: now,
        baseline: baseline,
        margin: margin,
        floor: floor,
        nights: nights,
        lastPass: pass ?? lastPass,
      );

  /// The change against the baseline as a fraction, or null.
  double? get delta => (now == null || baseline == null || baseline == 0)
      ? null
      : now! / baseline! - 1;
}

/// Median absolute deviation of [values], scaled to a standard deviation.
double robustSigma(List<double> values) {
  final m = medianOf(values);
  return 1.4826 * medianOf([for (final v in values) (v - m).abs()]);
}

String _kind(String mnemonic) => mnemonic.endsWith(' (cached)')
    ? mnemonic.substring(0, mnemonic.length - ' (cached)'.length)
    : mnemonic;

/// The nights of [history] a flow's baseline may use, newest last: the row is
/// ok and quiet and the gate did not fail it that night, so a regression
/// never becomes the baseline it is judged by.
List<Row> usableRows(String id, List<Night> history, {String? since}) {
  final sorted = [...history]..sort((a, b) => a.date.compareTo(b.date));
  final out = <Row>[];
  for (final n in sorted) {
    if (since != null && n.date.compareTo(since) < 0) continue;
    final r = n.row(id);
    final o = n.outcomes[id];
    if (r == null || o == Outcome.fail || o == Outcome.suspect) continue;
    if (r.status == 'ok' && !r.noisy && r.runs.isNotEmpty && r.unit == 's') {
      out.add(r);
    }
  }
  return out;
}

/// The commit of the newest night in [history] (at or after [since]) on which
/// flow [id] had the outcome [Outcome.pass], or null.
String? lastPassSha(String id, List<Night> history, {String? since}) {
  final sorted = [...history]..sort((a, b) => b.date.compareTo(a.date));
  for (final n in sorted) {
    if (since != null && n.date.compareTo(since) < 0) continue;
    if (n.outcomes[id] == Outcome.pass) return n.sha;
  }
  return null;
}

/// Whether flow [id] was red (fail or suspect) on either of the two calendar
/// nights before [tonight] (an ISO date or date-time), at or after [since]:
/// 2 of the last 3 nights. A red night older than that does not confirm.
bool _redRecently(
  String id,
  List<Night> history,
  String? since,
  String tonight,
) {
  final day = DateTime.parse(tonight.substring(0, 10));
  final from = day.subtract(const Duration(days: 2));
  for (final n in history) {
    if (since != null && n.date.compareTo(since) < 0) continue;
    final d = DateTime.parse(n.date.substring(0, 10));
    if (d.isBefore(from) || !d.isBefore(day)) continue;
    final o = n.outcomes[id];
    if (o == Outcome.fail || o == Outcome.suspect) return true;
  }
  return false;
}

/// What the perf slot's CPU sampler saw while the job ran.
///
/// [samples] are the lines of `cpu-samples.jsonl` (`job_container`,
/// `foreign_cores`, `util_pct`). A night is polluted when, among the samples
/// taken while the job container existed, at least [maxFraction] had more
/// than [maxForeignCores] cores of CPU time from processes that are not the
/// job but are allowed on the perf CPUs. Returns the reason, or null; with no
/// sample taken during the job, null and [note] says nothing was checked.
({String? reason, String? note}) pollution(
  List<Map<String, Object?>> samples, {
  double maxForeignCores = 0.5,
  double maxFraction = 0.2,
  int? since,
}) {
  // [since] (epoch seconds, the night's `started_epoch` of window.json) drops
  // lines an earlier night left in the file: the slot rotates the file at
  // each start, this is the second guard.
  final during = [
    for (final s in samples)
      if (s['job_container'] == true &&
          (since == null || ((s['t'] as num?) ?? 0) >= since))
        s,
  ];
  if (during.isEmpty) {
    // A sampler that ran but saw no job container means the container
    // detection is broken: the check cannot run, and that is an error, not a
    // quiet night.
    throw StateError(
      samples.isEmpty
          ? 'the CPU samples file has no samples: the sampler did not run'
          : 'the CPU samples file has ${samples.length} samples but none while '
                'the job ran: the sampler cannot find the job container',
    );
  }
  final bad = during
      .where((s) => ((s['foreign_cores'] as num?) ?? 0) > maxForeignCores)
      .length;
  final fraction = bad / during.length;
  if (fraction < maxFraction) return (reason: null, note: null);
  return (
    reason:
        'other processes used more than $maxForeignCores cores of the perf '
        'CPUs in $bad of ${during.length} samples '
        '(${(fraction * 100).round()}%, limit ${(maxFraction * 100).round()}%)',
    note: null,
  );
}

/// Judges tonight's [current] rows against [history].
///
/// [pinned] maps a flow id to its reference median in seconds (the released
/// versions' baseline); with it a flow also fails when it is more than
/// [GateConfig.budget] over the reference. [accepted] maps a flow id to the
/// ISO date from which its baseline starts again (a slowdown the owners
/// accepted: earlier nights are not compared with, and the flow reports
/// `collecting` until it has [GateConfig.minNights] nights again).
///
/// A flow that is red tonight is [Outcome.suspect] unless it was red (suspect
/// or fail) on one of the two nights before, which makes it [Outcome.fail].
List<FlowVerdict> judge(
  Night current,
  List<Night> history, {
  GateConfig config = const GateConfig(),
  Map<String, double> pinned = const {},
  Map<String, String> accepted = const {},
  String? polluted,
}) => [
  for (final r in current.rows)
    if (polluted != null)
      FlowVerdict(r.id, Outcome.unusable, [
        'the perf CPUs were not quiet: $polluted',
      ], now: r.median)
    else
      _confirm(
        _judge(r, history, config, pinned[r.id], accepted[r.id]),
        history,
        accepted[r.id],
        current.date,
      ),
];

FlowVerdict _confirm(
  FlowVerdict v,
  List<Night> history,
  String? since,
  String tonight,
) {
  final pass = lastPassSha(v.id, history, since: since);
  if (v.outcome != Outcome.fail) return v.as(v.outcome, pass: pass);
  if (_redRecently(v.id, history, since, tonight)) {
    return v.as(Outcome.fail, pass: pass);
  }
  return v.as(
    Outcome.suspect,
    before: ['red on 1 of the last 3 nights; confirmed if red again'],
    pass: pass,
  );
}

FlowVerdict _judge(
  Row r,
  List<Night> history,
  GateConfig c,
  double? pinned,
  String? since,
) {
  if (r.status != 'ok' || r.median == null) {
    return FlowVerdict(r.id, Outcome.unusable, [
      'the flow did not run: ${r.notes}',
    ]);
  }
  final now = r.median!;
  if (r.noisy) {
    return FlowVerdict(r.id, Outcome.unusable, [
      'taken above the load threshold',
    ], now: now);
  }
  final base = usableRows(r.id, history, since: since);
  final window = base.length > c.window
      ? base.sublist(base.length - c.window)
      : base;
  if (window.length < c.minNights) {
    return FlowVerdict(
      r.id,
      Outcome.collecting,
      ['${window.length} of ${c.minNights} usable nights'],
      now: now,
      nights: window.length,
    );
  }
  return _compare(r, now, window, c, pinned);
}

FlowVerdict _compare(
  Row r,
  double now,
  List<Row> window,
  GateConfig c,
  double? pinned,
) {
  final medians = [for (final w in window) w.median!];
  final baseline = medianOf(medians);
  final sigma = robustSigma(medians);
  final margin = math.max(c.minMargin, c.sigmas * sigma / baseline);
  final floor = math.max(
    c.minFloorSeconds,
    math.max(c.floorFraction * baseline, c.sigmas * sigma),
  );
  final reasons = <String>[];
  if (now > baseline * (1 + margin) && now - baseline > floor) {
    reasons.add(
      'slower: median ${round3(now)} s against ${round3(baseline)} s '
      '(more than ${(margin * 100).toStringAsFixed(1)}% and '
      '${floor.toStringAsFixed(1)} s)',
    );
  }
  final pinFloor = math.max(c.minFloorSeconds, c.floorFraction * (pinned ?? 0));
  if (pinned != null &&
      now > pinned * (1 + c.budget) &&
      now - pinned > pinFloor) {
    reasons.add(
      'over the budget: ${round3(now)} s against the pinned reference '
      '${round3(pinned)} s (more than ${(c.budget * 100).round()}%)',
    );
  }
  final had = {
    for (final w in window)
      for (final m in w.mnemonics.keys) _kind(m),
  };
  final added = {
    for (final m in r.mnemonics.keys)
      if (had.isNotEmpty && !had.contains(_kind(m))) _kind(m),
  };
  if (added.isNotEmpty) {
    reasons.add('new action mnemonics: ${(added.toList()..sort()).join(', ')}');
  }
  return FlowVerdict(
    r.id,
    reasons.isEmpty ? Outcome.pass : Outcome.fail,
    reasons,
    now: now,
    baseline: baseline,
    margin: margin,
    floor: floor,
    nights: window.length,
  );
}

/// The night to store after judging: tonight's rows and the outcomes.
Night recorded(Night current, List<FlowVerdict> verdicts) => Night(
  date: current.date,
  sha: current.sha,
  rows: current.rows,
  outcomes: {for (final v in verdicts) v.id: v.outcome},
);

String _s(double? v) => v == null ? '' : round3(v).toString();

String _pct(double? v) =>
    v == null ? '' : '${v >= 0 ? '+' : ''}${(v * 100).toStringAsFixed(1)}%';

/// The step summary: one line per flow, red first, then suspect, then the
/// reasons. [allPass] is the newest earlier night on which no flow was red or
/// suspect (see [lastAllPassSha]).
String summaryTable(
  List<FlowVerdict> verdicts, {
  String? sha,
  String? allPass,
  bool creepChecked = true,
  List<String> notes = const [],
}) {
  int rank(FlowVerdict v) => v.red ? 0 : (v.suspect ? 1 : 2);
  final sorted = [...verdicts]
    ..sort((a, b) {
      final by = rank(a) - rank(b);
      return by != 0 ? by : a.id.compareTo(b.id);
    });
  final b = StringBuffer();
  final red = verdicts.where((v) => v.red).length;
  final suspect = verdicts.where((v) => v.suspect).length;
  b.writeln(
    red == 0
        ? '### Perf gate 61k: green'
        : '### Perf gate 61k: RED, $red flow${red == 1 ? '' : 's'}',
  );
  if (suspect > 0) {
    b.writeln(
      '\n$suspect flow${suspect == 1 ? '' : 's'} red once (SUSPECT): no issue '
      'until red again within the next 2 nights.',
    );
  }
  if (!creepChecked) {
    b.writeln(
      '\nNo pinned references: creep not checked (a slow drift under the '
      'nightly threshold would not fail).',
    );
  }
  for (final n in notes) {
    b.writeln('\n$n');
  }
  if (sha != null) {
    b.writeln(
      '\nCommit `$sha`${allPass == null ? '' : '; the last earlier night on which no flow was red or suspect was at `$allPass`'}.',
    );
  }
  b.writeln(
    '\n| flow | result | now (s) | baseline (s) | change | needs | nights |',
  );
  b.writeln('|---|---|---:|---:|---:|---|---:|');
  for (final v in sorted) {
    final needs = v.margin == null
        ? ''
        : '> ${(v.margin! * 100).toStringAsFixed(1)}% and > ${v.floor!.toStringAsFixed(2)} s';
    b.writeln(
      '| ${v.id} | ${v.outcome.name.toUpperCase()} | ${_s(v.now)} | '
      '${_s(v.baseline)} | ${_pct(v.delta)} | $needs | ${v.nights} |',
    );
  }
  for (final v in sorted.where((v) => v.reasons.isNotEmpty)) {
    b.writeln('\n- `${v.id}`: ${v.reasons.join('; ')}');
  }
  return b.toString();
}

/// The machine-readable verdict the issue step reads. `last_pass` of a red
/// flow is the newest night on which that flow passed; `all_pass` is
/// [lastAllPassSha]. Neither says every night between was good.
String verdictJson(
  List<FlowVerdict> verdicts, {
  required String sha,
  String? allPass,
  int unusableNights = 0,
}) => const JsonEncoder.withIndent('  ').convert({
  'sha': sha,
  'unusable_nights': unusableNights,
  'all_pass': allPass,
  'red': [
    for (final v in verdicts)
      if (v.red)
        {
          'id': v.id,
          'now': v.now,
          'baseline': v.baseline,
          'delta': v.delta,
          'last_pass': v.lastPass,
          'reasons': v.reasons,
        },
  ],
  'suspect': [
    for (final v in verdicts)
      if (v.suspect) {'id': v.id, 'delta': v.delta, 'reasons': v.reasons},
  ],
  'unusable': [
    for (final v in verdicts)
      if (v.outcome == Outcome.unusable) {'id': v.id, 'reasons': v.reasons},
  ],
  'green': [
    for (final v in verdicts)
      if (v.outcome == Outcome.pass) v.id,
  ],
});

/// How many nights in a row, ending with tonight, no flow produced a usable
/// number: every outcome of the night is [Outcome.unusable] (a polluted or
/// all-noisy night, a dead sampler or host). [tonight] is the outcomes of the
/// night being judged; [history] is sorted by date here.
int unusableStreak(Map<String, Outcome> tonight, List<Night> history) {
  bool allUnusable(Map<String, Outcome> o) =>
      o.isNotEmpty && o.values.every((x) => x == Outcome.unusable);
  if (!allUnusable(tonight)) return 0;
  final sorted = [...history]..sort((a, b) => b.date.compareTo(a.date));
  var n = 1;
  for (final h in sorted) {
    if (!allUnusable(h.outcomes)) break;
    n++;
  }
  return n;
}

/// The commit of the newest night in [history] on which no flow was red or
/// suspect and at least one passed, or null. Other flows may have been noisy
/// or collecting that night; it says nothing about the nights after it.
String? lastAllPassSha(List<Night> history) {
  final sorted = [...history]..sort((a, b) => b.date.compareTo(a.date));
  for (final n in sorted) {
    final o = n.outcomes.values;
    if (o.contains(Outcome.pass) &&
        !o.contains(Outcome.fail) &&
        !o.contains(Outcome.suspect)) {
      return n.sha;
    }
  }
  return null;
}

/// What repeated runs of one flow on one commit say about the gate's noise.
final class Calibration {
  /// A line of the calibration of flow [id].
  const Calibration(
    this.id,
    this.repeats,
    this.baseline,
    this.sigma,
    this.margin,
    this.floor,
    this.falseReds,
    this.dropped,
    this.tooManyDropped,
  );

  /// The flow.
  final String id;

  /// How many repeats (one row, one median each) were measured.
  final int repeats;

  /// Median of the repeats' medians in seconds.
  final double baseline;

  /// Robust sigma of the repeats' medians in seconds.
  final double sigma;

  /// The margin the [GateConfig] would hold this flow to.
  final double margin;

  /// The floor in seconds.
  final double floor;

  /// How many repeats would have failed against a baseline of the others
  /// (leave one out) with this margin and floor. Anything above 0 means the
  /// noise is wider than the thresholds allow.
  final int falseReds;

  /// Rows of this flow that were not used: noisy, failed or without a number.
  final int dropped;

  /// More than the allowed fraction of this flow's rows were dropped.
  final bool tooManyDropped;

  /// Sigma as a percentage of the baseline.
  double get cvPct => baseline == 0 ? 0 : 100 * sigma / baseline;
}

/// Turns the repeated same-commit runs of each flow (one row per repeat, as
/// `bench run` writes them; [minRepeats] or more per flow) into the margin and
/// floor [config] would use, and checks them by leave-one-out: a repeat judged
/// against the median of the others must not fail. Flows with fewer repeats
/// are left out of the result (the caller says so).
List<Calibration> calibrate(
  List<Row> rows, {
  GateConfig config = const GateConfig(),
  int minRepeats = 8,
  double maxDroppedFraction = 0.5,
}) {
  final byId = <String, List<double>>{};
  final dropped = <String, int>{};
  for (final r in rows) {
    if (r.status == 'ok' && !r.noisy && r.unit == 's' && r.median != null) {
      (byId[r.id] ??= []).add(r.median!);
    } else {
      dropped[r.id] = (dropped[r.id] ?? 0) + 1;
      byId.putIfAbsent(r.id, () => []);
    }
  }
  final out = <Calibration>[];
  for (final e in byId.entries) {
    final m = e.value;
    if (m.length < minRepeats) continue;
    final base = medianOf(m);
    final sigma = robustSigma(m);
    final margin = math.max(config.minMargin, config.sigmas * sigma / base);
    final floor = math.max(
      config.minFloorSeconds,
      math.max(config.floorFraction * base, config.sigmas * sigma),
    );
    var falseReds = 0;
    for (var i = 0; i < m.length; i++) {
      final others = [...m]..removeAt(i);
      final b = medianOf(others);
      final sg = robustSigma(others);
      final mg = math.max(config.minMargin, config.sigmas * sg / b);
      final fl = math.max(
        config.minFloorSeconds,
        math.max(config.floorFraction * b, config.sigmas * sg),
      );
      if (m[i] > b * (1 + mg) && m[i] - b > fl) falseReds++;
    }
    out.add(
      Calibration(
        e.key,
        m.length,
        base,
        sigma,
        margin,
        floor,
        falseReds,
        dropped[e.key] ?? 0,
        (dropped[e.key] ?? 0) / ((dropped[e.key] ?? 0) + m.length) >
            maxDroppedFraction,
      ),
    );
  }
  out.sort((a, b) => a.id.compareTo(b.id));
  return out;
}

/// The calibration as a table, with what to do about a flow whose repeats
/// would have failed.
String calibrationTable(List<Calibration> lines) {
  final b = StringBuffer(
    '| flow | repeats | dropped | baseline (s) | sigma (s) | sigma % | margin | floor (s) | false reds |\n'
    '|---|---:|---:|---:|---:|---:|---:|---:|---:|\n',
  );
  for (final c in lines) {
    b.writeln(
      '| ${c.id} | ${c.repeats} | ${c.dropped} | ${round3(c.baseline)} | ${round3(c.sigma)} | '
      '${c.cvPct.toStringAsFixed(1)} | ${(c.margin * 100).toStringAsFixed(1)}% | '
      '${c.floor.toStringAsFixed(2)} | ${c.falseReds} |',
    );
  }
  final bad = lines.where((c) => c.falseReds > 0).map((c) => c.id).toList();
  if (bad.isNotEmpty) {
    b.writeln(
      '\nFlows whose own repeats would fail the gate (${bad.join(', ')}): the '
      'noise is wider than margin and floor; raise `sigmas`, look at the '
      'host (`cpu-samples.jsonl`), or leave the flow out of the gate.',
    );
  }
  final lost = lines.where((c) => c.tooManyDropped).map((c) => c.id).toList();
  if (lost.isNotEmpty) {
    b.writeln(
      '\nFlows that lost more than half of their rows (${lost.join(', ')}): '
      'the numbers above rest on a minority of the runs and are not '
      'trustworthy; find why the rows were noisy or failed.',
    );
  }
  return b.toString();
}
