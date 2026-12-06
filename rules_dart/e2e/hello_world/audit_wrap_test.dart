import 'dart:convert';
import 'dart:io';

import 'package:runfiles/runfiles.dart';

/// Starts an `auto` binary the way a wrapper script or another tool would: as
/// a child process with arguments and stdin, then checks what it saw and the
/// exit code. It passes whether `auto` resolved to an `exe` or to a kernel
/// behind its launcher: both must take the arguments, read the same stdin, keep
/// the runfiles, and return the program's own exit code.
Future<void> main(List<String> args) async {
  final runfiles = Runfiles.create();
  for (final rlocation in args) {
    final path = runfiles.rlocation(rlocation);
    if (!File(path).existsSync()) {
      stderr.writeln('FAIL: no executable for $rlocation');
      exit(1);
    }
    final child = await Process.start(path, <String>[
      'one',
      'two words',
      '--exit=3',
    ]);
    child.stdin.writeln('from-stdin');
    await child.stdin.close();
    final out = child.stdout.transform(utf8.decoder).join();
    final err = child.stderr.transform(utf8.decoder).join();
    final code = await child.exitCode;
    final stdoutText = await out;
    final stderrText = await err;
    _expect(rlocation, code == 3, 'exit code $code, want 3');
    for (final line in <String>[
      'args=one|two words',
      'stdin=from-stdin',
      'data=marker-data',
      'ffi_getpid=true',
    ]) {
      _expect(
        rlocation,
        stdoutText.split('\n').contains(line),
        'stdout lacks `$line`:\n$stdoutText',
      );
    }
    _expect(
      rlocation,
      stderrText.contains('to_stderr'),
      'stderr lacks its line: $stderrText',
    );
  }
  stdout.writeln('PASS: ${args.length} binaries behaved the same');
}

void _expect(String what, bool ok, String message) {
  if (!ok) {
    stderr.writeln('FAIL: $what: $message');
    exit(1);
  }
}
