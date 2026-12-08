import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:runfiles/runfiles.dart';

import 'private_home.dart';
import 'test_runner_workspace.dart' as staging;
import 'windows_job.dart';

/// Runs a `dart_binary(compile_mode = "kernel", launcher = True)` kernel with
/// the Dart VM that compiled it.
///
/// The kernel runs as a file-form `dart` execution, which never touches HOME,
/// so the program keeps the caller's environment minus this ruleset's own
/// control variables: it starts with the complete filtered environment and
/// the parent excluded, so no `RULES_DART_*` variable reaches it while PATH,
/// HOME, the pub cache, credentials and the runfiles variables do; the
/// launcher itself writes nothing under HOME either.
///
/// When a kernel-mode binary sets `launcher = True`, `DefaultInfo.executable`
/// is a symlink to this native launcher and `<name>.kernel_launcher.json` sits
/// beside it (and in runfiles under `RULES_DART_KERNEL_CONFIG`). Rules that
/// consume `DartCompileInfo` directly still run the `.dill` on their own VM
/// without spawning this launcher, while
/// `bazel run` and generic `ctx.executable` consumers can invoke the target
/// as a standalone executable.
Future<void> main(List<String> args) async {
  // The watchers exist before anything else, so a signal that arrives while
  // the launcher finds its config and starts the VM is held and delivered to
  // it, never left to the default action.
  final relay = SignalRelay(stdinIsTerminal: stdinIsTerminal());
  Directory? scratch;
  relay.onEarlyInterrupt = () {
    final staged = scratch;
    if (staged != null) deleteScratchQuietly(staged);
  };
  final Map<String, String> env = Platform.environment;
  final String? runfilesDir = _findRunfilesDir(env);
  final String? manifestFile = _findManifestFile(env, runfilesDir);
  final Runfiles? runfiles = Runfiles.tryCreate();

  final Map<String, dynamic> config = _readConfig(runfiles);
  final String dart = _resolvePath(config, 'dart', 'dart_exec', runfiles);
  final String dill = _resolvePath(config, 'dill', 'dill_exec', runfiles);
  for (final (String what, String path) in [
    ('Dart VM', dart),
    ('kernel', dill),
  ]) {
    if (!File(path).existsSync()) {
      stderr.writeln(missingFileMessage(what, path));
      exit(1);
    }
  }

  final Directory cwd = Directory.current;
  if (manifestFile != null && cwd.parent.path.endsWith('.runfiles')) {
    final List<String> segments = cwd.uri.pathSegments
        .where((s) => s.isNotEmpty)
        .toList();
    final String? workspace = segments.isEmpty ? null : segments.last;
    if (workspace != null &&
        !staging.workspaceInPlace(
          manifest: manifestFile,
          workspace: workspace,
        )) {
      scratch = Directory(env['TEST_TMPDIR'] ?? Directory.systemTemp.path)
          .createTempSync('dart_binary.');
      staging.materializeWorkspace(
        manifest: File(manifestFile).readAsLinesSync(),
        workspace: workspace,
        into: scratch.path,
      );
    }
  }

  // The program keeps the caller's environment: a file-form execution never
  // touches HOME, while the program itself may need the caller's PATH, pub
  // cache or credentials. The map is the complete filtered environment and
  // the parent is excluded, so no `RULES_DART_*` control variable reaches
  // the child (Dart would otherwise merge the map over the parent). The
  // resolved runfiles locations still win over the inherited ones.
  final Map<String, String> childEnv = {
    ...withoutRulesDartControls(env),
    if (runfilesDir != null) 'RUNFILES_DIR': runfilesDir,
    if (manifestFile != null) 'RUNFILES_MANIFEST_FILE': manifestFile,
  };

  // On Windows the launcher cannot forward a kill to the VM, so the VM joins a
  // job that ends with the launcher, whatever ends it.
  final WindowsJob? job = Platform.isWindows ? adoptJob() : null;
  final Process vm = await Process.start(
    scratch == null ? dart : File(dart).absolute.path,
    [scratch == null ? dill : File(dill).absolute.path, ...args],
    workingDirectory: scratch?.path,
    environment: childEnv.isEmpty ? null : childEnv,
    includeParentEnvironment: false,
    mode: ProcessStartMode.inheritStdio,
  );
  final int status;
  try {
    status = await relay.wait(vm);
    // A VM the relay had to kill after the grace keeps the job armed, so what
    // it started dies with the launcher; after a normal end the job lets go.
    if (job != null && !relay.killedVm) disarmJob(job.disarm);
  } finally {
    if (scratch != null && !env.containsKey('TEST_TMPDIR')) {
      deleteScratchQuietly(scratch);
    }
  }

  // `exit` ends the process without unwinding, so it comes after the cleanup.
  exit(status);
}

