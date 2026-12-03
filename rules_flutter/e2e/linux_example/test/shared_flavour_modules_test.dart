/// A debug app's flavours share its modules, and its kernel is unchanged.
///
/// `PAIRS` names, for each app with defines, its `-c dbg` kernel and the
/// kernel it links with `@rules_flutter//flutter:share_flavour_modules`
/// false, where every module compiles with the app's environment: the two
/// must be byte for byte equal. The dev and prod kernels must hold the
/// constant `//defines_echo` folds from `//defines_env`'s define and its
/// `bool.hasEnvironment` (the dev defines file defines `DEFCFG_NUM`, the
/// prod one does not).
library;

import 'dart:convert';
import 'dart:io';

String _runfile(String rel) {
  final root = Platform.environment['TEST_SRCDIR'];
  if (root == null) {
    stderr.writeln('FAIL: TEST_SRCDIR is unset');
    exit(1);
  }
  return '$root/$rel';
}

/// Whether [needle] occurs in [haystack] as UTF-8 bytes.
bool _contains(List<int> haystack, String needle) {
  final n = utf8.encode(needle);
  outer:
  for (var i = 0; i + n.length <= haystack.length; i++) {
    for (var j = 0; j < n.length; j++) {
      if (haystack[i + j] != n[j]) continue outer;
    }
    return true;
  }
  return false;
}

void main() {
  var failed = false;
  final String pairs = Platform.environment['PAIRS'] ?? '';
  for (final String pair in pairs.split(' ').where((p) => p.isNotEmpty)) {
    final [String shared, String unshared] = pair.split('=');
    final List<int> a = File(_runfile(shared)).readAsBytesSync();
    final List<int> b = File(_runfile(unshared)).readAsBytesSync();
    var same = a.length == b.length;
    for (var i = 0; same && i < a.length; i++) {
      same = a[i] == b[i];
    }
    if (!same) {
      stderr.writeln(
        'FAIL: $shared (${a.length} bytes) differs from $unshared '
        '(${b.length} bytes)',
      );
      failed = true;
    }
  }
  for (final (String variable, String echo, String other) in [
    ('APP_DEV_DILL', 'echo:DEFCFG_FOO_DEV,comma:true', 'echo:DEFCFG_FOO_PROD'),
    ('APP_PROD_DILL', 'echo:DEFCFG_FOO_PROD:false', 'echo:DEFCFG_FOO_DEV'),
  ]) {
    final rel = Platform.environment[variable];
    if (rel == null) {
      stderr.writeln('FAIL: $variable is unset');
      exit(1);
    }
    final List<int> bytes = File(_runfile(rel)).readAsBytesSync();
    if (!_contains(bytes, echo)) {
      stderr.writeln('FAIL: $variable lacks $echo');
      failed = true;
    }
    if (_contains(bytes, other)) {
      stderr.writeln('FAIL: $variable holds $other');
      failed = true;
    }
  }
  if (failed) exit(1);
  stdout.writeln('PASS');
}
