import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';

import 'kernel_launcher.dart'
    show
        SignalRelay,
        adjacentConfigFile,
        adoptJob,
        candidateConfigRlocations,
        deleteScratchQuietly,
        disarmJob,
        exitStatus,
        forwardedSignals,
        missingFileMessage,
        stdinIsTerminal;
import 'windows_job.dart' show WindowsJob, WindowsJobException;

/// The program the launcher starts in the signal tests: it binds a port,
/// prints `<pid> <port>`, and waits until it is killed. On SIGINT it shuts
/// down slowly, as a program with cleanup does: it prints `clean` half a
/// second later and exits 7.
const _serverSource = r'''
import 'dart:io';

Future<void> main() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  ProcessSignal.sigint.watch().listen((_) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    stdout.writeln('clean');
    await stdout.flush();
    exit(7);
  });
  stdout.writeln('${pid} ${server.port}');
  await stdout.flush();
  await Future<void>.delayed(const Duration(minutes: 5));
}
''';

/// A child that records the signals it is sent.
class _FakeProcess implements Process {
  final List<ProcessSignal> killed = <ProcessSignal>[];
  final Completer<int> _exit = Completer<int>();

  void finish(int code) => _exit.complete(code);

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed.add(signal);
    return true;
  }

  @override
  Future<int> get exitCode => _exit.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// These tests build a relay that watches POSIX signals, which Windows lacks.
final String? _posixSignals = Platform.isWindows ? 'POSIX signals' : null;