void _stderrLine(String line) => stderr.writeln('kernel_launcher: $line');

/// Puts the launcher in a kill-on-close job; a failure is reported, not hidden:
/// the program still runs, but ending the launcher may leave the VM behind.
/// [create] and [log] are replaced by tests.
WindowsJob? adoptJob({
  WindowsJob Function() create = WindowsJob.adoptCurrentProcess,
  void Function(String) log = _stderrLine,
}) {
  try {
    return create();
  } on WindowsJobException catch (e) {
    log('$e; the VM will keep running if the launcher is killed');
  }
  return null;
}

/// Lets the job go after the VM ended normally. The program has run and its
/// exit status is what the caller waits for, so a failure here is reported and
/// never replaces that status. [disarm] and [log] are replaced by tests.
void disarmJob(
  void Function() disarm, {
  void Function(String) log = _stderrLine,
}) {
  try {
    disarm();
  } on WindowsJobException catch (e) {
    log('$e; processes the program left running may end with the launcher');
  }
}

const _notRelocatable =
    'A kernel `dart_binary` is the launcher plus its `.dill`, its '
    '`.kernel_launcher.json` and the Dart SDK, found beside it or in its '
    'runfiles, so the launcher alone cannot run. Package a `-c opt` build, '
    'or a binary with `compile_mode = "exe"`.';

/// The message for a file the launcher needs and cannot find: it names the
/// file and says why copying the launcher alone does not work.
String missingFileMessage(String what, String path) =>
    'kernel_launcher: the $what `$path` does not exist. $_notRelocatable';

/// Whether fd 0 is a terminal. A launcher started with a closed stdin
/// (`<&-`) has no fd 0 to ask; that is not a terminal.
bool stdinIsTerminal() {
  try {
    return stdin.hasTerminal;
  } on StdinException {
    return false;
  }
}

/// Passes the signals that ask a process to stop on to the VM and waits for it.
///
/// The launcher is the process a supervisor sees: `bazel run`, `ibazel`,
/// `timeout`, `docker stop` and a shell's job control signal it, not the VM it
/// started. Without forwarding, the launcher would die (or ignore the signal)
/// and leave the VM running, still holding its port. SIGTERM and SIGHUP are
/// always forwarded. SIGINT is always watched, so the launcher never dies of
/// it and always waits for the VM and returns its status; it is forwarded
/// unless stdin is a terminal, where Ctrl-C already reached the whole
/// foreground process group, VM included, and a second SIGINT would cut a
/// clean shutdown short.
///
/// Windows has no such signals. A console Ctrl-C or Ctrl-Break reaches every
/// process attached to the console, the VM included, so the launcher watches it
/// (it does not die of it) and returns the VM's status; if the VM is still
/// running [interruptGrace] later (it was started in another console group and
/// never saw the event), the launcher ends it. Ending the launcher itself
/// (`taskkill`, `bazel run` being stopped) ends the VM through the job object
/// of `windows_job.dart`.
class SignalRelay {
  /// Starts watching the signals; call before the child starts.
  SignalRelay({
    required this.stdinIsTerminal,
    this.exitProcess = exit,
    bool? windows,
    this.interruptGrace = const Duration(seconds: 10),
  }) {
    _windows = windows ?? Platform.isWindows;
    // Dart reports Ctrl-C and Ctrl-Break as SIGINT on Windows, and nothing else.
    final List<ProcessSignal> signals = _windows
        ? const <ProcessSignal>[ProcessSignal.sigint]
        : watchedSignals;
    for (final signal in signals) {
      _subscriptions.add(signal.watch().listen(handle));
    }
  }

  /// Whether stdin is a terminal, which decides whether SIGINT is forwarded.
  final bool stdinIsTerminal;

  /// Ends the process; a test replaces it.
  final void Function(int) exitProcess;

  /// On Windows, how long the VM has to end after a console interrupt before
  /// the launcher ends it.
  final Duration interruptGrace;

  late final bool _windows;
  Timer? _grace;
  bool _killedVm = false;

  /// Whether the relay had to end the VM itself (it outlived a console
  /// interrupt), so the VM's own children are not to be let go of.
  bool get killedVm => _killedVm;

  void _killVm(Process vm) {
    _killedVm = true;
    vm.kill();
  }

  /// What to undo (the staged workspace) before an interrupt ends a launcher
  /// that has not started its VM.
  void Function()? onEarlyInterrupt;

  final _subscriptions = <StreamSubscription<ProcessSignal>>[];
  final _pending = <ProcessSignal>[];
  Process? _child;

