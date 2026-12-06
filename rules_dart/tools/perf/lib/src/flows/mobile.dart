/// The Flutter edit flows split by action mnemonic, and the Android app of
/// the 2,000-library tier: what an edit costs in `DartKernel`,
/// `DartKernelLink`, `FlutterAndroidDebugAssets`, `RdfZip` and `RdfApk`,
/// each one read from Bazel's own profile of the timed build.
library;

import 'dart:io';

import '../bazel.dart';
import '../flow.dart';
import '../generate.dart';
import '../proc.dart';
import '../workspace.dart';
import 'analysis.dart';
import 'common.dart';

/// The 500,000-line Flutter graph (2,000 libraries of about 250 lines).
final flutterMobileGraph = GraphSpec(
  libraries: 2000,
  methods: GraphSpec.methodsFor(500000, 2000),
  flutter: true,
);

/// The mnemonics of the Dart split chain, in the order an edit runs them.
const dartSplitMnemonics = [
  'DartKernel',
  'DartKernelBig',
  'DartKernelLink',
  'FlutterAndroidDebugAssets',
  'RdfZip',
  'RdfApk',
];

const _leafBody = EditSpec(
  '$leafDir/lib/x.dart',
  EditKind.body,
  anchor: bodyAnchor,
);

/// The app's `main`: every edit puts a local after its entry point.
const _appBody = EditSpec(
  'app/lib/main.dart',
  EditKind.body,
  anchor: 'void main() {',
);

/// The Android project and Gradle model of the template workspace, which
/// the generated app is built with.
const androidTemplate = 'rules_flutter/e2e/android_template';

/// What a Bazel JSON profile says of each action mnemonic: [seconds], the
/// sum of the durations of its actions (actions that overlap add up);
/// [span], the time at least one of them was running (overlaps counted
/// once); and [count], how many ran.
typedef MnemonicWalls = ({
  Map<String, double> seconds,
  Map<String, double> span,
  Map<String, int> count,
});

/// The [MnemonicWalls] of [events]. Events of other categories, and actions
/// without a mnemonic, are left out.
MnemonicWalls mnemonicWalls(List<Map<String, Object?>> events) {
  final seconds = <String, double>{};
  final spans = <String, List<(num, num)>>{};
  final count = <String, int>{};
  for (final e in events) {
    if (e['cat'] != 'action processing' || e['ph'] != 'X') continue;
    final args = e['args'];
    final name = args is Map ? args['mnemonic'] : null;
    if (name is! String || name.isEmpty) continue;
    final ts = (e['ts'] as num?) ?? 0;
    final dur = (e['dur'] as num?) ?? 0;
    seconds[name] = (seconds[name] ?? 0) + dur / 1e6;
    (spans[name] ??= []).add((ts, ts + dur));
    count[name] = (count[name] ?? 0) + 1;
  }
  final names = seconds.keys.toList()..sort();
  return (
    seconds: {for (final k in names) k: _r3(seconds[k]!)},
    span: {for (final k in names) k: _r3(_unionMicros(spans[k]!) / 1e6)},
    count: {for (final k in names) k: count[k]!},
  );
}

/// The microseconds covered by at least one of [intervals].
num _unionMicros(List<(num, num)> intervals) {
  final sorted = [...intervals]..sort((a, b) => a.$1.compareTo(b.$1));
  num total = 0;
  num? from;
  num? to;
  for (final (s, e) in sorted) {
    if (to == null || s > to) {
      if (from != null) total += to! - from;
      from = s;
      to = e;
    } else if (e > to) {
      to = e;
    }
  }
  return from == null ? 0 : total + (to! - from);
}

double _r3(double v) => double.parse(v.toStringAsFixed(3));

/// A Bazel flow that also profiles its timed command and records the wall of
/// each action mnemonic in the row: `mnemonic_wall_s` (the sum of the
/// durations), `mnemonic_span_s` (the time one was running at least),
/// `mnemonic_count`, and `wall.<M>` and `span.<M>` for each of
/// [splitMnemonics] (the Dart split chain by default).
final class MnemonicFlow extends Flow {
  /// A flow of the given [id] that builds [targets] with [command] after
  /// [edits], in the workspace [workspace].
  MnemonicFlow({
    required this.id,
    required this.corpus,
    required this.flow,
    required this.state,
    required this.tags,
    required this.workspace,
    required this.command,
    required this.targets,
    required this.edits,
    this.splitMnemonics = dartSplitMnemonics,
    this.precheck,
  });

