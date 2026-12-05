/// Median, range and agreement of a flow's runs, and the paired ratios of
/// two arms.
library;

import 'dart:math' as math;

/// The median of [values]; the mean of the middle two for an even count.
double medianOf(List<double> values) {
  if (values.isEmpty) throw ArgumentError('no values');
  final sorted = [...values]..sort();
  final mid = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[mid]
      : (sorted[mid - 1] + sorted[mid]) / 2;
}

/// Rounds [v] to three decimals, for the ledger.
double round3(double v) => (v * 1000).roundToDouble() / 1000;

/// The runs of one flow: median and range.
final class Summary {
  /// Summarises [runs], which must not be empty.
  Summary(List<double> runs)
    : runs = List.unmodifiable(runs),
      median = medianOf(runs),
      min = runs.reduce((a, b) => a < b ? a : b),
      max = runs.reduce((a, b) => a > b ? a : b);

  /// Every run, in order.
  final List<double> runs;

  /// The median of [runs].
  final double median;

  /// The smallest run.
  final double min;

  /// The largest run.
  final double max;

  /// Whether [value] lies within this summary's range.
  bool contains(double value) => value >= min && value <= max;
}

/// Whether two passes of one flow agree with each other: the median of one
/// lies within the range of the other.
bool agree(Summary a, Summary b) =>
    a.contains(b.median) || b.contains(a.median);

/// The ratios `b[i] / a[i]` of two arms' runs, pair by pair (run i of each
/// arm was measured in the same repeat); a pair with a non-positive or
/// non-finite figure is left out, and the arms may differ in length (the
/// shorter decides).
List<double> pairedRatios(List<double> a, List<double> b) {
  final n = a.length < b.length ? a.length : b.length;
  return [
    for (var i = 0; i < n; i++)
      if (a[i] > 0 && b[i] > 0 && a[i].isFinite && b[i].isFinite) b[i] / a[i],
  ];
}

/// The geometric mean of [values], all of which must be positive.
double geomean(List<double> values) {
  if (values.isEmpty) throw ArgumentError('no values');
  if (values.any((v) => !(v > 0))) {
    throw ArgumentError('a geometric mean needs positive values: $values');
  }
  var sum = 0.0;
  for (final v in values) {
    sum += math.log(v);
  }
  return math.exp(sum / values.length);
}
