// Tests the timing line the kernel workers write with `--worker-timing` (see
// `lib/worker_timing.dart`): its format, and what turns it on.

import 'package:test/test.dart';

import 'lib/worker_timing.dart';

void main() {
  group('the timing line', () {
    test('lists the total, each phase summed over its laps in the order it '
        'first ended, the facts, then the reasons', () {
      final ticks = <int>[0, 1200, 3400, 3900, 10000, 10600, 12000];
      var at = 0;
      final timing = WorkerTiming('tool', clock: () => ticks[at++])
        ..subject = '//pkg:lib'
        ..lap('read') // 1.2 ms
        ..lap('compile') // 2.2 ms
        ..fact('state', 'fresh')
        ..lap('read') // 0.5 ms, 1.7 ms in all
        ..count('passes')
        ..lap('compile') // 6.1 ms, 8.3 ms in all
        ..count('passes')
        ..lap('write') // 0.6 ms
        ..reason('evicted: two others came since')
        ..reason('reset: the platform changed');
      expect(
        timing.line(),
        'tool: timing //pkg:lib total=12ms read=2ms compile=8ms write=1ms '
        'state=fresh passes=2 '
        'reason=evicted: two others came since; reset: the platform changed',
      );
    });

    test('has no reason when nothing was dropped, and names an unnamed '
        'request ?', () {
      var now = 0;
      final timing = WorkerTiming('kernel_link', clock: () => now)
        ..fact('hits', 3)
        ..fact('hits', 4);
      now = 499;
      expect(timing.line(), 'kernel_link: timing ? total=0ms hits=4');
    });
  });

  group('takeWorkerTiming', () {
    test('is on for the flag, which it removes from the arguments', () {
      final List<String> args = [
        '--persistent_worker',
        workerTimingFlag,
        '--x',
      ];
      expect(takeWorkerTiming(args, environment: const {}), isTrue);
      expect(args, ['--persistent_worker', '--x']);
    });

    test('is off without the flag or the environment variable', () {
      final args = ['--persistent_worker'];
      expect(takeWorkerTiming(args, environment: const {}), isFalse);
      expect(args, ['--persistent_worker']);
    });

    for (final (String value, bool on) in [
      ('1', true),
      ('true', true),
      ('', false),
      ('0', false),
      ('false', false),
      ('FALSE', false),
    ]) {
      test('is ${on ? 'on' : 'off'} for $workerTimingEnv="$value"', () {
        expect(
          takeWorkerTiming(<String>[], environment: {workerTimingEnv: value}),
          on,
        );
      });
    }
  });
}
