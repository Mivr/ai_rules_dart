// The kernel `unused_inputs_list` must keep every dependency shape `:a`
// and `:g` exercise: the adopted `part of` file, the re-exported library, the
// folded constant, and the super class whose const constructor a constant
// runs. If a list ever wrongly skipped one of those compiles, the
// linked test dill would keep the stale value and these expectations would
// fail after an incremental rebuild.
import 'package:flutter_test/flutter_test.dart';
import 'package:unused_a/adopt.dart';
import 'package:unused_g/super_const.dart';

void main() {
  test('adopted part value flows through', () {
    expect(adoptValue(), 7);
  });

  test('re-exported library resolves', () {
    expect(cValue(), 3);
  });

  test('folded constant matches', () {
    expect(foldedAgain, 43);
  });

  // `e2e.yaml` edits the super class's field initializer after a first
  // build: the constant must follow it, as a fresh instance does.
  test("constant follows its super class's const constructor", () {
    // A fresh instance runs the constructor at run time, not at compile time.
    // ignore: prefer_const_constructors
    expect((superConst as Sub).value, Sub().value);
  });
}
