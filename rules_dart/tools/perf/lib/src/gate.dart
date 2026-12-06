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

  /// Slower than the baseline by more than the margin and the floor, over
  /// the pinned budget, or an action of a new kind ran.
  fail,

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
  /// larger) and more than 3 s (or three robust sigmas in seconds).
  const GateConfig({
    this.window = 14,
    this.minNights = 5,
    this.minMargin = 0.10,
    this.sigmas = 3.0,
    this.minFloorSeconds = 3.0,
    this.budget = 0.25,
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

  /// Whether the flow is red.
  bool get red => outcome == Outcome.fail;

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
List<Row> usableRows(String id, List<Night> history) {
  final sorted = [...history]..sort((a, b) => a.date.compareTo(b.date));
  return [
    for (final n in sorted)
      if (n.row(id) case final r?
          when r.status == 'ok' &&
              !r.noisy &&
              r.runs.isNotEmpty &&
              r.unit == 's' &&
              n.outcomes[id] != Outcome.fail)
        r,
  ];
}

/// Judges tonight's [current] rows against [history].
///
/// [pinned] maps a flow id to its reference median in seconds (the released
/// versions' baseline); with it a flow also fails when it is more than
/// [GateConfig.budget] over the reference.
List<FlowVerdict> judge(
  Night current,
  List<Night> history, {
  GateConfig config = const GateConfig(),
  Map<String, double> pinned = const {},
}) => [for (final r in current.rows) _judge(r, history, config, pinned[r.id])];

FlowVerdict _judge(Row r, List<Night> history, GateConfig c, double? pinned) {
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
  final base = usableRows(r.id, history);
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
  final floor = math.max(c.minFloorSeconds, c.sigmas * sigma);
  final reasons = <String>[];
  if (now > baseline * (1 + margin) && now - baseline > floor) {
    reasons.add(
      'slower: median ${round3(now)} s against ${round3(baseline)} s '
      '(more than ${(margin * 100).toStringAsFixed(1)}% and '
      '${floor.toStringAsFixed(1)} s)',
    );
  }
  if (pinned != null && now > pinned * (1 + c.budget)) {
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

/// The step summary: one line per flow, red ones first, then the reasons.
String summaryTable(List<FlowVerdict> verdicts, {String? sha, String? since}) {
  final sorted = [...verdicts]
    ..sort((a, b) {
      final byRed = (b.red ? 1 : 0) - (a.red ? 1 : 0);
      return byRed != 0 ? byRed : a.id.compareTo(b.id);
    });
  final b = StringBuffer();
  final red = verdicts.where((v) => v.red).length;
  b.writeln(
    red == 0
        ? '### Perf gate 61k: green'
        : '### Perf gate 61k: RED, $red flow${red == 1 ? '' : 's'}',
  );
  if (sha != null) {
    b.writeln(
      '\nCommit `$sha`${since == null ? '' : ', since the last green night `$since`'}.',
    );
  }
  b.writeln(
    '\n| flow | result | now (s) | baseline (s) | change | needs | nights |',
  );
  b.writeln('|---|---|---:|---:|---:|---|---:|');
  for (final v in sorted) {
    final needs = v.margin == null
        ? ''
        : '> ${(v.margin! * 100).toStringAsFixed(1)}% and > ${v.floor!.toStringAsFixed(1)} s';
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

/// The machine-readable verdict the issue step reads.
String verdictJson(
  List<FlowVerdict> verdicts, {
  required String sha,
  String? since,
}) => const JsonEncoder.withIndent('  ').convert({
  'sha': sha,
  'since': since,
  'red': [
    for (final v in verdicts)
      if (v.red)
        {
          'id': v.id,
          'now': v.now,
          'baseline': v.baseline,
          'delta': v.delta,
          'reasons': v.reasons,
        },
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

/// The commit of the newest night in [history] that had no red flow, or null.
String? lastGreenSha(List<Night> history) {
  final sorted = [...history]..sort((a, b) => b.date.compareTo(a.date));
  for (final n in sorted) {
    if (n.outcomes.isNotEmpty &&
        n.outcomes.values.every((o) => o != Outcome.fail)) {
      return n.sha;
    }
  }
  return null;
}