  @override
  final String id;
  @override
  final String corpus;
  @override
  final String flow;
  @override
  final String state;
  @override
  final Set<String> tags;
  @override
  String get tool => 'rules_flutter';
  @override
  bool get warm => true;
  @override
  bool get takesArms => true;

  /// The workspace.
  final WorkspaceFn workspace;

  /// The command and its flags (`['build', '-c', 'dbg']`).
  final List<String> command;

  /// The targets after the flags.
  final List<String> targets;

  /// Edits made before each run.
  final List<EditSpec> edits;

  /// The mnemonics that get a `wall.<M>` and `span.<M>` entry of their own.
  final List<String> splitMnemonics;

  /// Run before the workspace is made: throws [NotAvailable] where the flow
  /// cannot run (the iOS simulator flows on a host that is not a Mac).
  final Future<void> Function(Ctx c)? precheck;

  BazelFlow? _inner;
  Arm? _arm;

  String _profile(Ctx c) => '${c.scratch}/logs/$id.profile.json.gz';

  BazelFlow _bazelFlow(Ctx c) {
    final inner = _inner ??= BazelFlow(
      id: id,
      tool: tool,
      corpus: corpus,
      flow: flow,
      state: state,
      tags: tags,
      warm: true,
      workspace: workspace,
      command: [...command, '--profile=${_profile(c)}'],
      targets: targets,
      edits: edits,
    );
    inner.useArm(_arm);
    return inner;
  }

  @override
  void useArm(Arm? arm) {
    _arm = arm;
    _inner?.useArm(arm);
  }

  @override
  Bazel? get server => _inner?.server;

  @override
  String describe(Ctx c) =>
      '${_bazelFlow(c).describe(c)}; per-mnemonic walls from the profile '
      '(the sum of the durations of the actions of each mnemonic)';

  @override
  Future<void> setUp(Ctx c) async {
    await precheck?.call(c);
    await _bazelFlow(c).setUp(c);
  }

  @override
  Future<void> prepare(Ctx c, int run) => _bazelFlow(c).prepare(c, run);

  @override
  Future<Measured> measure(Ctx c, int run) async {
    final m = await _bazelFlow(c).measure(c, run);
    final file = _profile(c);
    if (!File(file).existsSync()) {
      throw StateError('run ${run + 1}: Bazel wrote no profile at $file');
    }
    final walls = mnemonicWalls(profileEvents(file));
    return Measured(
      m.value,
      mnemonics: m.mnemonics,
      extra: {
        ...m.extra,
        'mnemonic_wall_s': walls.seconds,
        'mnemonic_span_s': walls.span,
        'mnemonic_count': walls.count,
        for (final k in splitMnemonics) ...{
          'wall.$k': walls.seconds[k] ?? 0.0,
          'span.$k': walls.span[k] ?? 0.0,
        },
      },
    );
  }

  @override
  Future<void> tearDown(Ctx c) async {
    await _inner?.tearDown(c);
    rmrf(_profile(c));
  }
}

/// The generated 2,000-library Flutter app with the Android project of
/// [androidTemplate] and its pinned Gradle model, so `//:android` builds the
/// debug split APKs of the app `//app:app`. Made once under
/// `<scratch>/gen/<name>-android` from the plain graph generator, then
/// overlaid: the template's `android/`, `android_model.json` and
/// `pubspec.lock`, the app made visible to the root package, the Flutter 3.50.1 toolchain the template pins, and the
/// Android model and Kotlin toolchain in `MODULE.bazel`.
Future<String> androidGraphWorkspace(Ctx c, GraphSpec s) async {
  final dir = '${c.scratch}/gen/${s.name}-android';
  final stamp = File('$dir/.bench-generated');
  if (!stamp.existsSync()) {
    rmrf(dir);
    final tpl = '${c.repo}/$androidTemplate';
    writeBazelGraph(s, dir, c.repo, lock: '$tpl/pubspec.lock');
    copyTree('$tpl/android', '$dir/android');
    File('$tpl/android_model.json').copySync('$dir/android_model.json');
    overlayAndroidFiles(dir);
    stamp.writeAsStringSync(s.name);
  }
  writeBazelrcUser(dir, c.repo, [
    ...c.bazelrcLines,
    if (c.androidBazelrc != null) 'import ${c.androidBazelrc}',
  ], flutter: true);
  return dir;
}

