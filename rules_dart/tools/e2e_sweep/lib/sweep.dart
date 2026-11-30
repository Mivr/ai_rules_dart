/// The e2e sweep: every e2e workspace of both modules, run through the
/// repository's own spec runner, and one table of the results.
library;

import 'dart:async';
import 'dart:io';

/// How one workspace ended.
enum Outcome {
  /// The runner exited 0.
  passed('PASS'),

  /// The runner exited non-zero, timed out, or the workspace has no spec.
  failed('FAIL'),

  /// The host cannot run it; [SweepResult.note] says why.
  skipped('SKIP'),

  /// The workspace needs a step first that the sweep does not take (a
  /// [Prerequisite] whose output is missing); [SweepResult.note] names it.
  needsStep('NEEDS'),

  /// A directory under `e2e/` that is not a Bazel workspace.
  helper('HELPER');

  const Outcome(this.label);

  /// The word the table prints.
  final String label;
}

/// One row of the table.
final class SweepResult {
  /// Creates a row.
  const SweepResult({
    required this.module,
    required this.name,
    required this.outcome,
    required this.seconds,
    required this.note,
    this.inCi = true,
  });

  /// `rules_dart` or `rules_flutter`.
  final String module;

  /// The directory name under `<module>/e2e/`.
  final String name;

  /// How it ended.
  final Outcome outcome;

  /// Wall time of the run, 0 when it did not run.
  final int seconds;

  /// A skip reason, or the first useful line of a failure's log.
  final String note;

  /// Whether a workflow names the workspace. A workspace no workflow names
  /// is a gap: CI never runs it.
  final bool inCi;
}

/// One directory under `<module>/e2e/`.
final class Workspace {
  /// Creates a workspace.
  const Workspace(this.module, this.name, this.path);

  /// `rules_dart` or `rules_flutter`.
  final String module;

  /// The directory name.
  final String name;

  /// Absolute path.
  final String path;

  /// Whether the directory is a Bazel workspace.
  bool get isWorkspace => File('$path/MODULE.bazel').existsSync();

  /// Whether the workspace carries a spec for the runner.
  bool get hasSpec => File('$path/e2e.yaml').existsSync();

  /// `<module>/<name>`, the key of [hostSkips] and `--only`.
  String get id => '$module/$name';
}

/// Whether one of the workflow texts in [workflows] (file name to content)
/// of [module]'s family (`dart-*` or `flutter-*`) names `e2e/<name>`.
bool namedInWorkflows(Map<String, String> workflows, Workspace ws) {
  final family = ws.module == 'rules_dart' ? 'dart-' : 'flutter-';
  final pattern = RegExp('e2e/${RegExp.escape(ws.name)}(?![A-Za-z0-9_])');
  return workflows.entries.any(
    (e) => e.key.startsWith(family) && pattern.hasMatch(e.value),
  );
}

/// The workflow files under [dir], by file name; empty when there are none.
Map<String, String> readWorkflows(String dir) {
  final d = Directory(dir);
  if (!d.existsSync()) return const {};
  return {
    for (final f in d.listSync().whereType<File>())
      if (f.path.endsWith('.yaml') || f.path.endsWith('.yml'))
        f.uri.pathSegments.last: f.readAsStringSync(),
  };
}

/// Workspaces that cannot run on a Linux x86_64 host with no device, and why.
///
/// The key is `<module>/<name>`. `--include-unrunnable` runs them anyway.
const Map<String, String> hostSkips = {
  'rules_flutter/drive_ios': 'iOS simulator: needs macOS and Xcode',
  'rules_flutter/integration_ios': 'iOS simulator: needs macOS and Xcode',
  'rules_flutter/ios_example': 'iOS: no Apple toolchain on Linux',
  'rules_flutter/ios_framework': 'iOS xcframeworks: needs macOS and Xcode',
  'rules_flutter/macos_example': 'macOS: its tests are skipped on Linux',
  'rules_flutter/multi_window_example':
      'macOS app: no Apple toolchain on Linux',
  'rules_flutter/windows_example': 'Windows: its tests are skipped on Linux',
  'rules_flutter/plugin_example':
      'Linux runner: the desktop sysroot lacks X11/Xlib.h (GTK headers)',
  'rules_flutter/stock_dev_loop': 'dev-loop workspace with no spec (build //... passes by hand); its checks need a device',
};

