import 'package:perf/src/flow.dart';
import 'package:perf/src/flows/catalogue.dart';
import 'package:perf/src/flows/common.dart';
import 'package:perf/src/flows/dart_analyze_api.dart';
import 'package:perf/src/flows/dart_binary.dart';
import 'package:test/test.dart';

void main() {
  final flows = {for (final f in analyzeApiFlows()) f.id: f as BazelFlow};

  test('the flow ids are registered once in the catalogue', () {
    expect(flows.keys, ['dart.analyze_api.rules', 'dart.analyze_body.rules']);
    final ids = [for (final f in catalogue()) f.id];
    expect(ids.toSet(), hasLength(ids.length));
    expect(ids, containsAll(flows.keys));
  });

  test('the edit kinds: a leaf API edit and a leaf body edit', () {
    final api = flows['dart.analyze_api.rules']!;
    final body = flows['dart.analyze_body.rules']!;
    expect(api.edits.single.kind, EditKind.api);
    expect(api.state, 'edit_api');
    expect(body.edits.single.kind, EditKind.body);
    expect(body.state, 'edit_body');
    expect(api.edits.single.file, body.edits.single.file);
  });

  test('both build the layer-50 library with the analyze aspect only', () {
    for (final f in flows.values) {
      expect(f.targets, ['//l50/p50_0:p50_0']);
      expect(f.command, [
        'build',
        '--aspects=@rules_dart//dart:analyze.bzl%dart_analyze',
        '--output_groups=+dart_analyze',
      ]);
      expect(f.corpus, 'gen-${dartBinGraph.name}');
      expect(f.warm, isTrue);
      expect(f.tags, containsAll(['heavy', 'analyze']));
    }
  });
}
