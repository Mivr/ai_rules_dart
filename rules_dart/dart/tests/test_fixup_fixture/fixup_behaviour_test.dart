// The fixture reads the key, asserts and catches an assert on purpose: that is what it tests.
// ignore_for_file: do_not_use_environment, prefer_asserts_with_message, avoid_catching_errors, unnecessary_string_interpolations
import 'package:test_fixup_above_key/above_key.dart';
import 'package:test_fixup_awaits/awaits.dart';
import 'package:test_fixup_reads_key/reads_key.dart';
import 'package:test_fixup_reads_nothing/reads_nothing.dart';

Future<void> main() async {
  void expect(bool ok, String what) {
    if (!ok) throw StateError('$what');
  }

  // The test itself, and a module that reads the key, compile for a test: not product.
  expect(
    !const bool.fromEnvironment('dart.vm.product'),
    'the test sees dart.vm.product == false',
  );
  expect(
    !productWhereCompiled,
    'a module that reads the key was compiled again for the test',
  );
  expect(!productSeenThrough, 'a dependant of it sees the same');

  // Asserts run, whether the module was copied or compiled again.
  expect(assertRuns(), 'asserts of a module that reads the key run');
  var threw = false;
  try {
    assert(false);
  } on AssertionError {
    threw = true;
  }
  expect(threw, 'asserts of the test run');

  // A module that reads nothing is copied, and works.
  expect(doubled(21) == 42, 'a copied module works');
  expect(
    await sum(Stream.fromIterable([1, 2, 3])) == 6,
    'an await for lowers and runs',
  );
}