/// Edits the generated `MODULE.bazel`, `BUILD.bazel` and `.bazelrc` of the
/// workspace at [dir] for the Android app (see [androidGraphWorkspace]).
void overlayAndroidFiles(String dir) {
  final module = File('$dir/MODULE.bazel');
  var m = module.readAsStringSync();
  const pub = 'flutter.pub(name = "deps"';
  if (!m.contains(pub)) {
    throw StateError('${module.path} has no `$pub`: the generator changed');
  }
  m = m.replaceFirst(
    pub,
    'flutter.toolchain(flutter_version = "3.50.1")\n$pub',
  );
  m = m.replaceFirst(
    'module(name = "bench_graph")',
    'module(name = "bench_graph")\n\n'
        'bazel_dep(name = "rules_kotlin", version = "2.4.20")\n'
        'bazel_dep(name = "bazel_skylib", version = "1.9.2")',
  );
  m +=
      '\nandroid_model = use_extension("@rules_flutter//flutter:android.bzl", "android_model")\n'
      'android_model.pin(model = "//:android_model.json")\n'
      'use_repo(android_model, "android_model")\n\n'
      'register_toolchains("@android_model//:kotlin_toolchain")\n';
  module.writeAsStringSync(m);
  final app = File('$dir/app/BUILD.bazel');
  const pkg = '    package_name = "app",\n';
  final a = app.readAsStringSync();
  if (!a.contains(pkg)) {
    throw StateError(
      '${app.path} has no `package_name = "app"`: the generator changed',
    );
  }
  app.writeAsStringSync(
    a.replaceFirst(pkg, '$pkg    visibility = ["//visibility:public"],\n'),
  );
  final build = File('$dir/BUILD.bazel');
  build.writeAsStringSync(
    'load("@android_model//:defs.bzl", "flutter_android_app")\n'
    '${build.readAsStringSync()}\n'
    '# The debug build as split APKs: the Dart payload is the `dart` split.\n'
    'flutter_android_app(\n'
    '    name = "android",\n'
    '    application = "//app:app",\n'
    ')\n',
  );
  final rc = File('$dir/.bazelrc');
  rc.writeAsStringSync(
    '${rc.readAsStringSync()}'
    'common --java_runtime_version=remotejdk_25\n'
    'common --tool_java_language_version=25\n'
    'common --tool_java_runtime_version=remotejdk_25\n',
  );
}

MnemonicFlow _flow(
  String id,
  String flowName,
  String target,
  EditSpec edit, {
  required bool android,
}) {
  final g = flutterMobileGraph;
  return MnemonicFlow(
    id: id,
    corpus: 'gen-${g.name}${android ? '-android' : ''}',
    flow: flowName,
    state: 'edit_body',
    tags: {'heavy', '500k', 'mobile', if (android) 'android'},
    workspace: android
        ? (c) => androidGraphWorkspace(c, g)
        : (c) => graphWorkspace(c, g),
    command: const ['build', '-c', 'dbg'],
    targets: [target],
    edits: [edit],
  );
}

/// `android.dart_split.rules` (a leaf body edit, then `bazel build -c dbg
/// //:android`), `android.dart_split_app.rules` (an edit of the app's own
/// `main.dart`) and `flutter.app_file.rules` (the same app-file edit,
/// building only the kernel target `//app:app`), each with the wall of every
/// action mnemonic.
List<Flow> mobileFlows() => [
  _flow(
    'android.dart_split.rules',
    'android_dart_split',
    '//:android',
    _leafBody,
    android: true,
  ),
  _flow(
    'android.dart_split_app.rules',
    'android_dart_split',
    '//:android',
    _appBody,
    android: true,
  ),
  _flow(
    'flutter.app_file.rules',
    'debug_app_edit',
    '//app:app',
    _appBody,
    android: false,
  ),
];

// ---------------------------------------------------------------------------
// The iOS simulator app.

/// The 500-library Flutter graph (about 125,000 lines) the iOS simulator
/// flows build. The hosted macOS runners have 3 cores and 7 GB, so this tier
/// is a quarter of the Android one (2,000 libraries); the flows and the
/// mnemonics line up, the walls do not.
final flutterIosGraph = GraphSpec(
  libraries: 500,
  methods: GraphSpec.methodsFor(125000, 500),
  flutter: true,
);