/// A step a workspace needs before its spec can run, which the sweep does not
/// take itself (it writes into the checkout, with a stock tool of the app's
/// line).
final class Prerequisite {
  /// Creates a prerequisite.
  const Prerequisite({
    required this.step,
    required this.output,
    required this.how,
  });

  /// The step, as the row's note names it: `flutter pub get`.
  final String step;

  /// A file the step writes, relative to the workspace: the step has run when
  /// it exists.
  final String output;

  /// How to take the step, for the note.
  final String how;
}

/// What this host runs of one workspace, when that is not its whole spec.
final class HostPlan {
  /// Creates a plan.
  const HostPlan({this.commands = const [], this.needs});

  /// The names of the spec's commands this host runs (the runner's
  /// `--command`, in the spec's order); empty runs every command.
  final List<String> commands;

  /// A step the workspace needs first, or null.
  final Prerequisite? needs;
}

/// What a Linux x86_64 host with no device runs of the workspaces it can run
/// only in part, or only after a step. The key is `<module>/<name>`; a
/// workspace that is not here runs its whole spec (or is in [hostSkips]).
///
/// The commands are those the Linux CI jobs pass the runner for the same
/// workspace (`--command=...` in the module's workflow).
const Map<String, HostPlan> linuxPlans = {
  // Its builds for the simulator and a device need macOS; the analyses, the
  // Dart program and the stale-model refusal run here.
  'rules_flutter/ios_pods': HostPlan(
    commands: [
      'the app and every pod analyse on Linux',
      'the device apps analyse on Linux, in release',
      'the device apps analyse on Linux, in profile',
      "the app's Dart program compiles on Linux, in release",
      "the app's Dart program compiles on Linux, in profile",
      'Flutter 3.50.1, the app and every pod analyse on Linux',
      'Flutter 3.50.1, the device apps analyse on Linux, in release',
      'Flutter 3.50.1, the device apps analyse on Linux, in profile',
      "Flutter 3.50.1, the app's Dart program compiles on Linux, in release",
      "Flutter 3.50.1, the app's Dart program compiles on Linux, in profile",
      'a model written for another version of a plugin is refused',
    ],
  ),
  // Its builds for the simulator and a device need macOS; the analyses and
  // the refusals of the path plugin run here.
  'rules_flutter/ios_path_plugin': HostPlan(
    commands: [
      'the app and every pod analyse on Linux',
      'the device app analyses on Linux, in release',
      'the device app analyses on Linux, in profile',
      'Flutter 3.50.1, the app and every pod analyse on Linux',
      'Flutter 3.50.1, the device app analyses on Linux, in release',
      'Flutter 3.50.1, the device app analyses on Linux, in profile',
      'a pod whose podspec adds Info.plist entries is refused',
      'a path pod whose podspec has a prepare_command is refused',
      'a file added to the path plugin without a new pin is refused',
      'a model that lists a file the path plugin does not have is refused',
      'a plugin from git is refused',
      'a plugin outside the workspace is refused',
      'the pin tool still builds while the model is refused',
    ],
  ),
  // The analyses with a macOS execution platform, the tests, the wildcard
  // build and the refusals run here; the simulator builds and the refusals
  // "on a Mac" need macOS.
  'rules_flutter/ios_lock_refusals': HostPlan(
    commands: [
      'the apps without plugins analyse with a macOS execution platform',
      'the tests analyse with a macOS execution platform',
      'the tests pass on this host',
      'a wildcard build of the workspace with the README example succeeds on this host',
      "a macOS build of firebase_core is refused where it reaches the plugin's macOS side",
      "an iOS app with firebase_core is refused where it reaches the plugin's iOS side",
      "an iOS app with flutter_inappwebview_ios is refused where it reaches the plugin's iOS side",
      'Flutter 3.50.1, the tests pass on this host',
      'Flutter 3.50.1, the apps without plugins analyse with a macOS execution platform',
      'Flutter 3.50.1, the tests analyse with a macOS execution platform',
      "Flutter 3.50.1, a macOS build of firebase_core is refused where it reaches the plugin's macOS side",
      "Flutter 3.50.1, an iOS app with firebase_core is refused where it reaches the plugin's iOS side",
      "Flutter 3.50.1, an iOS app with flutter_inappwebview_ios is refused where it reaches the plugin's iOS side",
    ],
  ),
  'rules_flutter/apple_pin': HostPlan(
    needs: Prerequisite(
      step: 'flutter pub get',
      output: 'ios/Flutter/Generated.xcconfig',
      how:
          'the Podfile reads what it writes: run `flutter pub get '
          '--enforce-lockfile` in the workspace with the stock Flutter of its '
          'line, then sweep it again (the pin needs Docker or Ruby)',
    ),
  ),
};

