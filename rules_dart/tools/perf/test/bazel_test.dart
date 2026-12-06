import 'dart:convert';
import 'dart:io';

import 'package:perf/src/bazel.dart';
import 'package:test/test.dart';

void main() {
  test('elapsed time is the last one Bazel printed', () {
    expect(
      elapsedSeconds(
        'INFO: Elapsed time: 2.5s, Critical Path: 1s\nINFO: Elapsed time: 0.815s, Critical Path: 0.1s',
      ),
      0.815,
    );
    expect(elapsedSeconds('nothing'), isNull);
  });

  test('the analyzed counts, with and without aspects', () {
    expect(
      analyzedCounts(
        'INFO: Analyzed 8 targets (0 packages loaded, 12 targets configured).',
      ),
      (targets: 8, configured: 12, aspects: null),
    );
    expect(
      analyzedCounts(
        'INFO: Analyzed 522 targets (0 packages loaded, 5226 targets configured, 2760 aspect applications).',
      ),
      (targets: 522, configured: 5226, aspects: 2760),
    );
    expect(analyzedCounts('INFO: Build completed'), isNull);
  });

  test('actions are counted by mnemonic, cache hits apart', () {
    final log = [
      {
        'mnemonic': 'DartKernel',
        'cacheHit': false,
        'commandArgs': ['a {b} "c"'],
      },
      {'mnemonic': 'DartKernel', 'cacheHit': true},
      {'mnemonic': 'DartKernelLink', 'cacheHit': false},
    ].map((m) => const JsonEncoder.withIndent('  ').convert(m)).join('\n');
    expect(mnemonics(log), {
      'DartKernel': 1,
      'DartKernel (cached)': 1,
      'DartKernelLink': 1,
    });
    expect(mnemonicsOfFile('/nonexistent/exec.json'), isEmpty);
  });

  test('build phases and module extensions from a gzipped profile', () {
    final dir = Directory.systemTemp.createTempSync('profile');
    addTearDown(() => dir.deleteSync(recursive: true));
    final events = [
      {'cat': 'build phase marker', 'name': 'Launch Blaze', 'ts': 0},
      {
        'cat': 'build phase marker',
        'name': 'Load and analyze dependencies',
        'ts': 1000000,
      },
      {'cat': 'build phase marker', 'name': 'Complete build', 'ts': 3500000},
      {
        'name': 'evaluate module extension pub in @@ai_rules_dart+//dart/pub:extensions.bzl%pub',
        'ts': 1000,
        'dur': 250000,
      },
      {'name': 'other', 'ts': 3600000, 'dur': 400000},
    ];
    final f = File('${dir.path}/p.json.gz')
      ..writeAsBytesSync(
        gzip.encode(utf8.encode(jsonEncode({'traceEvents': events}))),
      );
    final read = profileEvents(f.path);
    expect(phaseSeconds(read), {
      'Launch Blaze': 1.0,
      'Load and analyze dependencies': 2.5,
      'Complete build': 0.5,
    });
    expect(extensionSeconds(read, 'extensions.bzl%pub'), 0.25);
  });

  group('profile attribution', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('attr'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('the critical path, spawns, handleDiffs and largest action', () {
      // Trimmed from the profile of a warm `bazel build //bin:exe_link`
      // after a leaf body edit (Bazel 9.3.0, 2,000-library tier).
      final file = File('${dir.path}/exe_link.profile.json.gz')
        ..writeAsBytesSync(gzip.encode(utf8.encode(_recordedProfile)));
      final s = summarizeProfile(profileEvents(file.path));
      expect(s.criticalPath, {
        '?': 0.001,
        'DartCompile': 3.924,
        'DartKernel': 3.72,
        'DartKernelLink': 0.298,
      });
      expect(s.spawns, {
        'BazelWorkspaceStatusAction': 1,
        'DartCompile': 1,
        'DartImportCheck': 1,
        'DartKernel': 2,
        'DartKernelLink': 1,
        'DartLinkCheck': 1,
      });
      // The exact `handleDiffs` event, not its two variants.
      expect(s.handleDiffs, 0.173);
      expect(s.largest, (
        mnemonic: 'DartCompile',
        description: 'Compiling Dart exe @@//bin:exe_link',
        seconds: 3.924,
      ));
      final extra = profileExtra(file.path);
      expect(extra.keys, [
        'critical_path_s',
        'spawns',
        'handle_diffs_s',
        'largest_action',
      ]);
      expect((extra['largest_action'] as Map)['mnemonic'], 'DartCompile');
    });

    test('a profile without actions has no largest action', () {
      final s = summarizeProfile(const []);
      expect(s.largest, isNull);
      expect(s.criticalPath, isEmpty);
      expect(s.handleDiffs, 0);
      expect(profileExtraOf(s)['largest_action'], isNull);
    });
  });
}

