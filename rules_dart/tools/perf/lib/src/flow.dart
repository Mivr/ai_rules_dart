/// A flow and the one way every flow is measured: state set up untimed, one
/// timed command per run, at least five runs, the load and the other Bazel
/// servers before each run, and workers proven warm where the flow says so.
library;

import 'dart:io';

import 'bazel.dart';
import 'host.dart';
import 'ledger.dart';
import 'proc.dart';
import 'stats.dart';

/// What one timed command measured.
final class Measured {
  /// A figure ([value], in the flow's unit) and what else the run recorded.
  const Measured(
    this.value, {
    this.mnemonics = const {},
    this.extra = const {},
  });

  /// Seconds, or a count for a count flow.
  final double value;

  /// Actions that ran, by mnemonic (from the execution log).
  final Map<String, int> mnemonics;

  /// Other figures of this run.
  final Map<String, Object?> extra;
}

/// Thrown by a flow that this host cannot run; the row says why.
final class NotAvailable implements Exception {
  /// The reason.
  const NotAvailable(this.reason);

  /// Why the flow cannot run here.
  final String reason;

  @override
  String toString() => 'not available here: $reason';
}

/// One side of a paired run: a name and the Bazel flags it adds to the
/// timed command of each flow.
final class Arm {
  /// An arm named [name] with [flags].
  const Arm(this.name, this.flags);

  /// The arm's name in rows and the table.
  final String name;

  /// Bazel command flags (`--watchfs`, `--@repo//:flag=on`), each one word.
  final List<String> flags;
}

/// The arms of `--arm=NAME:FLAGS` options. Throws a [FormatException]
/// naming the bad option for a missing colon, a bad or repeated name, a word
/// that is not a flag, or fewer than two arms (a ratio needs two). No
/// options give no arms.
List<Arm> parseArms(List<String> specs) {
  final arms = <Arm>[];
  for (final spec in specs) {
    final colon = spec.indexOf(':');
    if (colon < 0) {
      throw FormatException('--arm=$spec is not NAME:FLAGS (no ":")');
    }
    final name = spec.substring(0, colon);
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]*$').hasMatch(name)) {
      throw FormatException(
        '--arm=$spec: the name "$name" must be letters, digits, "_", "." '
        'and "-", starting with a letter or digit',
      );
    }
    if (arms.any((a) => a.name == name)) {
      throw FormatException('--arm=$spec: the arm "$name" is given twice');
    }
    final flags = spec
        .substring(colon + 1)
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    for (final w in flags) {
      if (!w.startsWith('-') || w == '--') {
        throw FormatException(
          '--arm=$spec: "$w" is not a Bazel flag (a flag starts with "-")',
        );
      }
    }
    arms.add(Arm(name, flags));
  }
  if (arms.length == 1) {
    throw FormatException(
      '--arm needs at least two arms for a ratio, got only "${arms.first.name}"',
    );
  }
  return arms;
}

/// Everything a flow may use.
final class Ctx {
  /// The harness's settings.
  Ctx({
    required this.repo,
    required this.scratch,
    required this.bazel,
    required this.stockEnv,
    required this.runs,
    required this.noisyLoad,
    this.settle = Duration.zero,
    this.bazelrcLines = const [],
    this.androidBazelrc,
    this.options = const {},
    this.host = const Host(),
    this.commit,
    this.sdk = 'unknown',
    this.arms = const [],
    this.reuseScratch = false,
    this.profile = true,
  });

  /// The repository root, holding `rules_dart/` and `rules_flutter/`.
  final String repo;

  /// The scratch directory: generated and copied workspaces, logs.
  final String scratch;

  /// The Bazel command (a wrapper is fine).
  final List<String> bazel;

  /// The variables the stock tools' environment sets on top of this
  /// process's (Flutter and Dart on `PATH`, `PUB_CACHE`, Java, Android,
  /// Gradle).
  final Map<String, String> stockEnv;

  /// The value of [name] in the stock tools' environment.
  String? stockVar(String name) => stockEnv[name] ?? Platform.environment[name];

  /// Runs per flow.
  final int runs;

  /// The 1-minute load average above which a run is noisy.
  final double noisyLoad;

