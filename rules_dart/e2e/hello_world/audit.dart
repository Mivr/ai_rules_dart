import 'dart:ffi';
import 'dart:io';

import 'package:runfiles/runfiles.dart';

/// Prints what a `dart_binary` observes about its own run, one `key=value` line
/// each, so an `exe` and a `kernel` build of it can be compared line by line.
///
/// `--exit=N` makes it exit with N after printing; other arguments are echoed.
Future<void> main(List<String> args) async {
  var exitWith = 0;
  final rest = <String>[];
  for (final arg in args) {
    if (arg.startsWith('--exit=')) {
      exitWith = int.parse(arg.substring('--exit='.length));
    } else {
      rest.add(arg);
    }
  }
  final env = Platform.environment;
  final data = Runfiles.create().rlocation(
    'hello_world/e2e_hello_world_marker.txt',
  );
  // A symbol every process has: `getpid` in libc, `GetCurrentProcessId` in
  // kernel32.
  final getpid = Platform.isWindows
      ? DynamicLibrary.open('kernel32.dll').lookup('GetCurrentProcessId')
      : DynamicLibrary.process().lookup('getpid');
  final facts = <String, Object?>{
    'args': rest.join('|'),
    'stdin': stdin.readLineSync(),
    'cwd_in_runfiles': Directory.current.path.contains('.runfiles'),
    'cwd_has_data': File('e2e_hello_world_marker.txt').existsSync(),
    'executable_base': _base(Platform.executable),
    'resolved_base': _base(Platform.resolvedExecutable),
    'script_base': _base(Platform.script.path),
    'script_scheme': Platform.script.scheme,
    'is_dart_vm': _base(Platform.resolvedExecutable).startsWith('dart'),
    'has_runfiles_dir': env.containsKey('RUNFILES_DIR'),
    'leaked_controls': env.keys
        .where((k) => k.startsWith('RULES_DART_'))
        .length,
    'home_set': env.containsKey('HOME'),
    'data': File(data).readAsStringSync().trim(),
    'ffi_getpid': getpid.address != 0,
    'asserts': _assertsOn(),
    'product': const bool.fromEnvironment('dart.vm.product'),
  };
  stdout.writeAll(facts.entries.map((e) => '${e.key}=${e.value}\n'));
  stderr.writeln('to_stderr');
  await stdout.flush();
  exit(exitWith);
}

bool _assertsOn() {
  var on = false;
  assert(on = true, 'sets the flag when asserts run');
  return on;
}

String _base(String path) => path.split(RegExp(r'[\\/]')).last;