  /// Handles [signal]: forwards it to the child, or holds it until there is one.
  void handle(ProcessSignal signal) {
    final Process? child = _child;
    if (_windows) {
      _handleOnWindows(signal, child);
      return;
    }

    // Ctrl-C on a terminal reaches the launcher and, once there is one, the
    // VM. Before the VM exists nothing else will act on it: the user wanted
    // the run stopped, so stop, as a shell reports an interrupt.
    if (child == null && signal == ProcessSignal.sigint && stdinIsTerminal) {
      onEarlyInterrupt?.call();
      exitProcess(130);
      return;
    }
    if (!forwardedSignals(stdinIsTerminal: stdinIsTerminal).contains(signal)) {
      return;
    }
    if (child == null) {
      _pending.add(signal);
    } else {
      child.kill(signal);
    }
  }

  void _handleOnWindows(ProcessSignal signal, Process? child) {
    if (signal != ProcessSignal.sigint) return;
    if (child == null) {
      if (stdinIsTerminal) {
        onEarlyInterrupt?.call();
        exitProcess(130);
      } else {
        _pending.add(signal);
      }
      return;
    }
    // A second interrupt means the user wants it over now.
    if (_grace != null) {
      _grace!.cancel();
      _killVm(child);
      return;
    }
    _grace = Timer(interruptGrace, () => _killVm(child));
  }

  /// Delivers what arrived before the start, then waits for [vm] and returns
  /// the launcher's exit status.
  Future<int> wait(Process vm) async {
    _child = vm;
    if (_windows) {
      if (_pending.isNotEmpty) {
        _grace = Timer(interruptGrace, () => _killVm(vm));
      }
    } else {
      _pending.forEach(vm.kill);
    }
    _pending.clear();
    try {
      return exitStatus(await vm.exitCode);
    } finally {
      _grace?.cancel();
      for (final StreamSubscription<ProcessSignal> subscription
          in _subscriptions) {
        await subscription.cancel();
      }
    }
  }
}

/// The signals the launcher watches: it handles them itself instead of dying.
const List<ProcessSignal> watchedSignals = <ProcessSignal>[
  ProcessSignal.sigterm,
  ProcessSignal.sighup,
  ProcessSignal.sigint,
];

/// The signals the launcher passes on to the VM.
List<ProcessSignal> forwardedSignals({required bool stdinIsTerminal}) =>
    <ProcessSignal>[
      ProcessSignal.sigterm,
      ProcessSignal.sighup,
      if (!stdinIsTerminal) ProcessSignal.sigint,
    ];

/// The launcher's exit status for a child's [exitCode].
///
/// A child killed by signal N reports `-N`; the launcher exits `128 + N`, as a
/// shell reports it, so a supervisor sees why the program ended.
int exitStatus(int exitCode) => exitCode < 0 ? 128 - exitCode : exitCode;

/// Deletes a scratch directory the launcher no longer needs, ignoring failure.
///
/// Scratch cleanup is best-effort: the run's result no longer depends on these
/// files, so a failure to remove one must not fail the run or mask its exit
/// code. Only filesystem failures are ignored; anything else is a programming
/// error and propagates.
void deleteScratchQuietly(FileSystemEntity entity) =>
    staging.deleteScratchQuietly(entity);

String? _findRunfilesDir(Map<String, String> env) {
  final String? fromEnv = env['RUNFILES_DIR'];
  if (fromEnv != null &&
      fromEnv.isNotEmpty &&
      Directory(fromEnv).existsSync()) {
    return Directory(fromEnv).resolveSymbolicLinksSync();
  }
  final String exe = Platform.executable;
  for (final candidate in ['$exe.runfiles', '$exe.exe.runfiles']) {
    if (Directory(candidate).existsSync()) {
      return Directory(candidate).resolveSymbolicLinksSync();
    }
  }
  return null;
}

String? _findManifestFile(Map<String, String> env, String? runfilesDir) {
  final String? fromEnv = env['RUNFILES_MANIFEST_FILE'];
  if (fromEnv != null && fromEnv.isNotEmpty && File(fromEnv).existsSync()) {
    return File(fromEnv).absolute.path;
  }
  final String? rawDir = env['RUNFILES_DIR'];
  final String exe = Platform.executable;
  for (final candidate in [
    if (rawDir != null && rawDir.isNotEmpty) ...[
      '$rawDir/MANIFEST',
      '${rawDir}_manifest',
    ],
    if (runfilesDir != null) ...[
      '$runfilesDir/MANIFEST',
      '${runfilesDir}_manifest',
    ],
    '$exe.runfiles_manifest',
    '$exe.exe.runfiles_manifest',
    '$exe.runfiles/MANIFEST',
    '$exe.exe.runfiles/MANIFEST',
  ]) {
    if (File(candidate).existsSync()) {
      return File(candidate).absolute.path;
    }
  }
  return null;
}

