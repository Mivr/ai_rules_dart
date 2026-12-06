import 'package:perf/src/flow.dart';
import 'package:perf/src/flows/analysis.dart';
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
      'app61k.models_name.rules',
      'app61k.feature_body.rules',
      'app61k.test_body.rules',
      'app61k.lint_body.rules',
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
    expect(flows['app61k.lint_body.rules']!.command, ['build', ...aspectFlags]);
    expect(flows['app61k.cold_body.rules']!.coldServer, isTrue);
    expect(flows['app61k.big_body.rules']!.coldServer, isFalse);
  });
}
