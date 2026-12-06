import 'dart:io';

import 'package:perf/bench.dart';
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

  group('the iOS simulator flows', () {
    test('ids, command, targets, edits and tags', () {
      final flows = {for (final f in iosFlows()) f.id: f as MnemonicFlow};
      expect(flows.keys, [
        'ios.sim_body.rules',
        'ios.sim_api.rules',
        'ios.sim_app.rules',
        'ios.sim_body.tree',
        'ios.sim_app.tree',
      ]);
      for (final f in flows.values) {
        expect(f.command.take(4), [
          'build',
          '-c',
          'dbg',
          '--ios_multi_cpus=sim_arm64',
        ]);
        expect(
          f.command.skip(4),
          f.id.endsWith('.tree') ? iosTreeArtifactFlags : isEmpty,
        );
        expect(f.targets, ['//:ios']);
        expect(f.corpus, endsWith('-ios'));
        expect(f.tags, containsAll(['ios', 'macos', 'on_request', 'mobile']));
        expect(f.splitMnemonics, iosSplitMnemonics);
        expect(f.warm, isTrue);
        expect(f.tool, 'rules_flutter');
        expect(f.precheck, isNotNull);
      }
      expect(flows['ios.sim_body.rules']!.edits.single.kind, EditKind.body);
      expect(
        flows['ios.sim_body.rules']!.edits.single.file,
        'l0/p0_0/lib/x.dart',
      );
      expect(flows['ios.sim_api.rules']!.edits.single.kind, EditKind.api);
      expect(
        flows['ios.sim_app.rules']!.edits.single.file,
        'app/lib/main.dart',
      );
    });

    test('the catalogue registers them, and `all` leaves them out', () {
      final all = catalogue();
      final ids = [for (final f in all) f.id];
      expect(ids, containsAll(['ios.sim_body.rules', 'ios.sim_api.rules']));
      expect(ids.toSet(), hasLength(ids.length));
      final selected = selectFlows(all, 'all').map((f) => f.id);
      expect(selected, isNot(contains('ios.sim_body.rules')));
      expect(selectFlows(all, 'tag:ios').map((f) => f.id), [
        'ios.sim_body.rules',
        'ios.sim_api.rules',
        'ios.sim_app.rules',
        'ios.sim_body.tree',
        'ios.sim_app.tree',
      ]);
    });

    test('they are not available on a host that is not a Mac', () async {
      final was = hostIsMacOS;
      addTearDown(() => hostIsMacOS = was);
      hostIsMacOS = () => false;
      final c = Ctx(
        repo: '/repo',
        scratch: Directory.systemTemp.createTempSync('ios_scratch').path,
        bazel: const ['bazel'],
        stockEnv: const {},
        runs: 1,
        noisyLoad: 1,
      );
      addTearDown(() => Directory(c.scratch).deleteSync(recursive: true));
      final flow = iosFlows().first;
      await expectLater(
        flow.setUp(c),
        throwsA(
          isA<NotAvailable>().having(
            (e) => e.reason,
            'reason',
            contains('macOS'),
          ),
        ),
      );
      final rows = await measureArms(flow, c);
      expect(rows.single.status, 'not_available');
      expect(rows.single.notes, contains('NOT AVAILABLE HERE'));
    });

    test('the overlay adds the Apple modules, the engine and the app', () {
      final dir = Directory.systemTemp.createTempSync('ios_overlay');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/MODULE.bazel').writeAsStringSync(
        'module(name = "bench_graph")\n\n'
        'flutter = use_extension("@rules_flutter//flutter:extensions.bzl", "flutter")\n'
        'flutter.pub(name = "deps", lock = "//:pubspec.lock")\n'
        'use_repo(flutter, "deps", "flutter_toolchains")\n',
      );
      File('${dir.path}/BUILD.bazel')
          .writeAsStringSync('exports_files(["pubspec.lock"])\n');
      Directory('${dir.path}/app').createSync();
      File('${dir.path}/app/BUILD.bazel').writeAsStringSync(
        'flutter_application(\n    name = "app",\n    package_name = "app",\n)\n',
      );
      overlayIosFiles(dir.path, const [
        'bazel_dep(name = "rules_apple", version = "9.9.9")',
        'bazel_dep(name = "rules_swift", version = "8.8.8")',
      ]);
      final m = File('${dir.path}/MODULE.bazel').readAsStringSync();
      expect(m, contains('bazel_dep(name = "rules_apple", version = "9.9.9")'));
      expect(m, contains('bazel_dep(name = "rules_swift"'));
      expect(
        m,
        contains(
          'use_repo(flutter, "deps", "flutter_ios_engine", "flutter_toolchains")',
        ),
      );
      final b = File('${dir.path}/BUILD.bazel').readAsStringSync();
      expect(
        b,
        startsWith(
          'load("@rules_flutter//flutter:ios.bzl", "flutter_ios_app")',
        ),
      );
      expect(b, contains('application = "//app:app"'));
      expect(b, contains('bundle_id = "$iosBundleId"'));
      expect(
        File('${dir.path}/app/BUILD.bazel').readAsStringSync(),
        contains('visibility = ["//visibility:public"]'),
      );
    });

    test('the overlay names a generator that no longer matches', () {
      final dir = Directory.systemTemp.createTempSync('ios_overlay');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/MODULE.bazel')
          .writeAsStringSync('module(name = "bench_graph")\n');
      expect(
        () => overlayIosFiles(dir.path, const []),
        throwsA(
          isA<StateError>().having(
            (e) => '$e',
            'message',
            contains('use_repo'),
          ),
        ),
      );
    });

    const template =
        'module(name = "t")\n'
        'bazel_dep(name = "ai_rules_flutter", version = "0.0.0", repo_name = "rules_flutter")\n'
        'bazel_dep(name = "apple_support", version = "2.9.1")\n'
        'bazel_dep(name = "rules_apple", version = "5.2.0")\n'
        'bazel_dep(name = "rules_cc", version = "0.2.26")\n'
        'bazel_dep(name = "rules_swift", version = "4.1.2", repo_name = "build_bazel_rules_swift")\n'
        'bazel_dep(name = "platforms", version = "1.1.0")\n'
        'bazel_dep(name = "llvm", version = "0.8.19", dev_dependency = True)\n';

    test('the Apple modules are the template\'s own lines', () {
      expect(appleDepLines(template), [
        'bazel_dep(name = "apple_support", version = "2.9.1")',
        'bazel_dep(name = "rules_apple", version = "5.2.0")',
        'bazel_dep(name = "rules_cc", version = "0.2.26")',
        'bazel_dep(name = "rules_swift", version = "4.1.2", repo_name = "build_bazel_rules_swift")',
        'bazel_dep(name = "platforms", version = "1.1.0")',
      ]);
    });

    test('a template without one of them names it', () {
      expect(
        () => appleDepLines(template.replaceAll('rules_cc', 'rules_cx')),
        throwsA(
          isA<StateError>().having(
            (e) => '$e',
            'message',
            contains('rules_cc'),
          ),
        ),
      );
    });
  });
}