/// The runner arguments of [plan] after the workspace and client: one
/// `--command=<name>` per command, none when it runs every command.
List<String> planArguments(HostPlan? plan) => [
  for (final name in plan?.commands ?? const <String>[]) '--command=$name',
];

/// The note of a row whose [plan] needs a step that has not run in the
/// workspace at [path], or null when it can run.
String? missingStep(HostPlan? plan, String path) {
  final needs = plan?.needs;
  if (needs == null || File('$path/${needs.output}').existsSync()) return null;
  return 'needs ${needs.step} first (no ${needs.output}): ${needs.how}';
}

/// The commands' part of a passing row's note: empty when the plan runs the
/// whole spec.
String planNote(HostPlan? plan) {
  final n = plan?.commands.length ?? 0;
  return n == 0 ? '' : 'the $n commands this host runs';
}

/// Workspaces whose check is a script that runs Bazel itself, not a spec.
///
/// The script runs in the workspace directory with `BAZEL` set to the client;
/// it needs the git checkout (it archives `HEAD`), so the runner's staged
/// copy would not do.
const Map<String, List<String>> scriptWorkspaces = {
  'rules_dart/run_home': ['./run_home_test.sh'],
  'rules_flutter/run_home': ['./run_home_test.sh'],
};

/// The modules and where each one's runner is built.
const List<({String module, String runnerTarget})> modules = [
  (module: 'rules_dart', runnerTarget: '//e2e_runner:e2e_runner'),
  (module: 'rules_flutter', runnerTarget: '//tools/e2e_runner:e2e_runner'),
];

/// The workspaces of [module] under [repoRoot], sorted by name.
List<Workspace> discover(String repoRoot, String module) {
  final dir = Directory('$repoRoot/$module/e2e');
  if (!dir.existsSync()) return const [];
  final found = <Workspace>[
    for (final entry in dir.listSync(followLinks: false))
      if (entry is Directory)
        Workspace(
          module,
          entry.uri.pathSegments.reversed.skip(1).first,
          entry.path,
        ),
  ]..sort((a, b) => a.name.compareTo(b.name));
  return found;
}

/// The first line of [log] worth showing in the table: the runner's own
/// complaint, else the first Bazel `ERROR:` line, else the last line.
String failureNote(String log) {
  final lines = log
      .split('\n')
      .map((l) => l.trimRight())
      .where((l) => l.isNotEmpty)
      .toList();
  if (lines.isEmpty) return 'no output';
  String? pick(bool Function(String) test) {
    for (final line in lines) {
      if (test(line)) return line;
    }
    return null;
  }

  final spec = pick((l) => l.startsWith('spec ') && l.contains('command "'));
  final error = pick((l) => l.contains('ERROR:') || l.startsWith('Error'));
  var note = spec ?? error ?? lines.last;
  final base = RegExp(r'^spec \S+/e2e\.yaml: ');
  note = note.replaceFirst(base, '');
  return note.length > 160 ? '${note.substring(0, 157)}...' : note;
}