void main() {
  _windowsLauncherTests();

  group('exit status', () {
    test('a normal exit code passes through', () {
      expect(exitStatus(0), 0);
      expect(exitStatus(3), 3);
    });

    test('a signal death is 128 plus the signal, as a shell reports it', () {
      expect(exitStatus(-15), 143);
      expect(exitStatus(-2), 130);
      expect(exitStatus(-1), 129);
    });
  });

  group('the signal relay', () {
    test(
      'a signal that arrives before the child starts is delivered to it',
      () async {
        final relay = SignalRelay(windows: false, stdinIsTerminal: false)
          ..handle(ProcessSignal.sigterm);
        final child = _FakeProcess();
        final Future<int> status = relay.wait(child);
        expect(child.killed, [ProcessSignal.sigterm]);
        child.finish(0);
        expect(await status, 0);
      },
      skip: _posixSignals,
    );

    test(
      'SIGINT is held back when stdin is a terminal, SIGTERM is not',
      () async {
        final relay = SignalRelay(windows: false, stdinIsTerminal: true);
        final child = _FakeProcess();
        final Future<int> status = relay.wait(child);
        relay
          ..handle(ProcessSignal.sigint)
          ..handle(ProcessSignal.sigterm);
        expect(child.killed, [ProcessSignal.sigterm]);
        child.finish(-2);
        expect(
          await status,
          130,
          reason: 'it waits for the child and reports it',
        );
      },
      skip: _posixSignals,
    );

    test(
      'Ctrl-C on a terminal before the VM exists ends the launcher at 130',
      () {
        final exits = <int>[];
        var cleaned = false;
        final relay = SignalRelay(
          windows: false,
          stdinIsTerminal: true,
          exitProcess: exits.add,
        );
        relay.onEarlyInterrupt = () {
          cleaned = true;
        };
        relay.handle(ProcessSignal.sigint);
        expect(exits, [130], reason: 'it stops at once');
        expect(cleaned, isTrue, reason: 'it undoes its staging first');
      },
      skip: _posixSignals,
    );

    test(
      'SIGINT before the VM exists without a terminal is held, not fatal',
      () async {
        final exits = <int>[];
        final relay = SignalRelay(
          windows: false,
          stdinIsTerminal: false,
          exitProcess: exits.add,
        )..handle(ProcessSignal.sigint);
        expect(exits, isEmpty);
        final child = _FakeProcess();
        final Future<int> status = relay.wait(child);
        expect(child.killed, [ProcessSignal.sigint]);
        child.finish(7);
        expect(await status, 7);
      },
      skip: _posixSignals,
    );

    test(
      'on Windows a console interrupt is not forwarded: the VM saw it, and is '
      'ended only when it outlives the grace',
      () async {
        final relay = SignalRelay(
          windows: true,
          stdinIsTerminal: false,
          interruptGrace: const Duration(milliseconds: 50),
        );
        final child = _FakeProcess();
        final Future<int> status = relay.wait(child);
        relay.handle(ProcessSignal.sigint);
        expect(child.killed, isEmpty, reason: 'no TerminateProcess at once');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(child.killed, [
          ProcessSignal.sigterm,
        ], reason: 'ended after grace');
        child.finish(-1);
        await status;
      },
    );

    test('on Windows a second interrupt ends the VM at once', () async {
      final relay = SignalRelay(
        windows: true,
        stdinIsTerminal: false,
        interruptGrace: const Duration(minutes: 5),
      );
      final child = _FakeProcess();
      final Future<int> status = relay.wait(child);
      relay.handle(ProcessSignal.sigint);
      expect(child.killed, isEmpty);
      expect(relay.killedVm, isFalse);
      relay.handle(ProcessSignal.sigint);
      expect(child.killed, [ProcessSignal.sigterm]);
      expect(relay.killedVm, isTrue, reason: 'so the job stays armed');
      child.finish(-1);
      await status;
    });

    test(
      'on Windows a VM that ended by itself is not marked as killed',
      () async {
        final relay = SignalRelay(windows: true, stdinIsTerminal: false);
        final child = _FakeProcess();
        final Future<int> status = relay.wait(child);
        relay.handle(ProcessSignal.sigint);
        child.finish(7);
        await status;
        expect(relay.killedVm, isFalse);
      },
    );

    test('on Windows a VM ended after the grace is marked as killed', () async {
      final relay = SignalRelay(
        windows: true,
        stdinIsTerminal: false,
        interruptGrace: const Duration(milliseconds: 20),
      );
      final child = _FakeProcess();
      final Future<int> status = relay.wait(child);
      relay.handle(ProcessSignal.sigint);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(relay.killedVm, isTrue);
      child.finish(-1);
      await status;
    });

    test(
      'on Windows a VM that ends within the grace is not ended again',
      () async {
        final relay = SignalRelay(
          windows: true,
          stdinIsTerminal: false,
          interruptGrace: const Duration(milliseconds: 200),
        );
        final child = _FakeProcess();
        final Future<int> status = relay.wait(child);
        relay.handle(ProcessSignal.sigint);
        child.finish(7);
        expect(await status, 7);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(child.killed, isEmpty);
      },
    );

    test(
      'on Windows SIGINT before the VM exists on a terminal ends at 130',
      () {
        final exits = <int>[];
        SignalRelay(
          windows: true,
          stdinIsTerminal: true,
          exitProcess: exits.add,
        ).handle(ProcessSignal.sigint);
        expect(exits, [130]);
      },
    );

    test('a closed stdin is not a terminal and does not throw', () {
      expect(stdinIsTerminal, returnsNormally);
    });
  });

  group('the Windows job', () {
    test('a job that cannot be created is logged and the launcher runs on', () {
      final log = <String>[];
      final WindowsJob? job = adoptJob(
        create: () => throw WindowsJobException('CreateJobObjectW'),
        log: log.add,
      );
      expect(job, isNull);
      expect(log.single, contains('CreateJobObjectW'));
      expect(log.single, contains('keep running'));
    });

    test('a failing disarm is logged and does not throw', () {
      final log = <String>[];
      disarmJob(
        () => throw WindowsJobException('SetInformationJobObject (disarm)'),
        log: log.add,
      );
      expect(log.single, contains('SetInformationJobObject (disarm)'));
      disarmJob(
        () => throw WindowsJobException('GetCurrentProcess (not exported)'),
        log: log.add,
      );
      expect(log, hasLength(2));
    });
  });

  group('missing files', () {
    test('the message names the file and the way out', () {
      final String message = missingFileMessage('kernel', '/x/app.dill');
      expect(message, contains('`/x/app.dill`'));
      expect(message, contains('launcher alone cannot run'));
      expect(message, contains('compile_mode = "exe"'));
    });
  });

  group('forwarded signals', () {
    test('SIGTERM, SIGHUP and SIGINT without a terminal', () {
      expect(forwardedSignals(stdinIsTerminal: false), [
        ProcessSignal.sigterm,
        ProcessSignal.sighup,
        ProcessSignal.sigint,
      ]);
    });

    test('SIGINT stays with the terminal, which signals the whole group', () {
      expect(forwardedSignals(stdinIsTerminal: true), [
        ProcessSignal.sigterm,
        ProcessSignal.sighup,
      ]);
    });
  });

  group('kernel_launcher config lookup (Windows path form)', () {
    test('yields .exe-stripped config name', () {
      final List<String> candidates = candidateConfigRlocations(
        r'C:\Users\runner\bin\create_probe_kernel.exe',
      ).toList();
      expect(
        candidates,
        contains('_main/create_probe_kernel.kernel_launcher.json'),
      );
    });

    test('yields .exe-retaining config name', () {
      final List<String> candidates = candidateConfigRlocations(
        r'C:\Users\runner\bin\create_probe_kernel.exe',
      ).toList();
      expect(
        candidates,
        contains('_main/create_probe_kernel.exe.kernel_launcher.json'),
      );
    });

    test('adjacent config finds existing .exe-stripped sidecar', () {
      final Directory tmp = Directory.systemTemp.createTempSync('kl_adjacent');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final exe = '${tmp.path}\\create_probe_kernel.exe';
      File('${tmp.path}\\create_probe_kernel.kernel_launcher.json')
          .writeAsStringSync('{}');
      final File? file = adjacentConfigFile(exe);
      expect(file, isNotNull);
      expect(file!.path, endsWith('create_probe_kernel.kernel_launcher.json'));
    });
  });

  group('deleteScratchQuietly', () {
    test('removes an existing scratch directory', () {
      final Directory tmp = Directory.systemTemp.createTempSync('kl_scratch');
      File('${tmp.path}/entry').writeAsStringSync('x');
      deleteScratchQuietly(tmp);
      expect(tmp.existsSync(), isFalse);
    });

    test('ignores a scratch directory that is already gone', () {
      final Directory parent = Directory.systemTemp.createTempSync(
        'kl_scratch_parent',
      );
      addTearDown(() => parent.deleteSync(recursive: true));
      final tmp = Directory('${parent.path}/scratch')..createSync();
      final sibling = File('${parent.path}/sibling')..writeAsStringSync('keep');
      tmp.deleteSync(recursive: true);
      expect(() => deleteScratchQuietly(tmp), returnsNormally);
      expect(tmp.existsSync(), isFalse, reason: 'the directory stays absent');
      expect(sibling.existsSync(), isTrue, reason: 'a sibling is untouched');
      expect(sibling.readAsStringSync(), 'keep');
    });
  });

  group(
    'the launcher binary',
    skip: Platform.isWindows ? 'POSIX signals' : null,
    () {
      late Directory tmp;
      late String launcher;

      setUp(() {
        tmp = Directory.systemTemp.createTempSync('kl_signal');
        addTearDown(() => tmp.deleteSync(recursive: true));
        final runfiles = Runfiles.create();
        final String built = runfiles.rlocation(
          Platform.environment['KERNEL_LAUNCHER_RLOCATION']!,
        );
        launcher = '${tmp.path}/launcher';
        File(built).copySync(launcher);
        Process.runSync('chmod', ['+x', launcher]);
        File('${tmp.path}/server.dart').writeAsStringSync(_serverSource);
        File('$launcher.kernel_launcher.json').writeAsStringSync(
          jsonEncode({
            'dart_exec': Platform.resolvedExecutable,
            'dill_exec': '${tmp.path}/server.dart',
          }),
        );
      });

      /// A launcher run: its output so far, and the first line it printed.
      Future<_Run> start([List<String>? command]) async {
        final List<String> argv = command ?? <String>[launcher];
        final Process launched = await Process.start(
          argv.first,
          argv.sublist(1),
        );
        addTearDown(launched.kill);
        final run = _Run(launched);
        await run.firstLine.timeout(const Duration(seconds: 60));
        return run;
      }

      Future<bool> portOpen(int port) async {
        try {
          final Socket socket = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
            timeout: const Duration(seconds: 2),
          );
          socket.destroy();
          return true;
        } on SocketException {
          return false;
        }
      }

      Future<void> expectGone(_Run run) async {
        expect(await portOpen(run.port), isFalse, reason: 'no orphan holds it');
        expect(
          Process.runSync('kill', ['-0', '${run.childPid}']).exitCode,
          isNot(0),
          reason: 'the VM process is gone',
        );
      }

      for (final MapEntry<ProcessSignal, int> entry in <ProcessSignal, int>{
        ProcessSignal.sigterm: 143,
        ProcessSignal.sighup: 129,
      }.entries) {
        test(
          '${entry.key} reaches the VM, frees its port and sets the status',
          () async {
            final _Run run = await start();
            expect(await portOpen(run.port), isTrue, reason: 'it serves');

            run.process.kill(entry.key);

            expect(
              await run.process.exitCode.timeout(const Duration(seconds: 30)),
              entry.value,
            );
            await expectGone(run);
          },
        );
      }

      test(
        'SIGINT without a terminal is forwarded and the VM finishes',
        () async {
          final _Run run = await start();

          run.process.kill(ProcessSignal.sigint);

          expect(
            await run.process.exitCode.timeout(const Duration(seconds: 30)),
            7,
            reason: "the VM's own exit status",
          );
          expect(await run.output, contains('clean'));
          await expectGone(run);
        },
      );

      test('a launcher copied without its kernel names the missing file', () {
        File('$launcher.kernel_launcher.json').writeAsStringSync(
          jsonEncode({
            'dart_exec': Platform.resolvedExecutable,
            'dill_exec': '${tmp.path}/gone.dill',
          }),
        );
        final ProcessResult result = Process.runSync(launcher, const []);
        expect(result.exitCode, 1);
        expect(result.stderr, contains('${tmp.path}/gone.dill'));
        expect(result.stderr, contains('launcher alone cannot run'));
      });

      test('a launcher copied without its config says so', () {
        File('$launcher.kernel_launcher.json').deleteSync();
        final ProcessResult result = Process.runSync(launcher, const []);
        expect(result.exitCode, 1);
        expect(result.stderr, contains('could not locate'));
        expect(result.stderr, contains('launcher alone cannot run'));
      });

      test('a launcher with a closed stdin starts and forwards', () async {
        final _Run run = await start([
          '/bin/sh',
          '-c',
          r'exec "$0" <&-',
          launcher,
        ]);

        run.process.kill();

        expect(
          await run.process.exitCode.timeout(const Duration(seconds: 30)),
          143,
        );
        await expectGone(run);
      });

      // `script` runs the launcher under a pty, as a shell does: stdin is a
      // terminal and the character ^C (0x03) becomes a SIGINT to the whole
      // foreground group, the launcher and the VM. The launcher must wait for
      // the VM's slow shutdown, not die at once.
      test(
        'Ctrl-C under a terminal: the launcher waits for the VM',
        skip: !Platform.isLinux || _scriptMissing()
            ? 'needs util-linux `script`'
            : null,
        () async {
          final _Run run = await start([
            'script',
            '-qfec',
            'trap : INT; $launcher; echo launcher_status=\$?',
            '/dev/null',
          ]);

          run.process.stdin.write('\x03');
          await run.process.stdin.flush();

          await run.process.exitCode.timeout(const Duration(seconds: 30));
          final String output = await run.output;
          expect(output, contains('clean'));
          expect(
            output,
            contains('launcher_status=7'),
            reason: "the launcher returns the VM's status after its shutdown",
          );
          expect(await run.output, contains('clean'));
          await expectGone(run);
        },
      );
    },
  );
}

