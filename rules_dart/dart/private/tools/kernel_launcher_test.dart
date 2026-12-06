import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';

import 'kernel_launcher.dart'
    show
        adjacentConfigFile,
        candidateConfigRlocations,
        deleteScratchQuietly,
        exitStatus,
        forwardedSignals;

/// The program the launcher starts in the signal tests: it binds a port,
/// prints `<pid> <port>` and waits until it is killed.
const _serverSource = r'''
import 'dart:io';

Future<void> main() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  stdout.writeln('${pid} ${server.port}');
  await stdout.flush();
  await Future<void>.delayed(const Duration(minutes: 5));
}
''';

void main() {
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

      /// Starts the launcher and returns it with its child's pid and port.
      Future<(Process, int, int)> start() async {
        final Process launched = await Process.start(
          launcher,
          const <String>[],
        );
        addTearDown(launched.kill);
        final String first = await launched.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 60));
        final List<String> fields = first.split(' ');
        return (launched, int.parse(fields[0]), int.parse(fields[1]));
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

      for (final MapEntry<ProcessSignal, int> entry in <ProcessSignal, int>{
        ProcessSignal.sigterm: 143,
        ProcessSignal.sighup: 129,
        ProcessSignal.sigint: 130,
      }.entries) {
        test(
          '${entry.key} reaches the VM, frees its port and sets the status',
          () async {
            final (Process launched, int childPid, int port) = await start();
            expect(await portOpen(port), isTrue, reason: 'the child serves');

            launched.kill(entry.key);
            final int status = await launched.exitCode.timeout(
              const Duration(seconds: 30),
            );

            expect(status, entry.value);
            expect(await portOpen(port), isFalse, reason: 'no orphan holds it');
            expect(
              Process.runSync('kill', ['-0', '$childPid']).exitCode,
              isNot(0),
              reason: 'the VM process is gone',
            );
          },
        );
      }
    },
  );
}