  /// How long a run may wait, after its untimed preparation, for the
  /// 1-minute load to fall under [noisyLoad]: the load the harness's own
  /// set-up and preparation leave behind is not noise from other work.
  final Duration settle;

  /// Lines every copied or generated workspace's `.bazelrc.user` gets (a
  /// pub mirror, say).
  final List<String> bazelrcLines;

  /// An rc file Android workspaces import, or null.
  final String? androidBazelrc;

  /// Named settings of single flows (`device`, `adb_port`, `pub_lock`, ...).
  final Map<String, String> options;

  /// The process table.
  final Host host;

  /// The commit measured.
  final String? commit;

  /// The SDK named in rows.
  final String sdk;

  /// The arms of a paired run (`--arm=NAME:FLAGS`), or none: every run of a
  /// flow is then measured once per repeat for each arm, in alternating
  /// order, and the flow's rows carry the arm's name.
  final List<Arm> arms;

  /// `--reuse-scratch`: a scale-tier workspace (and its Bazel output base)
  /// left in the scratch by an earlier run is kept, so its clean build is
  /// not paid again; without it the tier is made fresh.
  final bool reuseScratch;

  /// Whether a Bazel flow's timed command also writes a `--profile` and the
  /// row keeps its attribution (`--profile=off` leaves it out).
  final bool profile;

  /// The log file of [flowId].
  File log(String flowId) {
    final dir = Directory('$scratch/logs')..createSync(recursive: true);
    return File('${dir.path}/$flowId.log');
  }

  /// Workspaces a flow ran Bazel in, so their servers can be stopped.
  final Set<String> workspaces = {};

  /// A [Bazel] for [workspace] logging to [flowId]'s log.
  Bazel bazelIn(String workspace, String flowId) {
    workspaces.add(workspace);
    return Bazel(bazel, workspace, log: log(flowId), env: stockEnv);
  }

  /// A command run with the stock tools' environment.
  Cmd stock(
    List<String> argv,
    String cwd, {
    Map<String, String> env = const {},
  }) => Cmd(argv, cwd: cwd, env: {...stockEnv, ...env});

  int _salt = DateTime.now().microsecondsSinceEpoch;

  /// A number no earlier run used, for edits and cache-busting flags.
  int fresh() => ++_salt;
}

/// One measurable flow on one side (the rules or the stock tools).
abstract class Flow {
  /// The harness's id: `<group>.<case>.<side>`.
  String get id;

  /// `rules_dart`, `rules_flutter` or `stock`.
  String get tool;

  /// The workspace or corpus project.
  String get corpus;

  /// The flow name in the ledger.
  String get flow;

  /// The state before the timed command (`warm`, `edit_body`, `cold`, ...).
  String get state;

  /// `s`, or `actions` for a count flow.
  String get unit => 's';

  /// Whether persistent workers must stay warm across the runs.
  bool get warm => false;

  /// Labels for selecting flows: `cheap` (seconds; the regression check's
  /// set), `heavy`, `android`, `emulator`, `mirror`, `stock`.
  Set<String> get tags;

  /// Whether the flow can run with the flags of an [Arm] (a Bazel command).
  bool get takesArms => false;

  /// Makes the following [prepare] and [measure] use [arm]'s flags; null
  /// for a run without arms.
  void useArm(Arm? arm) {}

  /// The Bazel workspace whose server the flow measures, once set up.
  Bazel? get server => null;

  /// The exact timed command and how the state is set up, for the notes.
  String describe(Ctx c);

  /// Untimed, once before the runs.
  Future<void> setUp(Ctx c) async {}

  /// Untimed, before each run.
  Future<void> prepare(Ctx c, int run) async {}

  /// The one timed command of a run.
  Future<Measured> measure(Ctx c, int run);

  /// Untimed, once after the runs, also after a failure: restores edits.
  Future<void> tearDown(Ctx c) async {}
}

/// Runs of a warm flow that may lose their workers (and be discarded)
/// before the flow fails.
const maxDiscarded = 2;

/// Measures [flow] [Ctx.runs] times and returns its row; without arms.
Future<Row> measureFlow(Flow flow, Ctx c, {void Function(String)? say}) async =>
    (await measureArms(flow, c, say: say)).first;

