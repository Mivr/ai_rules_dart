import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:runfiles/runfiles.dart';

import 'private_home.dart';
import 'test_runner_workspace.dart' as staging;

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
  final Map<String, String> env = Platform.environment;
  final String? runfilesDir = _findRunfilesDir(env);
  final String? manifestFile = _findManifestFile(env, runfilesDir);
  Runfiles? runfiles;
  try {
    runfiles = Runfiles.create();
  } on StateError {
    runfiles = null;
  }

  final Map<String, dynamic> config = _readConfig(runfiles);
  final String dart = _resolvePath(config, 'dart', 'dart_exec', runfiles);
  final String dill = _resolvePath(config, 'dill', 'dill_exec', runfiles);

  Directory? scratch;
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
    status = await waitForwardingSignals(vm);
  } finally {
    if (scratch != null && !env.containsKey('TEST_TMPDIR')) {
      deleteScratchQuietly(scratch);
    }
  }

  // `exit` ends the process without unwinding, so it comes after the cleanup.
  exit(status);
}

/// Waits for [vm] and returns the launcher's exit status, forwarding the
/// signals that ask a process to stop.
///
/// The launcher is the process a supervisor sees: `bazel run`, `ibazel`,
/// `timeout`, `docker stop` and a shell's job control signal it, not the VM it
/// started. Without forwarding, the launcher would die (or ignore the signal)
/// and leave the VM running, still holding its port. SIGTERM and SIGHUP are
/// always forwarded. SIGINT is forwarded unless stdin is a terminal: Ctrl-C
/// there reaches the whole foreground process group, VM included, and a second
/// SIGINT would cut a clean shutdown short. Windows has no such signals to
/// forward: a console Ctrl-C reaches every process attached to the console,
/// and the launcher exits with the VM's status.
Future<int> waitForwardingSignals(Process vm) async {
  final subscriptions = <StreamSubscription<ProcessSignal>>[];
  if (!Platform.isWindows) {
    for (final ProcessSignal signal in forwardedSignals(
      stdinIsTerminal: stdin.hasTerminal,
    )) {
      subscriptions.add(signal.watch().listen(vm.kill));
    }
  }
  try {
    return exitStatus(await vm.exitCode);
  } finally {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
  }
}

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
    try {
      final file = File(runfiles.rlocation(key));
      if (file.existsSync()) {
        return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      }
    } on StateError {
      // Fall through to executable-derived candidates.
    }
  }

  if (runfiles != null) {
    for (final String candidate in _candidateConfigRlocations(
      Platform.executable,
    )) {
      try {
        final file = File(runfiles.rlocation(candidate));
        if (file.existsSync()) {
          return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        }
      } on StateError {
        // Try next candidate.
      }
    }
  }

  stderr.writeln(
    'kernel_launcher: could not locate .kernel_launcher.json config for '
    '${Platform.executable}',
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
    try {
      final String resolved = runfiles.rlocation(rloc);
      if (File(resolved).existsSync()) {
        return resolved;
      }
    } on StateError {
      // Fall back to execroot path when outside runfiles.
    }
  }
  final execPath = config[execKey] as String?;
  if (execPath != null && File(execPath).existsSync()) {
    return execPath;
  }
  if (runfiles != null && rloc != null) {
    return runfiles.rlocation(rloc);
  }
  stderr.writeln('kernel_launcher: could not resolve $rlocationKey');
  exit(1);
}

// Private aliases retained for internal callers and older tests.
File? _adjacentConfigFile([String? executable]) =>
    adjacentConfigFile(executable);

Iterable<String> _candidateConfigRlocations(String exe) sync* {
  yield* candidateConfigRlocations(exe);
}
