/// The 61k-file tier: a generated Flutter app shaped like the audited one
/// (see `profile.dart` and the perf tier doc), with the edit flows a
/// developer of that app runs. One clean build is long and large, so every
/// flow is `on_request` and a scratch can be kept (`--reuse-scratch`).
library;

import 'dart:io';

import '../flow.dart';
import '../profile.dart';
import 'common.dart';

/// The profile of the tier.
const app61kProfile = AppProfile();

/// The plan of the tier.
final app61kPlan = planApp(app61kProfile);

/// The anchor of a body edit in every generated file.
const app61kAnchor = '  int body(int x) {';

/// Makes (once per profile and rule archives) the workspace of the tier under
/// the scratch directory; [profile] is for tests, which use a small one.
Future<String> app61kWorkspace(
  Ctx c, {
  AppProfile profile = app61kProfile,
}) async {
  // `--option=rules_archives=dart@0.43.0:sha256-...,flutter@0.48.0:sha256-...`
  // makes a workspace of the released rules, with their prebuilt tools.
  final spec = c.options['rules_archives'];
  final archives = spec == null
      ? <String, RuleArchive>{}
      : parseRuleArchives(spec);
  final dir =
      '${c.scratch}/gen/${profile.name}${archives.isEmpty ? '' : '-release'}';
  final stamp = File('$dir/.bench-generated');
  // The stamp names the archives too: another spec makes another workspace.
  final want = '${profile.name}\n${spec ?? ''}';
  if (!stamp.existsSync() || stamp.readAsStringSync() != want) {
    rmrf(dir);
    writeApp(
      profile == app61kProfile ? app61kPlan : planApp(profile),
      dir,
      c.repo,
      lock: '${c.repo}/rules_dart/tools/perf/data/app61k.pubspec.lock',
      archives: archives,
    );
    stamp.writeAsStringSync(want);
  }
  File('$dir/.bazelrc.user')
      .writeAsStringSync('${c.bazelrcLines.join('\n')}\n');
  return dir;
}

/// The path of the last hand-written file of [pkg], in the workspace.
String lastFile(PkgPlan pkg) =>
    '${pkgDir(pkg)}/lib/${mainPath(app61kProfile, pkg.split.main - 1)}';

/// The path of hand-written file [m] of [pkg], in the workspace.
String fileOf(PkgPlan pkg, int m) =>
    '${pkgDir(pkg)}/lib/${mainPath(app61kProfile, m)}';

/// The first feature module that has a test.
PkgPlan get testedFeature => app61kPlan.packages.firstWhere(
  (p) => p.kind == PkgKind.feature && p.tests > 0,
);

/// A leaf body edit in the big package: a file nothing imports.
final bigBody = EditSpec(
  lastFile(app61kPlan.pkg(bigName)),
  EditKind.body,
  anchor: app61kAnchor,
);

/// An API edit of the same leaf: a public function appended, so the big
/// package's summary changes.
final bigApi = EditSpec(lastFile(app61kPlan.pkg(bigName)), EditKind.api);

/// The first feature module, whose body [featureBody] edits.
PkgPlan get editedFeature =>
    app61kPlan.packages.firstWhere((p) => p.kind == PkgKind.feature);

/// An API edit of a model the importers call: a member added to its class,
/// under a name that changes with every run.
final modelApi = EditSpec(
  fileOf(app61kPlan.pkg(modelsName), 0),
  EditKind.replace,
  anchor: '  final int v;',
  to: '  final int v;\n\n  /// Bench API edit.\n  int benchApi{n}() => v + {n};',
);

/// An API edit of a model no importer calls: a member added to a class whose
/// functions the importers do not use.
final modelMember = EditSpec(
  fileOf(app61kPlan.pkg(modelsName), 5),
  EditKind.replace,
  anchor: '  final int v;',
  to: '  final int v;\n\n  /// Bench member edit.\n  int benchMember{n}() => v + {n};',
);

/// A name added to the barrel: a public function appended to a file it
/// exports.
final modelName = EditSpec(fileOf(app61kPlan.pkg(modelsName), 5), EditKind.api);

