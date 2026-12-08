// Opt-in diagnostics of the kernel workers (`module_compiler` and
// `kernel_link`): one line on stderr per request, with the time each phase
// took and, when the worker dropped or rebuilt what it keeps between requests,
// why. Bazel keeps a persistent worker's stderr in its log,
// `bazel-workers/worker-<n>-<mnemonic>.log` in the output base.
//
// A worker turns it on when it starts with `--worker-timing`, which Bazel
// passes with `--worker_extra_flag=DartKernel=--worker-timing` (and
// `DartKernelLink=`), or when its environment sets `RULES_DART_WORKER_TIMING`
// to anything but empty, `0` or `false`, for a tool run by hand. The kernel
// actions state their environment themselves, so `--action_env` does not
// reach them. Off, nothing is measured or written.
//
// It imports only `dart:` libraries: the module compiler takes it as a source
// of its own build and `kernel_link` through `srcs`, like
// `worker_protocol.dart`.
import 'dart:io';

/// The startup flag that turns the timing line on.
const String workerTimingFlag = '--worker-timing';

/// The environment variable that turns the timing line on.
const String workerTimingEnv = 'RULES_DART_WORKER_TIMING';

/// Whether [args] or [environment] (the process's own by default) turn the
/// timing line on. Removes every [workerTimingFlag] from [args].
bool takeWorkerTiming(List<String> args, {Map<String, String>? environment}) {
  final int before = args.length;
  args.removeWhere((String arg) => arg == workerTimingFlag);
  final String? value = (environment ?? Platform.environment)[workerTimingEnv];
  final bool fromEnvironment =
      value != null &&
      value.isNotEmpty &&
      value != '0' &&
      value.toLowerCase() != 'false';
  return args.length != before || fromEnvironment;
}

/// One request's timing line:
///
/// ```text
/// <tool>: timing <subject> total=<ms>ms <phase>=<ms>ms ... <key>=<value> ... [reason=<text>]
/// ```
///
/// Phases are listed in the order they first ended, each the sum of its
/// laps. Facts follow as `key=value`, in the order each was first set. The
/// reasons, joined by `; `, come last and run to the end of the line.
class WorkerTiming {
  /// Starts timing one request of [tool], on [clock] (microseconds since
  /// some fixed point; a running [Stopwatch] by default).
  WorkerTiming(this.tool, {int Function()? clock})
    : _clock = clock ?? _stopwatch() {
    _start = _mark = _clock();
  }

  static int Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMicroseconds;
  }

  /// The tool that writes the line.
  final String tool;

  /// What the request is for: its target, or its output.
  String subject = '?';

  final int Function() _clock;
  late final int _start;
  late int _mark;
  final Map<String, int> _phases = {};
  final Map<String, Object> _facts = {};
  final List<String> _reasons = [];

  /// Ends a lap of phase [name] now: the time since the previous lap ended
  /// (or since the start) is added to it.
  void lap(String name) {
    final int now = _clock();
    _phases[name] = (_phases[name] ?? 0) + now - _mark;
    _mark = now;
  }

  /// Sets `key=value` on the line.
  void fact(String key, Object value) => _facts[key] = value;

  /// Adds [n] to the count `key` on the line.
  void count(String key, [int n = 1]) =>
      _facts[key] = ((_facts[key] as int?) ?? 0) + n;

  /// Adds why the worker dropped or rebuilt what it keeps.
  void reason(String text) => _reasons.add(text);

  /// The line, without a newline.
  String line() {
    String ms(int micros) => '${(micros + 500) ~/ 1000}ms';
    return [
      '$tool: timing $subject',
      'total=${ms(_clock() - _start)}',
      for (final MapEntry<String, int> phase in _phases.entries)
        '${phase.key}=${ms(phase.value)}',
      for (final MapEntry<String, Object> fact in _facts.entries)
        '${fact.key}=${fact.value}',
      if (_reasons.isNotEmpty) 'reason=${_reasons.join('; ')}',
    ].join(' ');
  }
}