/// The runs of one arm (or of a run without arms) while it is measured.
final class _Acc {
  _Acc(this.arm);

  final Arm? arm;
  final runs = <double>[];
  final loads = <double>[];
  final servers = <int>[];

  /// Seconds each kept run waited for the load to settle, and how many
  /// waits ended at the limit with the load still above the threshold.
  final waited = <double>[];
  var settleTimeouts = 0;
  final extras = <Map<String, Object?>>[];
  var mnemonics = <String, int>{};
}

/// The order of the measurements: [runs] repeats, each running every one of
/// [arms] arms once, in alternating order (0,1 then 1,0 ...). Each slot is
/// the arm's index and its position in the repeat.
List<(int, int)> armSlots(int arms, int runs) => [
  for (var r = 0; r < runs; r++)
    for (final (pos, idx) in [
      for (var i = 0; i < arms; i++) r.isEven ? i : arms - 1 - i,
    ].indexed)
      (idx, pos),
];

/// Measures [flow] [Ctx.runs] times for each of [Ctx.arms] (once without
/// arms) and returns a row per arm. Run i of every arm is measured in the
/// same repeat, and the arms' order alternates from repeat to repeat.
Future<List<Row>> measureArms(
  Flow flow,
  Ctx c, {
  void Function(String)? say,
}) async {
  final accs = [
    for (final a in c.arms.isEmpty ? [null] : c.arms) _Acc(a),
  ];
  Map<String, Object?>? workers;
  var status = 'ok';
  final notes = StringBuffer(flow.describe(c));
  if (c.arms.isNotEmpty) {
    notes.write(
      '; arms: ${c.arms.map((a) => '${a.name}=[${a.flags.join(' ')}]').join(', ')}, '
      'alternating order',
    );
  }
  try {
    await flow.setUp(c);
    workers = await _runSlots(flow, c, accs, notes, say);
  } on NotAvailable catch (e) {
    status = 'not_available';
    notes.write('; NOT AVAILABLE HERE: ${e.reason}');
  } on Exceeded catch (e) {
    status = 'exceeded';
    notes.write('; EXCEEDED after ${accs.first.runs.length} runs: $e');
    say?.call('  EXCEEDED: $e');
  } on Object catch (e) {
    status = 'failed';
    notes.write('; FAILED after ${accs.first.runs.length} runs: $e');
    say?.call('  FAILED: $e');
  } finally {
    try {
      await flow.tearDown(c);
    } on Object catch (e) {
      notes.write('; tear-down failed: $e');
    }
  }
  if (status == 'ok' && accs.any((a) => a.runs.length < c.runs)) {
    status = 'failed';
  }
  return [
    for (final a in accs) _row(flow, c, a, notes.toString(), status, workers),
  ];
}