/// The table as Markdown, rows in [results]' order, with the counts below it.
String renderTable(List<SweepResult> results) {
  final out = StringBuffer()
    ..writeln('| Workspace | Result | Seconds | In CI | Note |')
    ..writeln('|---|---|---:|:-:|---|');
  for (final r in results) {
    final note = r.note.replaceAll('|', r'\|');
    out.writeln(
      '| ${r.module}/${r.name} | ${r.outcome.label} | ${r.seconds} | '
      '${r.outcome == Outcome.helper ? '' : (r.inCi ? 'yes' : 'NO')} | $note |',
    );
  }
  out
    ..writeln()
    ..writeln(renderCounts(results));
  return out.toString();
}

/// One line of counts per outcome.
String renderCounts(List<SweepResult> results) {
  int count(Outcome o) => results.where((r) => r.outcome == o).length;
  return 'Total ${results.length}: '
      '${count(Outcome.passed)} passed, '
      '${count(Outcome.failed)} failed, '
      '${count(Outcome.skipped)} cannot run on this host, '
      '${count(Outcome.needsStep)} need a step first, '
      '${count(Outcome.helper)} not workspaces; '
      '${results.where((r) => r.outcome != Outcome.helper && !r.inCi).length} '
      'workspaces no workflow names.';
}

/// What a sweep needs from its caller.
final class SweepConfig {
  /// Creates a config.
  const SweepConfig({
    required this.repoRoot,
    required this.client,
    required this.jobs,
    required this.logDir,
    required this.timeout,
    required this.only,
    required this.includeUnrunnable,
  });

  /// The repository root, holding `rules_dart/` and `rules_flutter/`.
  final String repoRoot;

  /// The Bazel client: `bazel`, or a wrapper such as `rdf-bazel`.
  final String client;

  /// Workspaces running at once.
  final int jobs;

  /// Where each workspace's log goes.
  final String logDir;

  /// The longest one workspace may run.
  final Duration timeout;

  /// When non-empty, only `<module>/<name>` ids matching one of these.
  final List<Pattern> only;

  /// Whether to run [hostSkips] too, and every workspace of [linuxPlans]
  /// whole.
  final bool includeUnrunnable;
}

/// Runs [executable] and returns its exit code and output.
///
/// A Bazel client may leave a server running that holds the pipes open, so
/// the streams are given a few seconds after the exit and then dropped.
Future<({int code, String out})> _capture(
  String executable,
  List<String> args,
  String cwd,
) async {
  final process = await Process.start(executable, args, workingDirectory: cwd);
  final buffer = StringBuffer();
  final streams = Future.wait([
    process.stdout
        .transform(const SystemEncoding().decoder)
        .forEach(buffer.write),
    process.stderr
        .transform(const SystemEncoding().decoder)
        .forEach(buffer.write),
  ]);
  final code = await process.exitCode;
  await streams.timeout(const Duration(seconds: 5), onTimeout: () => const []);
  return (code: code, out: buffer.toString());
}

/// Builds each module's runner with the client and returns its executable.
///
/// Returns null, after printing why, when a build fails.
Future<Map<String, String>?> buildRunners(SweepConfig config) async {
  final runners = <String, String>{};
  for (final m in modules) {
    final cwd = m.module == 'rules_dart'
        ? '${config.repoRoot}/rules_dart/tools'
        : '${config.repoRoot}/rules_flutter';
    final build = await _capture(config.client, ['build', m.runnerTarget], cwd);
    if (build.code != 0) {
      stderr
        ..writeln('building ${m.runnerTarget} in $cwd failed:')
        ..writeln(build.out);
      return null;
    }
    // The convenience link, not `info bazel-bin`: the runner is built under a
    // transition, so its output is not in the plain configuration's directory.
    final package = m.runnerTarget.substring(2).split(':').first;
    runners[m.module] = '$cwd/bazel-bin/$package/e2e_runner';
  }
  return runners;
}

