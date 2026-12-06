import 'package:perf/src/flow.dart';
import 'package:perf/src/flows/catalogue.dart';
import 'package:perf/src/flows/common.dart';
import 'package:perf/src/flows/dart_binary.dart';
import 'package:test/test.dart';

void main() {
  final flows = {for (final f in binaryFlows()) f.id: f as BazelFlow};

  test('the binary flow ids', () {
    expect(flows.keys, [
      'dart.bin_exe.body.rules',
      'dart.bin_exe.api.rules',
      'dart.bin_exe_link.body.rules',
      'dart.bin_exe_link.api.rules',
      'dart.bin_kernel.body.rules',
      'dart.bin_kernel.api.rules',
      'dart.bin_auto_kernel.body.rules',
      'dart.bin_auto_kernel.api.rules',
      'dart.test1.body.rules',
    ]);
  });

  test('the catalogue registers them once, with unique ids', () {
    final ids = [for (final f in catalogue()) f.id];
    expect(ids.toSet(), hasLength(ids.length));
    expect(ids, containsAll(flows.keys));
    expect(
      selectBinary(catalogue()).map((f) => f.id),
      containsAll(flows.keys.where((i) => i != 'dart.test1.body.rules')),
    );
  });

  test('each flow builds its target after the right edit', () {
    const targets = {
      'dart.bin_exe': '//bin:exe_src',
      'dart.bin_exe_link': '//bin:exe_link',
      'dart.bin_kernel': '//bin:kernel',
      'dart.bin_auto_kernel': '//bin:auto',
    };
    for (final MapEntry(:key, :value) in targets.entries) {
      final body = flows['$key.body.rules']!;
      final api = flows['$key.api.rules']!;
      expect(body.command, ['build']);
      expect(body.targets, [value]);
      expect(body.edits.single.kind, EditKind.body);
      expect(body.state, 'edit_body');
      expect(api.targets, [value]);
      expect(api.edits.single.kind, EditKind.api);
      expect(api.state, 'edit_api');
    }
  });

  test('the one-test flow runs one test, not the twenty', () {
    final t = flows['dart.test1.body.rules']!;
    expect(t.command, ['test']);
    expect(t.targets, ['//tests:t0_test']);
    expect(t.flow, 'test_after_edit');
    expect(t.edits.single.kind, EditKind.body);
  });

  test('all share one generated workspace and are warm heavy flows', () {
    for (final f in flows.values) {
      expect(f.corpus, 'gen-${dartBinGraph.name}');
      expect(f.warm, isTrue);
      expect(f.tags, containsAll(['heavy', 'binary']));
      expect(f.tool, 'rules_dart');
    }
    expect(dartBinGraph.binary, isTrue);
    expect(dartBinGraph.packageTest, isFalse);
  });
}

/// The flows a `tag:binary` selection holds.
Iterable<Flow> selectBinary(List<Flow> all) =>
    all.where((f) => f.tags.contains('binary'));
