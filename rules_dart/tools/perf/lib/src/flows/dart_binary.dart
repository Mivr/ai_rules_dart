/// The `dart_binary` edit flows and the one-test flow on the 2,000-library
/// tier: the spread between a source `exe`, a linked `exe` and the kernel
/// only, and what editing one test's closure costs.
library;

import '../flow.dart';
import '../generate.dart';
import 'analysis.dart';
import 'common.dart';

/// The 500,000-line Dart graph with the `bin` package of
/// [binaryTargets], and tests without `package:test` (so no pub hub).
final dartBinGraph = GraphSpec(
  libraries: 2000,
  methods: GraphSpec.methodsFor(500000, 2000),
  binary: true,
);

const _leafBody = EditSpec(
  '$leafDir/lib/x.dart',
  EditKind.body,
  anchor: bodyAnchor,
);
const _leafApi = EditSpec('$leafDir/lib/x.dart', EditKind.api);

/// Flow-id part and `bin` target of each binary flow family.
const binaryFlowTargets = {
  'bin_exe': 'exe_src',
  'bin_exe_link': 'exe_link',
  'bin_kernel': 'kernel',
  'bin_auto_kernel': 'auto',
};

BazelFlow _flow(
  String id,
  String state,
  String target,
  EditSpec edit, {
  String command = 'build',
  String flow = 'binary_edit',
}) {
  final g = dartBinGraph;
  return BazelFlow(
    id: id,
    tool: 'rules_dart',
    corpus: 'gen-${g.name}',
    flow: flow,
    state: state,
    tags: const {'heavy', '500k', 'binary'},
    warm: true,
    workspace: (c) => graphWorkspace(c, g),
    command: [command],
    targets: [target],
    edits: [edit],
  );
}

/// `dart.bin_{exe,exe_link,kernel,auto}.{body,api}.rules` (a warm
/// `bazel build` of one `//bin` target after a leaf edit; `bin_auto` is a
/// kernel unless an arm sets `--@rules_dart//dart:auto_binary_mode=exe`:
/// `--arm=kernel: --arm=exe:--@rules_dart//dart:auto_binary_mode=exe`) and `dart.test1.body.rules`
/// (`bazel test //tests:t0_test` after a leaf body edit: one test, not the
/// twenty of `dart.test.500k.rules`).
List<Flow> binaryFlows() => [
  for (final MapEntry(:key, :value) in binaryFlowTargets.entries) ...[
    _flow('dart.$key.body.rules', 'edit_body', '//bin:$value', _leafBody),
    _flow('dart.$key.api.rules', 'edit_api', '//bin:$value', _leafApi),
  ],
  _flow(
    'dart.test1.body.rules',
    'edit_body',
    '//tests:t0_test',
    _leafBody,
    command: 'test',
    flow: 'test_after_edit',
  ),
];