/// A body edit in the last file of the first feature module (an app edit).
final featureBody = EditSpec(
  lastFile(app61kPlan.packages.firstWhere((p) => p.kind == PkgKind.feature)),
  EditKind.body,
  anchor: app61kAnchor,
);

/// A body edit in a widget test.
final testBody = EditSpec(
  '${testsDir(testedFeature)}/t0_test.dart',
  EditKind.body,
  anchor: 'void main() {',
);

/// The analyze aspect without the format check: the generated files are not
/// `dart format` clean, so the format group fails on them at once.
const analyzeOnly = [
  '--aspects=@rules_dart//dart:analyze.bzl%dart_analyze',
  '--output_groups=+dart_analyze',
];

BazelFlow _flow(
  String id,
  String flow,
  String state,
  List<EditSpec> edits, {
  List<String> command = const ['build', '-c', 'dbg'],
  List<String> targets = const ['//app:app'],
  bool cold = false,
}) => BazelFlow(
  id: id,
  tool: 'rules_flutter',
  corpus: 'gen-${app61kProfile.name}',
  flow: flow,
  state: state,
  tags: const {'heavy', '61k', 'on_request'},
  warm: !cold,
  coldServer: cold,
  workspace: app61kWorkspace,
  command: command,
  targets: targets,
  edits: edits,
);

/// The flows of the tier, `app61k.<edit>.rules`:
/// `big_body` (a leaf body edit in the 20k-file package, then the app),
/// `models_api` (a member added to a model the 56 importers call),
/// `models_member` (a member added to a model no importer calls),
/// `models_name` (a name added to the barrel), `feature_body` (a body edit in
/// a feature module, then the app), `test_body` (a widget test edited and run
/// alone), `lint_body` (the same big-package edit with the analyze and format
/// aspects) and `cold_body` (the server restarted before the big-package
/// edit). The `lint_*` flows check one target with the analyze aspect after
/// an edit: `lint_body` and `lint_api` the big package after a body and an
/// API edit of its own leaf, `lint_dep_api` the big package after the model
/// API edit (a dependency's summary changes), `lint_feature_body` a feature
/// module after a body edit of its own.
List<Flow> app61kFlows() => [
  _flow('app61k.big_body.rules', 'app_edit', 'edit_body', [bigBody]),
  _flow('app61k.models_api.rules', 'app_edit', 'edit_api', [modelApi]),
  _flow('app61k.models_member.rules', 'app_edit', 'edit_api', [modelMember]),
  _flow('app61k.models_name.rules', 'app_edit', 'edit_api', [modelName]),
  _flow('app61k.feature_body.rules', 'app_edit', 'edit_body', [featureBody]),
  _flow(
    'app61k.test_body.rules',
    'test_after_edit',
    'edit_body',
    [testBody],
    command: const ['test'],
    targets: ['//${testsDir(testedFeature)}:t0_test'],
  ),
  _flow(
    'app61k.lint_body.rules',
    'lint_after_edit',
    'edit_body',
    [bigBody],
    command: const ['build', ...analyzeOnly],
    targets: const ['//pkgs/core_big'],
  ),
  _flow(
    'app61k.lint_api.rules',
    'lint_after_edit',
    'edit_api',
    [bigApi],
    command: const ['build', ...analyzeOnly],
    targets: const ['//pkgs/core_big'],
  ),
  _flow(
    'app61k.lint_dep_api.rules',
    'lint_after_edit',
    'edit_api',
    [modelApi],
    command: const ['build', ...analyzeOnly],
    targets: const ['//pkgs/core_big'],
  ),
  _flow(
    'app61k.lint_feature_body.rules',
    'lint_after_edit',
    'edit_body',
    [featureBody],
    command: const ['build', ...analyzeOnly],
    targets: ['//${pkgDir(editedFeature)}'],
  ),
  _flow('app61k.cold_body.rules', 'cold_server_edit', 'edit_body', [
    bigBody,
  ], cold: true),
];
