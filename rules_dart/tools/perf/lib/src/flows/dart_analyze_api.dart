/// The analyze aspect after a leaf edit: `dart.analyze_api.rules` builds the
/// `dart_analyze` output group of a library 50 layers above the edited leaf.
/// An API edit re-summarizes every library between them; a body edit stops at
/// the leaf (the summary does not change).
library;

import '../flow.dart';
import '../generate.dart';
import 'analysis.dart' show graphWorkspace;
import 'common.dart';
import 'dart_binary.dart';

/// The layer of the analyzed library: 50 layers over the leaf (layer 0).
const analyzeLayer = 50;

/// The aspect flags of the analyze check alone (no format check).
const analyzeAspectFlags = [
  '--aspects=@rules_dart//dart:analyze.bzl%dart_analyze',
  '--output_groups=+dart_analyze',
];

/// The analyzed library, `//l50/p50_0:p50_0`.
final analyzeTarget =
    '//${GraphSpec.dir(analyzeLayer, 0)}:${GraphSpec.pkg(analyzeLayer, 0)}';

const _leafBody = EditSpec(
  '$leafDir/lib/x.dart',
  EditKind.body,
  anchor: bodyAnchor,
);
const _leafApi = EditSpec('$leafDir/lib/x.dart', EditKind.api);

BazelFlow _flow(String id, String state, EditSpec edit) {
  final g = dartBinGraph;
  return BazelFlow(
    id: id,
    tool: 'rules_dart',
    corpus: 'gen-${g.name}',
    flow: 'analyze_after_edit',
    state: state,
    tags: const {'heavy', '500k', 'analyze'},
    warm: true,
    workspace: (c) => graphWorkspace(c, g),
    command: ['build', ...analyzeAspectFlags],
    targets: [analyzeTarget],
    edits: [edit],
  );
}

/// `dart.analyze_api.rules` (leaf API edit) and `dart.analyze_body.rules`
/// (leaf body edit), each a warm `bazel build` of [analyzeTarget] with the
/// analyze aspect.
List<Flow> analyzeApiFlows() => [
  _flow('dart.analyze_api.rules', 'edit_api', _leafApi),
  _flow('dart.analyze_body.rules', 'edit_body', _leafBody),
];