/// The mnemonics of the iOS simulator chain, in the order an edit runs them:
/// the Dart kernel, its link, the debug assets, then rules_apple's bundle
/// (`BundleApp`) and its signing step (`ProcessAndSign`), which are most of
/// the wall of an edit.
const iosSplitMnemonics = [
  'DartKernel',
  'DartKernelBig',
  'DartKernelLink',
  'FlutterIOSDebugAssets',
  'BundleApp',
  'BundleTreeApp',
  'ProcessAndSign',
];

/// The iOS project (`ios/Runner`, the Swift runner `flutter create` writes)
/// and the pinned pub lock of the template workspace the generated app is
/// built with.
const iosTemplate = 'rules_flutter/e2e/ios_example';

/// The bundle id of the generated app.
const iosBundleId = 'com.rulesflutter.bench.ios';

/// The Apple modules the generated app needs, by the names of their
/// `bazel_dep`s in the template's `MODULE.bazel`: the overlay copies those
/// lines (versions included), so the generated app cannot drift from the
/// template the rules' own CI builds.
const iosAppleModules = [
  'apple_support',
  'rules_apple',
  'rules_cc',
  'rules_swift',
  'platforms',
];

/// The `bazel_dep` lines of [iosAppleModules] in [moduleBazel] (the text of
/// the template's `MODULE.bazel`), in that order. Throws a [StateError] that
/// names a module the template no longer declares.
List<String> appleDepLines(String moduleBazel) {
  return [
    for (final name in iosAppleModules)
      RegExp(
            '^bazel_dep\\(name = "$name", [^\\n]*\\)\\s*\$',
            multiLine: true,
          ).firstMatch(moduleBazel)?.group(0)?.trim() ??
          (throw StateError(
            'the template MODULE.bazel has no `bazel_dep(name = "$name", ...)`: '
            'the iOS overlay copies it',
          )),
  ];
}

/// The flags of a simulator build: debug, the arm64 simulator slice.
const iosSimulatorFlags = ['-c', 'dbg', '--ios_multi_cpus=sim_arm64'];

/// Whether the host is a Mac. A test replaces it.
bool Function() hostIsMacOS = () => Platform.isMacOS;

/// Throws [NotAvailable] unless the host can build an iOS simulator app: a
/// Mac with Xcode's `simctl`. The Linux harness and the unit tests reach
/// the flows through this and record `not_available` rows.
Future<void> requireIosSimulator(Ctx c) async {
  if (!hostIsMacOS()) {
    throw const NotAvailable('the iOS simulator flows run on macOS only');
  }
  final r = await runCmd(
    Cmd(['xcrun', '--find', 'simctl'], cwd: c.scratch, env: c.stockEnv),
  );
  if (!r.ok) {
    throw NotAvailable('no Xcode simctl on this Mac: ${r.tail(3)}');
  }
}

/// The generated Flutter app with the iOS project of [iosTemplate], so
/// `//:ios` builds the simulator app of `//app:app`. Made once under
/// `<scratch>/gen/<name>-ios` from the plain graph generator, then overlaid
/// (see [overlayIosFiles]).
Future<String> iosGraphWorkspace(Ctx c, GraphSpec s) async {
  final dir = '${c.scratch}/gen/${s.name}-ios';
  final stamp = File('$dir/.bench-generated');
  if (!stamp.existsSync()) {
    rmrf(dir);
    final tpl = '${c.repo}/$iosTemplate';
    writeBazelGraph(s, dir, c.repo, lock: '$tpl/pubspec.lock');
    copyTree('$tpl/ios', '$dir/ios');
    overlayIosFiles(
      dir,
      appleDepLines(File('$tpl/MODULE.bazel').readAsStringSync()),
    );
    stamp.writeAsStringSync(s.name);
  }
  writeBazelrcUser(dir, c.repo, c.bazelrcLines, flutter: true);
  return dir;
}