/// Runs every selected workspace and returns the rows in module and name
/// order. [runners] maps a module to its built runner.
Future<List<SweepResult>> runSweep(
  SweepConfig config,
  Map<String, String> runners,
) async {
  final all = <Workspace>[
    for (final m in modules) ...discover(config.repoRoot, m.module),
  ];
  final selected = all.where((w) {
    if (config.only.isEmpty) return true;
    return config.only.any((p) => p.allMatches(w.id).isNotEmpty);
  }).toList();
  Directory(config.logDir).createSync(recursive: true);
  final workflows = readWorkflows('${config.repoRoot}/.github/workflows');
  final results = List<SweepResult?>.filled(selected.length, null);
  var next = 0;
  Future<void> worker() async {
    while (next < selected.length) {
      final index = next++;
      results[index] = await _runOne(
        config,
        runners,
        selected[index],
        namedInWorkflows(workflows, selected[index]),
      );
      stderr.writeln(
        '${results[index]!.outcome.label.padRight(6)} '
        '${selected[index].id} (${results[index]!.seconds}s)',
      );
    }
  }

  await Future.wait([for (var i = 0; i < config.jobs; i++) worker()]);
  return results.cast<SweepResult>();
}

Future<SweepResult> _runOne(
  SweepConfig config,
  Map<String, String> runners,
  Workspace ws,
  bool inCi,
) async {
  SweepResult row(Outcome o, String note, [int seconds = 0]) => SweepResult(
    module: ws.module,
    name: ws.name,
    outcome: o,
    seconds: seconds,
    note: note,
    inCi: inCi,
  );
  if (!ws.isWorkspace) {
    return row(
      Outcome.helper,
      'sources used by other workspaces, no MODULE.bazel',
    );
  }
  final skip = hostSkips[ws.id];
  if (skip != null && !config.includeUnrunnable) {
    return row(Outcome.skipped, skip);
  }
  final script = scriptWorkspaces[ws.id];
  if (script == null && !ws.hasSpec) {
    return row(Outcome.failed, 'no e2e.yaml');
  }
  final plan = config.includeUnrunnable ? null : linuxPlans[ws.id];
  final missing = missingStep(plan, ws.path);
  if (missing != null) return row(Outcome.needsStep, missing);
  final started = DateTime.now();
  final logFile = File('${config.logDir}/${ws.module}-${ws.name}.log');
  final process = script == null
      ? await Process.start(runners[ws.module]!, [
          '--workspace=${ws.path}',
          '--bazel=${config.client}',
          ...planArguments(plan),
        ])
      : await Process.start(
          script.first,
          script.sublist(1),
          workingDirectory: ws.path,
          environment: {'BAZEL': config.client},
        );
  final buffer = StringBuffer();
  final done = Future.wait([
    process.stdout
        .transform(const SystemEncoding().decoder)
        .forEach(buffer.write),
    process.stderr
        .transform(const SystemEncoding().decoder)
        .forEach(buffer.write),
  ]);
  var timedOut = false;
  final timer = Timer(config.timeout, () {
    timedOut = true;
    process.kill(ProcessSignal.sigterm);
  });
  final code = await process.exitCode;
  timer.cancel();
  await done;
  if (script != null) {
    // The script leaves its server and output base behind.
    await _capture(config.client, ['clean', '--expunge'], ws.path);
  }
  final seconds = DateTime.now().difference(started).inSeconds;
  final log = buffer.toString();
  logFile.writeAsStringSync(log);
  if (timedOut) {
    return row(
      Outcome.failed,
      'timed out after ${config.timeout.inMinutes} min',
      seconds,
    );
  }
  if (code == 0) return row(Outcome.passed, planNote(plan), seconds);
  return row(Outcome.failed, failureNote(log), seconds);
}
