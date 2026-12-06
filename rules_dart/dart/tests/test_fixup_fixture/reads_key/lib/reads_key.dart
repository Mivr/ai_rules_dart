// The fixture reads the key and asserts on purpose: that is what it tests.
// ignore_for_file: do_not_use_environment, prefer_asserts_with_message

/// What `dart.vm.product` was where this library compiled.
const bool productWhereCompiled = bool.fromEnvironment('dart.vm.product');

/// Whether an `assert` of this library ran.
bool assertRuns() {
  var ran = false;
  assert(() {
    ran = true;
    return true;
  }());
  return ran;
}