/// Edits the generated `MODULE.bazel`, `BUILD.bazel` and `app/BUILD.bazel`
/// of the workspace at [dir] for the iOS app (see [iosGraphWorkspace]): the
/// Apple modules ([appleDeps]), the iOS engine repository, the app visible to the root
/// package, and a `flutter_ios_app` over it.
void overlayIosFiles(String dir, List<String> appleDeps) {
  final module = File('$dir/MODULE.bazel');
  var m = module.readAsStringSync();
  const hub = 'use_repo(flutter, "deps", "flutter_toolchains")';
  if (!m.contains(hub)) {
    throw StateError('${module.path} has no `$hub`: the generator changed');
  }
  m = m.replaceFirst(
    hub,
    'use_repo(flutter, "deps", "flutter_ios_engine", "flutter_toolchains")',
  );
  const head = 'module(name = "bench_graph")';
  if (!m.contains(head)) {
    throw StateError('${module.path} has no `$head`: the generator changed');
  }
  m = m.replaceFirst(head, '$head\n\n${appleDeps.join('\n')}');
  module.writeAsStringSync(m);
  final app = File('$dir/app/BUILD.bazel');
  const pkg = '    package_name = "app",\n';
  final a = app.readAsStringSync();
  if (!a.contains(pkg)) {
    throw StateError(
      '${app.path} has no `package_name = "app"`: the generator changed',
    );
  }
  app.writeAsStringSync(
    a.replaceFirst(pkg, '$pkg    visibility = ["//visibility:public"],\n'),
  );
  final build = File('$dir/BUILD.bazel');
  build.writeAsStringSync(
    'load("@rules_flutter//flutter:ios.bzl", "flutter_ios_app")\n'
    '${build.readAsStringSync()}\n'
    '# The debug simulator app: the Dart payload is App.framework.\n'
    'flutter_ios_app(\n'
    '    name = "ios",\n'
    '    application = "//app:app",\n'
    '    bundle_id = "$iosBundleId",\n'
    ')\n',
  );
}

/// rules_apple's tree-artifact outputs: the `.app` is a directory bundled and
/// signed by one `BundleTreeApp` action that clones files (APFS) instead of
/// zipping, unzipping and re-zipping the whole app.
const iosTreeArtifactFlags = [
  '--@rules_apple//apple/build_settings:use_tree_artifacts_outputs=true',
];

MnemonicFlow _iosFlow(
  String id,
  String flowName,
  String state,
  EditSpec edit, {
  List<String> flags = const [],
}) {
  final g = flutterIosGraph;
  return MnemonicFlow(
    id: id,
    corpus: 'gen-${g.name}-ios',
    flow: flowName,
    state: state,
    tags: const {'heavy', '125k', 'mobile', 'ios', 'macos', 'on_request'},
    workspace: (c) => iosGraphWorkspace(c, g),
    command: ['build', ...iosSimulatorFlags, ...flags],
    targets: const ['//:ios'],
    edits: [edit],
    splitMnemonics: iosSplitMnemonics,
    precheck: requireIosSimulator,
  );
}

/// The iOS simulator edit flows, each `bazel build -c dbg
/// --ios_multi_cpus=sim_arm64 //:ios` after one edit, with the wall of every
/// action mnemonic: `ios.sim_body.rules` (a leaf body edit),
/// `ios.sim_api.rules` (a public function appended to the leaf) and
/// `ios.sim_app.rules` (an edit of the app's own `main.dart`). Build only:
/// the rules have no `bazel run` or install path for the simulator (the
/// README installs with `xcrun simctl`), so there is no first-frame flow.
/// They run on macOS and record `not_available` anywhere else; tagged
/// `on_request`, so `--flows=all` leaves them out.
List<Flow> iosFlows() => [
  _iosFlow('ios.sim_body.rules', 'ios_sim_edit', 'edit_body', _leafBody),
  _iosFlow(
    'ios.sim_api.rules',
    'ios_sim_edit',
    'edit_api',
    const EditSpec('$leafDir/lib/x.dart', EditKind.api),
  ),
  _iosFlow('ios.sim_app.rules', 'ios_sim_edit', 'edit_body_app', _appBody),
  _iosFlow(
    'ios.sim_body.tree',
    'ios_sim_edit',
    'edit_body',
    _leafBody,
    flags: iosTreeArtifactFlags,
  ),
  _iosFlow(
    'ios.sim_app.tree',
    'ios_sim_edit',
    'edit_body_app',
    _appBody,
    flags: iosTreeArtifactFlags,
  ),
];