const _recordedProfile =
    r'''{"traceEvents":[{"cat":"build phase marker","name":"Launch Blaze","ph":"X","ts":-10000,"dur":10000},{"cat":"build phase marker","name":"Initialize command","ph":"i","ts":0},{"cat":"general information","name":"handleDiffsWithMissingDiffInformation","ph":"X","ts":17333,"dur":167660},{"cat":"general information","name":"handleDiffs","ph":"X","ts":12393,"dur":172852},{"cat":"build phase marker","name":"Evaluate target patterns","ph":"i","ts":198788},{"cat":"build phase marker","name":"Load, analyze dependencies and build artifacts","ph":"i","ts":204653},{"cat":"action processing","name":"BazelWorkspaceStatusAction stable-status.txt","ph":"X","ts":262536,"dur":2302,"args":{"mnemonic":"BazelWorkspaceStatusAction"}},{"cat":"action processing","name":"Compiling Dart kernel module l0/p0_0/p0_0.kmod","ph":"X","ts":310978,"dur":48854,"args":{"mnemonic":"DartKernel"}},{"cat":"action processing","name":"Linking Dart kernel @@//bin:exe_link","ph":"X","ts":386292,"dur":292343,"args":{"mnemonic":"DartKernelLink"}},{"cat":"action processing","name":"Checking //bin:exe_link for dart:mirrors before linking its modules","ph":"X","ts":322667,"dur":1117317,"args":{"mnemonic":"DartLinkCheck"}},{"cat":"action processing","name":"Checking Dart imports of //l0/p0_0:p0_0","ph":"X","ts":309172,"dur":2827052,"args":{"mnemonic":"DartImportCheck"}},{"cat":"action processing","name":"Compiling Dart kernel @@//bin:exe_link","ph":"X","ts":681401,"dur":3670191,"args":{"mnemonic":"DartKernel"}},{"cat":"action processing","name":"Compiling Dart exe @@//bin:exe_link","ph":"X","ts":4352078,"dur":3923636,"args":{"mnemonic":"DartCompile"}},{"cat":"build phase marker","name":"Complete build","ph":"i","ts":8299657},{"cat":"critical path component","name":"action 'Compiling Dart kernel module l0/p0_0/p0_0.kmod'","ph":"X","ts":309881,"dur":49873,"args":{"tid":71}},{"cat":"critical path component","name":"action 'Compiling Dart kernel module l1/p1_13/p1_13.kmod'","ph":"X","ts":360728,"dur":1264,"args":{"tid":71}},{"cat":"critical path component","name":"action 'Linking Dart kernel @@//bin:exe_link'","ph":"X","ts":379741,"dur":297918,"args":{"tid":71}},{"cat":"critical path component","name":"action 'Compiling Dart kernel @@//bin:exe_link'","ph":"X","ts":681127,"dur":3670383,"args":{"tid":71}},{"cat":"critical path component","name":"action 'Compiling Dart exe @@//bin:exe_link'","ph":"X","ts":4351839,"dur":3923778,"args":{"tid":71}},{"cat":"critical path component","name":"runfiles for //bin:exe_link","ph":"X","ts":8276148,"dur":182,"args":{"tid":71}}]}''';
