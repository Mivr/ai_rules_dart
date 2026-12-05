/// The 10,000-library tier (T2, 2,000,000 lines): warm and cold-server edits
/// of the Dart kernel binary and the Flutter debug app. One clean build is
/// 18 minutes and 23 GB of `bazel-out`, so a scratch can be kept
/// (`--reuse-scratch`) and the tier runs on a Xeon only.
library;

import 'dart:io';

import '../flow.dart';
import '../generate.dart';
import '../workspace.dart';
import 'analysis.dart';
import 'common.dart';

/// Libraries of the T2 tier.
const scaleLibraries = 10000;

/// The T2 Dart graph: 500 layers of 20 libraries, 30 methods each, with the
/// `bin` package (the dev plan measures `//bin:kernel`).
final dart2m = GraphSpec(
  libraries: scaleLibraries,
  methods: GraphSpec.methodsFor(2000000, scaleLibraries),
  binary: true,
);

/// The T2 Flutter graph.
final flutter2m = GraphSpec(
  libraries: scaleLibraries,
  methods: GraphSpec.methodsFor(2000000, scaleLibraries),
  flutter: true,
);

/// What to do with the scratch's tier workspace.
enum ScratchPlan {
  /// Nothing there: generate it.
  generate,

  /// Left by an earlier run and kept (`--reuse-scratch`).
  reuse,

  /// Left by an earlier run, not to be reused: expunge its output base and
  /// generate again.
  wipe,
}

/// The tier a scratch is stamped with: its library count.
String tierOf(GraphSpec s) => 'tier-${s.libraries}-libraries';

/// Decides what to do with a scratch whose tier stamp reads [stamp] (null
/// when none) and whose workspace [exists] or not, for the tier [want].
/// Throws a [StateError] naming both tiers when a reused scratch is of
/// another tier.
ScratchPlan planScratch({
  required bool reuse,
  required String? stamp,
  required String want,
  required bool exists,
}) {
  if (reuse && stamp != null && stamp != want) {
    throw StateError(
      '--reuse-scratch: this scratch holds $stamp, not $want; use another '
      '--scratch (the stamp is its .bench-tier file)',
    );
  }
  if (!exists) return ScratchPlan.generate;
  return reuse ? ScratchPlan.reuse : ScratchPlan.wipe;
}

final _decided = <String>{};

/// The T2 workspace of [s] in the scratch, made fresh or kept as
/// `--reuse-scratch` says (decided once per process: the flows of one run
/// share the workspace and its output base).
Future<String> scaleWorkspace(Ctx c, GraphSpec s) async {
  final dir = '${c.scratch}/gen/${s.name}';
  if (_decided.add('${c.scratch}|${s.name}')) {
    final tier = File('${c.scratch}/.bench-tier');
    final plan = planScratch(
      reuse: c.reuseScratch,
      stamp: tier.existsSync() ? tier.readAsStringSync().trim() : null,
      want: tierOf(s),
      exists: File('$dir/.bench-generated').existsSync(),
    );
    if (plan == ScratchPlan.wipe) {
      // The output base lives outside the directory: expunge it first.
      final b = c.bazelIn(dir, 'scale-wipe');
      await b.must(['clean', '--expunge']);
      await b.shutdown();
      rmrf(dir);
    }
    tier.writeAsStringSync('${tierOf(s)}\n');
  }
  return graphWorkspace(c, s);
}

const _leafBody = EditSpec(
  '$leafDir/lib/x.dart',
  EditKind.body,
  anchor: bodyAnchor,
);
const _leafApi = EditSpec('$leafDir/lib/x.dart', EditKind.api);

BazelFlow _dart(String id, String state, EditSpec edit, {bool cold = false}) =>
    BazelFlow(
      id: id,
      tool: 'rules_dart',
      corpus: 'gen-${dart2m.name}',
      flow: cold ? 'cold_server_edit' : 'kernel_edit',
      state: state,
      tags: const {'heavy', '2m', 'on_request'},
      warm: !cold,
      coldServer: cold,
      workspace: (c) => scaleWorkspace(c, dart2m),
      command: const ['build'],
      targets: const ['//bin:kernel'],
      edits: [edit],
    );

BazelFlow _flutter(String id, {bool cold = false}) => BazelFlow(
  id: id,
  tool: 'rules_flutter',
  corpus: 'gen-${flutter2m.name}',
  flow: cold ? 'cold_server_edit' : 'debug_app_edit',
  state: 'edit_body',
  tags: const {'heavy', '2m', 'on_request'},
  warm: !cold,
  coldServer: cold,
  workspace: (c) => scaleWorkspace(c, flutter2m),
  command: const ['build', '-c', 'dbg'],
  targets: const ['//app:app'],
  edits: const [_leafBody],
);

/// `dart.{body,api}.2m.rules` (warm leaf edit, `bazel build //bin:kernel`),
/// `dart.cold_body.2m.rules` (the server is shut down, the leaf edited,
/// then built), `flutter.2m.rules` and `flutter.cold.2m.rules`. All are
/// `on_request`: `--flows=all` leaves them out.
List<Flow> scaleFlows() => [
  _dart('dart.body.2m.rules', 'edit_body', _leafBody),
  _dart('dart.api.2m.rules', 'edit_api', _leafApi),
  _dart('dart.cold_body.2m.rules', 'edit_body', _leafBody, cold: true),
  _flutter('flutter.2m.rules'),
  _flutter('flutter.cold.2m.rules', cold: true),
];