/// Runs every slot of the schedule; returns the workers evidence of a warm
/// flow, or null.
Future<Map<String, Object?>?> _runSlots(
  Flow flow,
  Ctx c,
  List<_Acc> accs,
  StringBuffer notes,
  void Function(String)? say,
) async {
  final slots = armSlots(accs.length, c.runs);
  final ob = await flow.server?.outputBase();
  final killedBefore = ob == null ? null : killedUnknown(ob);
  var killed = killedBefore;
  var workersBefore = 0;
  var workersLost = 0;
  var discarded = 0;
  var slot = 0;
  for (var i = 0; slot < slots.length; i++) {
    final (idx, pos) = slots[slot];
    final acc = accs[idx];
    if (c.arms.isNotEmpty) flow.useArm(acc.arm);
    await flow.prepare(c, i);
    final settleStart = DateTime.now();
    final settleBy = settleStart.add(c.settle);
    while ((c.host.load1() ?? 0) > c.noisyLoad &&
        DateTime.now().isBefore(settleBy)) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    final waitedS =
        DateTime.now().difference(settleStart).inMilliseconds / 1000;
    final timedOut =
        c.settle > Duration.zero && (c.host.load1() ?? 0) > c.noisyLoad;
    final load = c.host.load1() ?? -1;
    final others = c.host.otherBazelServers(ob);
    acc.loads.add(load);
    acc.servers.add(others);
    acc.waited.add(waitedS);
    if (timedOut) acc.settleTimeouts++;
    final spid = ob == null ? null : serverPid(ob);
    final before = spid == null ? <int>{} : c.host.workers(spid);
    if (i == 0) workersBefore = before.length;
    final m = await flow.measure(c, i);
    final after = spid == null ? <int>{} : c.host.workers(spid);
    if (i > 0) workersLost += before.difference(after).length;
    if (flow.warm && ob != null) {
      final now = killedUnknown(ob);
      if (now > killed!) {
        // The workers did not stay warm: this run fails and is not kept.
        final why =
            'run ${i + 1} discarded: KILLED_UNKNOWN in the server log grew '
            'from $killed to $now (${m.value.toStringAsFixed(3)} ${flow.unit})';
        say?.call('  $why');
        notes.write('; $why');
        killed = now;
        acc.loads.removeLast();
        acc.servers.removeLast();
        acc.waited.removeLast();
        if (timedOut) acc.settleTimeouts--;
        if (++discarded > maxDiscarded) {
          throw StateError(
            'more than $maxDiscarded runs lost their warm workers',
          );
        }
        continue;
      }
    }
    acc.runs.add(round3(m.value));
    acc.mnemonics = m.mnemonics;
    acc.extras.add({...m.extra, if (acc.arm != null) 'position': pos});
    slot++;
    say?.call(
      '  ${acc.arm == null ? '' : 'arm ${acc.arm!.name} '}run ${acc.runs.length}/${c.runs}: '
      '${m.value.toStringAsFixed(3)} ${flow.unit}'
      ' (load $load, noisy above ${c.noisyLoad}'
      '${c.settle > Duration.zero ? ', settled ${waitedS.toStringAsFixed(0)} s of ${c.settle.inSeconds}${timedOut ? ', limit reached' : ''}' : ''}'
      ', $others other Bazel servers)',
    );
  }
  if (!flow.warm || ob == null) return null;
  return {
    'killed_unknown': [killedBefore, killed],
    'runs_discarded': discarded,
    'workers_at_first_run': workersBefore,
    'workers_lost': workersLost,
  };
}

Row _row(
  Flow flow,
  Ctx c,
  _Acc a,
  String baseNotes,
  String status,
  Map<String, Object?>? workers,
) {
  final notes = StringBuffer(baseNotes);
  final noisy = a.loads.any((l) => l > c.noisyLoad);
  if (a.loads.isNotEmpty) {
    final lo = a.loads.reduce((x, y) => x < y ? x : y);
    final hi = a.loads.reduce((x, y) => x > y ? x : y);
    notes.write(
      '; load1 $lo-$hi (runs: ${a.loads.join(' ')}; '
      'noisy above ${c.noisyLoad}, ${Platform.numberOfProcessors} processors)',
    );
    if (c.settle > Duration.zero) {
      final total = a.waited.fold<double>(0, (x, y) => x + y);
      notes.write(
        '; settle ${c.settle.inSeconds} s: waited ${total.toStringAsFixed(0)} s '
        'in total, limit reached ${a.settleTimeouts} times',
      );
    }
    if (noisy) notes.write('; noisy');
  }
  return Row(
    date: nowIso(),
    tool: flow.tool,
    sdk: c.sdk,
    corpus: flow.corpus,
    flow: flow.flow,
    state: flow.state,
    id: flow.id,
    unit: flow.unit,
    runs: a.runs,
    notes: notes.toString(),
    load1: a.loads,
    bazelServers: a.servers,
    noisy: noisy,
    status: status,
    mnemonics: a.mnemonics,
    workers: workers,
    extra: _mergeExtras(a.extras),
    commit: flow.tool == 'stock' ? null : c.commit,
    arm: a.arm?.name,
  );
}

/// Per-run figures as lists, single values as they are.
Map<String, Object?> _mergeExtras(List<Map<String, Object?>> extras) {
  final keys = {for (final e in extras) ...e.keys};
  return {
    for (final k in keys) k: [for (final e in extras) e[k]],
  };
}
