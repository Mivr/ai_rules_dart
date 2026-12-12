import 'dart:io';

import 'package:perf/src/flow.dart';
import 'package:perf/src/flows/app61k.dart';
import 'package:perf/src/flows/catalogue.dart';
import 'package:perf/src/flows/common.dart';
import 'package:perf/src/profile.dart';
import 'package:test/test.dart';

void main() {
  final flows = {for (final f in app61kFlows()) f.id: f as BazelFlow};

  test('the flow ids, registered once in the catalogue', () {
    expect(flows.keys, [
      'app61k.big_body.rules',
      'app61k.models_api.rules',
      'app61k.models_member.rules',
      'app61k.models_name.rules',
      'app61k.feature_body.rules',
      'app61k.test_body.rules',
      'app61k.lint_body.rules',
      'app61k.lint_api.rules',
      'app61k.lint_dep_api.rules',
      'app61k.lint_feature_body.rules',
      'app61k.cold_body.rules',
    ]);
    final ids = [for (final f in catalogue()) f.id];
    expect(ids.toSet(), hasLength(ids.length));
    expect(ids, containsAll(flows.keys));
  });

  test('every flow is on request only, so --flows=all leaves it out', () {
    for (final f in flows.values) {
      expect(f.tags, containsAll(['heavy', '61k', 'on_request']));
    }
  });

  test('the edited files exist in the plan and hold the anchor', () {
    final big = app61kPlan.pkg(bigName);
    expect(bigBody.file, startsWith('pkgs/core_big/lib/src/d'));
    expect(bigBody.file, endsWith('/f${big.split.main - 1}.dart'));
    expect(modelApi.file, 'pkgs/api_models/lib/src/d0/f0.dart');
    expect(modelApi.to, contains('{n}'));
    expect(modelMember.file, 'pkgs/api_models/lib/src/d0/f5.dart');
    expect(modelMember.to, contains('{n}'));
    expect(callable(app61kPlan.pkg(modelsName)), isNot(contains(5)));
    expect(modelName.kind, EditKind.api);
    expect(featureBody.file, startsWith('features/feat'));
    expect(testBody.file, endsWith('/tests/t0_test.dart'));
    expect(testedFeature.tests, greaterThan(0));
    // The edited model file is one the importers call into.
    final importer = app61kPlan.modelImporters.first;
    expect(callable(app61kPlan.pkg(modelsName)), contains(0));
    expect(importer.deps, contains(modelsName));
    expect(
      mainSource(app61kPlan, app61kPlan.pkg(modelsName), 0),
      contains(modelApi.anchor),
    );
    expect(
      mainSource(app61kPlan, big, big.split.main - 1),
      contains(app61kAnchor),
    );
  });

  test('commands and targets', () {
    expect(flows['app61k.big_body.rules']!.command, ['build', '-c', 'dbg']);
    expect(flows['app61k.big_body.rules']!.targets, ['//app:app']);
    expect(flows['app61k.test_body.rules']!.command, ['test']);
    expect(
      flows['app61k.test_body.rules']!.targets.single,
      endsWith(':t0_test'),
    );
    for (final id in [
      'app61k.lint_body.rules',
      'app61k.lint_api.rules',
      'app61k.lint_dep_api.rules',
      'app61k.lint_feature_body.rules',
    ]) {
      expect(flows[id]!.command, ['build', ...analyzeOnly]);
    }
    expect(flows['app61k.lint_dep_api.rules']!.targets, ['//pkgs/core_big']);
    expect(app61kPlan.pkg(bigName).deps, contains(modelsName));
    expect(
      flows['app61k.lint_feature_body.rules']!.targets.single,
      '//${pkgDir(editedFeature)}',
    );
    expect(featureBody.file, startsWith(pkgDir(editedFeature)));
    expect(bigApi.file, bigBody.file);
    expect(flows['app61k.cold_body.rules']!.coldServer, isTrue);
    expect(flows['app61k.big_body.rules']!.coldServer, isFalse);
  });

  test('another rule archive spec makes another workspace', () async {
    final dir = Directory.systemTemp.createTempSync('app61kws');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/rules_dart/tools/perf/data/app61k.pubspec.lock')
      ..createSync(recursive: true)
      ..writeAsStringSync('packages:\n');
    const dart =
        'dart@0.43.0:sha256-1tbs4dP7uPW+xVcAqME/P5NRsZChLMjD96gUEQoGbSo=';
    const other =
        'dart@0.42.0:sha256-b9Kb3rgjVt+H98PUxNXh6Ij48Vs8DzwW3FNR3g3FKD0=';
    Future<String> make(String? spec) => app61kWorkspace(
      Ctx(
        repo: dir.path,
        scratch: '${dir.path}/scratch',
        bazel: const ['bazel'],
        stockEnv: const {},
        runs: 1,
        noisyLoad: 1000,
        options: {if (spec != null) 'rules_archives': spec},
      ),
      profile: const AppProfile.tiny(),
    );

    final first = await make(dart);
    expect(File('$first/MODULE.bazel').readAsStringSync(), contains('0.43.0'));
    // The same spec keeps the workspace: a marker file survives.
    File('$first/marker').writeAsStringSync('x');
    expect(await make(dart), first);
    expect(File('$first/marker').existsSync(), isTrue);
    // Another spec, in the same directory name, is made again.
    expect(await make(other), first);
    expect(File('$first/marker').existsSync(), isFalse);
    final module = File('$first/MODULE.bazel').readAsStringSync();
    expect(module, contains('rules_dart-v0.42.0'));
    expect(module, isNot(contains('0.43.0')));
  });
}