/// Windows: the launcher is killed (`TerminateProcess`, as `bazel run` being
/// stopped does) and the VM it started must go with it, through the job object.
void _windowsLauncherTests() {
  final String? windowsOnly = Platform.isWindows ? null : 'Windows only';
  group('the launcher binary on Windows', skip: windowsOnly, () {
    late Directory tmp;
    late String launcher;

    void configure(String program) {
      File('${tmp.path}/program.dart').writeAsStringSync(program);
      File('$launcher.kernel_launcher.json').writeAsStringSync(
        jsonEncode({
          'dart_exec': Platform.resolvedExecutable,
          'dill_exec': '${tmp.path}/program.dart',
        }),
      );
    }

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('kl_win');
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } on FileSystemException {
          // A just-killed VM may still hold a handle for a moment.
        }
      });
      final String built = Runfiles.create().rlocation(
        Platform.environment['KERNEL_LAUNCHER_RLOCATION']!,
      );
      launcher = '${tmp.path}\\launcher.exe';
      File(built).copySync(launcher);
    });

    bool alive(int pid) {
      // The default table lists the image name, then the pid as its own token.
      final ProcessResult result = Process.runSync('tasklist', [
        '/FI',
        'PID eq $pid',
        '/NH',
      ]);
      return (result.stdout as String).split(RegExp(r'\s+')).contains('$pid');
    }

    test("the exit code of the program is the launcher's", () async {
      configure("import 'dart:io'; void main() => exit(3);");
      final ProcessResult result = await Process.run(launcher, const []);
      expect(result.exitCode, 3, reason: '${result.stderr}');
    });

    test('a deliberate background child survives a normal exit', () async {
      File('${tmp.path}\\sleeper.dart').writeAsStringSync(
        "import 'dart:io'; Future<void> main() async { await Future<void>.delayed(const Duration(minutes: 5)); exit(0); }",
      );
      final sleeper = '${tmp.path}/sleeper.dart';
      configure(
        "import 'dart:io';\n"
        'Future<void> main() async {\n'
        '  final p = await Process.start(Platform.resolvedExecutable, [r"$sleeper"], mode: ProcessStartMode.detached);\n'
        '  stdout.writeln(p.pid);\n'
        '  await stdout.flush();\n'
        '}\n',
      );
      final ProcessResult result = await Process.run(launcher, const []);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final int sleeperPid = int.parse((result.stdout as String).trim());
      addTearDown(
        () => Process.runSync('taskkill', ['/F', '/PID', '$sleeperPid']),
      );
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(
        alive(sleeperPid),
        isTrue,
        reason: 'the job let go on a normal exit',
      );
    });

    test('killing the launcher ends the VM it started', () async {
      configure(_serverSource);
      final Process launched = await Process.start(launcher, const []);
      addTearDown(launched.kill);
      final run = _Run(launched);
      await run.firstLine.timeout(const Duration(seconds: 60));
      final int vmPid = run.childPid;
      expect(alive(vmPid), isTrue, reason: 'the VM runs');

      launched.kill();
      await launched.exitCode.timeout(const Duration(seconds: 30));

      final DateTime deadline = DateTime.now().add(const Duration(seconds: 15));
      while (alive(vmPid) && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(alive(vmPid), isFalse, reason: 'no orphan outlives the launcher');
    });
  });
}

bool _scriptMissing() => Process.runSync('which', ['script']).exitCode != 0;

/// One launcher run: collects its output and reads the VM's pid and port.
class _Run {
  _Run(this.process) {
    process.stdout.transform(utf8.decoder).listen((String text) {
      _buffer.write(text);
      final String? line = _firstLine(_buffer.toString());
      if (line != null && !_first.isCompleted) _first.complete(line);
    });
  }

  final Process process;
  final StringBuffer _buffer = StringBuffer();
  final Completer<String> _first = Completer<String>();

  static String? _firstLine(String text) {
    final int end = text.indexOf('\n');
    return end < 0 ? null : text.substring(0, end).trim();
  }

  Future<String> get firstLine => _first.future;

  int get childPid => int.parse(_buffer.toString().split(RegExp(r'\s+'))[0]);

  int get port => int.parse(_buffer.toString().split(RegExp(r'\s+'))[1]);

  /// All the output, once the launcher has exited.
  Future<String> get output async {
    await process.exitCode;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    return _buffer.toString();
  }
}
