import 'dart:io';

import 'package:perf/src/flow.dart';
import 'package:perf/src/flows/catalogue.dart';
import 'package:perf/src/flows/common.dart';
import 'package:perf/src/flows/mobile.dart';
import 'package:test/test.dart';

Map<String, Object?> _action(
  String mnemonic,
  int durUs, {
  String cat = 'action processing',
  int ts = 1000,
}) => {
  'cat': cat,
  'name': 'Some action',
  'ph': 'X',
  'ts': ts,
  'dur': durUs,
  'args': {'mnemonic': mnemonic, 'target': '//:x'},
};

void main() {
  test('the mobile flow ids', () {
    expect(
      [for (final f in mobileFlows()) f.id],
      [
        'android.dart_split.rules',
        'android.dart_split_app.rules',
        'flutter.app_file.rules',
      ],
    );
  });

  test('the catalogue registers them once, with unique ids', () {
    final ids = [for (final f in catalogue()) f.id];
    expect(ids.toSet(), hasLength(ids.length));
    expect(
      ids,
      containsAll(['android.dart_split.rules', 'flutter.app_file.rules']),
    );
  });

  test('the android flows build the split APKs after the right edit', () {
    final flows = {for (final f in mobileFlows()) f.id: f as MnemonicFlow};
    final leaf = flows['android.dart_split.rules']!;
    expect(leaf.command, ['build', '-c', 'dbg']);
    expect(leaf.targets, ['//:android']);
    expect(leaf.edits.single.file, 'l0/p0_0/lib/x.dart');
    expect(leaf.edits.single.kind, EditKind.body);
    expect(leaf.tags, containsAll(['android', 'heavy', 'mobile']));
    final app = flows['android.dart_split_app.rules']!;
    expect(app.edits.single.file, 'app/lib/main.dart');
    final plain = flows['flutter.app_file.rules']!;
    expect(plain.targets, ['//app:app']);
    expect(plain.tags, isNot(contains('android')));
    expect(plain.corpus, isNot(endsWith('-android')));
    expect(leaf.corpus, endsWith('-android'));
    for (final f in flows.values) {
      expect(f.warm, isTrue);
      expect(f.tool, 'rules_flutter');
      expect(f.takesArms, isTrue);
    }
  });

  test('the walls of each mnemonic from a fixture profile', () {
    final w = mnemonicWalls([
      _action('DartKernel', 400000),
      _action('DartKernelLink', 600000),
      _action('RdfZip', 250000, ts: 0),
      _action('RdfZip', 250000, ts: 100000),
      _action('DartKernelLink', 0, ts: 5),
      _action('RdfApk', 1200000),
      _action('FlutterAndroidDebugAssets', 100000),
      // Not an action event, an action without a mnemonic, a begin marker.
      _action('Other', 5000000, cat: 'remote action execution'),
      {'cat': 'action processing', 'ph': 'X', 'dur': 7, 'args': {}},
      {...(_action('Begin', 1)), 'ph': 'B'},
      {'cat': 'build phase marker', 'name': 'Launch Blaze', 'ph': 'i', 'ts': 1},
    ]);
    expect(w.seconds, {
      'DartKernel': 0.4,
      'DartKernelLink': 0.6,
      'FlutterAndroidDebugAssets': 0.1,
      'RdfApk': 1.2,
      'RdfZip': 0.5,
    });
    expect(w.count['RdfZip'], 2);
    // The two RdfZip actions overlap: 0.5 s of work in 0.35 s.
    expect(w.span['RdfZip'], 0.35);
    expect(w.span['RdfApk'], 1.2);
    expect(w.count.containsKey('Other'), isFalse);
  });

  test('an empty profile has no walls', () {
    final w = mnemonicWalls(const []);
    expect(w.seconds, isEmpty);
    expect(w.count, isEmpty);
  });

  test('the Android overlay edits the generated module, build file and rc', () {
    final dir = Directory.systemTemp.createTempSync('mobile_overlay');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/MODULE.bazel').writeAsStringSync(
      'module(name = "bench_graph")\n\n'
      'flutter = use_extension("@rules_flutter//flutter:extensions.bzl", "flutter")\n'
      'flutter.pub(name = "deps", lock = "//:pubspec.lock")\n',
    );
    File('${dir.path}/BUILD.bazel')
        .writeAsStringSync('exports_files(["pubspec.lock"])\n');
    Directory('${dir.path}/app').createSync();
    File('${dir.path}/app/BUILD.bazel').writeAsStringSync(
      'flutter_application(\n    name = "app",\n    package_name = "app",\n)\n',
    );
    File('${dir.path}/.bazelrc')
        .writeAsStringSync('try-import %workspace%/.bazelrc.user\n');
    overlayAndroidFiles(dir.path);
    final m = File('${dir.path}/MODULE.bazel').readAsStringSync();
    expect(m, contains('flutter.toolchain(flutter_version = "3.50.1")'));
    expect(m, contains('android_model.pin(model = "//:android_model.json")'));
    expect(m, contains('bazel_dep(name = "rules_kotlin"'));
    final b = File('${dir.path}/BUILD.bazel').readAsStringSync();
    expect(
      b,
      startsWith('load("@android_model//:defs.bzl", "flutter_android_app")'),
    );
    expect(b, contains('application = "//app:app"'));
    expect(
      File('${dir.path}/app/BUILD.bazel').readAsStringSync(),
      contains('visibility = ["//visibility:public"]'),
    );
    expect(
      File('${dir.path}/.bazelrc').readAsStringSync(),
      contains('remotejdk_25'),
    );
  });

  test('the overlay names a generator that no longer matches', () {
    final dir = Directory.systemTemp.createTempSync('mobile_overlay');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/MODULE.bazel').writeAsStringSync('module(name = "x")\n');
    expect(
      () => overlayAndroidFiles(dir.path),
      throwsA(
        isA<StateError>().having(
          (e) => '$e',
          'message',
          contains('flutter.pub'),
        ),
      ),
    );
  });
}