Map<String, dynamic> _readConfig(Runfiles? runfiles) {
  final File? adjacent = _adjacentConfigFile();
  if (adjacent != null && adjacent.existsSync()) {
    return jsonDecode(adjacent.readAsStringSync()) as Map<String, dynamic>;
  }

  final String? key = Platform.environment['RULES_DART_KERNEL_CONFIG'];
  if (key != null && key.isNotEmpty && runfiles != null) {
    final String? path = runfiles.tryRlocation(key);
    final File? file = path == null ? null : File(path);
    if (file != null && file.existsSync()) {
      return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    }
  }

  if (runfiles != null) {
    for (final String candidate in _candidateConfigRlocations(
      Platform.executable,
    )) {
      final String? path = runfiles.tryRlocation(candidate);
      final File? file = path == null ? null : File(path);
      if (file != null && file.existsSync()) {
        return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      }
    }
  }

  stderr.writeln(
    'kernel_launcher: could not locate .kernel_launcher.json config for '
    '${Platform.executable}. $_notRelocatable',
  );
  exit(1);
}

File? adjacentConfigFile([String? executable]) {
  final String exe = (executable == null || executable.isEmpty)
      ? Platform.executable
      : executable;
  if (exe.isEmpty) return null;
  // On Windows the launcher is invoked as `<name>.exe` while its sidecar
  // config is written as `<name>.kernel_launcher.json` (no `.exe`). Accept
  // either spelling so a config placed next to the executable is found
  // regardless of which form was used.
  final candidates = <String>[exe];
  if (exe.toLowerCase().endsWith('.exe')) {
    candidates.add(exe.substring(0, exe.length - 4));
  } else {
    candidates.add('$exe.exe');
  }
  for (final candidate in candidates) {
    final file = File('$candidate.kernel_launcher.json');
    if (file.existsSync()) return file;
  }
  // Default to the `.exe`-stripped form, matching what Bazel writes.
  var stripped = exe;
  if (stripped.toLowerCase().endsWith('.exe')) {
    stripped = stripped.substring(0, stripped.length - 4);
  }
  return File('$stripped.kernel_launcher.json');
}

Iterable<String> candidateConfigRlocations(String exe) sync* {
  if (exe.isEmpty) return;
  // Normalize Windows separators so the path matching below works on every
  // host. Bazel may record the config under either the `.exe`-stripped name
  // (what it writes) or the executable's full name, so try both forms.
  final String normalized = exe.replaceAll(r'\', '/');
  final bases = <String>{normalized};
  if (normalized.toLowerCase().endsWith('.exe')) {
    bases.add(normalized.substring(0, normalized.length - 4));
  } else {
    bases.add('$normalized.exe');
  }

  final String? workspace = Platform.environment['TEST_WORKSPACE'];
  for (final base in bases) {
    final int runfilesIdx = base.lastIndexOf('.runfiles/');
    if (runfilesIdx >= 0) {
      final String rel = base.substring(runfilesIdx + '.runfiles/'.length);
      yield '$rel.kernel_launcher.json';
    }
    const binExternal = '/bin/external/';
    final int binExtIdx = base.lastIndexOf(binExternal);
    if (binExtIdx >= 0) {
      final String rel = base.substring(binExtIdx + binExternal.length);
      yield '$rel.kernel_launcher.json';
    } else {
      const bin = '/bin/';
      final int binIdx = base.lastIndexOf(bin);
      if (binIdx >= 0) {
        final String rel = base.substring(binIdx + bin.length);
        if (workspace != null && workspace.isNotEmpty) {
          yield '$workspace/$rel.kernel_launcher.json';
        }
        yield '_main/$rel.kernel_launcher.json';
      }
    }
    if (!base.startsWith('/')) {
      if (workspace != null && workspace.isNotEmpty) {
        yield '$workspace/$base.kernel_launcher.json';
      }
      yield '_main/$base.kernel_launcher.json';
    }
  }
}

String _resolvePath(
  Map<String, dynamic> config,
  String rlocationKey,
  String execKey,
  Runfiles? runfiles,
) {
  final rloc = config[rlocationKey] as String?;
  if (runfiles != null && rloc != null) {
    final String? resolved = runfiles.tryRlocation(rloc);
    if (resolved != null && File(resolved).existsSync()) {
      return resolved;
    }
  }
  final execPath = config[execKey] as String?;
  if (execPath != null && File(execPath).existsSync()) {
    return execPath;
  }
  final String? last = runfiles == null || rloc == null
      ? null
      : runfiles.tryRlocation(rloc);
  if (last != null) return last;
  // A recorded path that is not there: the caller names the missing file.
  if (execPath != null) return execPath;
  stderr.writeln('kernel_launcher: could not resolve $rlocationKey');
  exit(1);
}

// Private aliases retained for internal callers and older tests.
File? _adjacentConfigFile([String? executable]) =>
    adjacentConfigFile(executable);

Iterable<String> _candidateConfigRlocations(String exe) sync* {
  yield* candidateConfigRlocations(exe);
}
