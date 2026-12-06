/// Sums a stream with an `await for`.
Future<int> sum(Stream<int> values) async {
  var total = 0;
  await for (final int v in values) {
    total += v;
  }
  return total;
}
