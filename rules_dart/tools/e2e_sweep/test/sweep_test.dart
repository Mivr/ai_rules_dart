import 'dart:io';

import 'package:e2e_sweep/sweep.dart';
import 'package:test/test.dart';

void main() {
  group('failureNote', () {
    test('prefers the runner complaint', () {
      const log = '''
Starting local Bazel server
ERROR: something else
spec /x/e2e.yaml: command "test" exited 1:
more
''';
      expect(failureNote(log), 'command "test" exited 1:');
    });

    test('falls back to the first Bazel error, then the last line', () {
      expect(failureNote('INFO: x\nERROR: boom\nINFO: y\n'), 'ERROR: boom');
      expect(failureNote('a\nb\n'), 'b');
      expect(failureNote(''), 'no output');
    });

    test('cuts a long line', () {
      expect(failureNote('ERROR: ${'x' * 400}').length, 160);
    });
  });

  group('renderTable', () {
    const rows = [
      SweepResult(
        module: 'rules_dart',
        name: 'a',
        outcome: Outcome.passed,
        seconds: 3,
        note: '',
      ),
      SweepResult(
        module: 'rules_flutter',
        name: 'b|c',
        outcome: Outcome.skipped,
        seconds: 0,
        note: 'needs a Mac | or a device',
      ),
      SweepResult(
        module: 'rules_flutter',
        name: 'd',
        outcome: Outcome.failed,
        seconds: 9,
        note: 'boom',
        inCi: false,
      ),
    ];

    test('has one row per result and the counts', () {
      final table = renderTable(rows);
      expect(table, contains('| rules_dart/a | PASS | 3 | yes |  |'));
      expect(table, contains(r'needs a Mac \| or a device'));
      expect(
        table,
        contains(
          'Total 3: 1 passed, 1 failed, 1 cannot run on this host, '
          '0 need a step first, 0 not workspaces; '
          '1 workspaces no workflow names.',
        ),
      );
    });
  });

  group('host plans', () {
    const plan = HostPlan(commands: ['first one', 'the third']);
    const needs = HostPlan(
      needs: Prerequisite(
        step: 'flutter pub get',
        output: 'ios/Flutter/Generated.xcconfig',
        how: 'run it',
      ),
    );

    test('a plan passes its commands to the runner, in its order', () {
      expect(planArguments(plan), [
        '--command=first one',
        '--command=the third',
      ]);
      expect(planArguments(const HostPlan()), isEmpty);
      expect(planArguments(null), isEmpty);
      expect(planNote(plan), 'the 2 commands this host runs');
      expect(planNote(null), '');
    });

    test('a missing step is named until its output exists', () {
      final ws = Directory.systemTemp.createTempSync('sweep_plan_');
      addTearDown(() => ws.deleteSync(recursive: true));
      expect(
        missingStep(needs, ws.path),
        'needs flutter pub get first (no ios/Flutter/Generated.xcconfig): '
        'run it',
      );
      File('${ws.path}/ios/Flutter/Generated.xcconfig')
        ..createSync(recursive: true)
        ..writeAsStringSync('FLUTTER_ROOT=/sdk\n');
      expect(missingStep(needs, ws.path), isNull);
      expect(missingStep(plan, ws.path), isNull);
      expect(missingStep(null, ws.path), isNull);
    });

    test('Linux runs the analyses and refusals of ios_path_plugin', () {
      final plan = linuxPlans['rules_flutter/ios_path_plugin']!;
      expect(plan.commands, hasLength(13));
      expect(plan.needs, isNull);
      expect(plan.commands.where((c) => c.contains('analyse')), hasLength(6));
      // Six refusals, and the pin target still building while the model is refused.
      expect(
        plan.commands.where((c) => c.endsWith('is refused')),
        hasLength(7),
      );
      expect(planArguments(plan), [
        for (final c in plan.commands) '--command=$c',
      ]);
    });

    test('Linux runs part of ios_pods and holds apple_pin for its step', () {
      expect(linuxPlans['rules_flutter/ios_pods']!.commands, hasLength(11));
      expect(linuxPlans['rules_flutter/ios_pods']!.needs, isNull);
      expect(
        linuxPlans['rules_flutter/apple_pin']!.needs!.step,
        'flutter pub get',
      );
      for (final id in linuxPlans.keys) {
        expect(hostSkips.containsKey(id), isFalse, reason: id);
      }
    });

    test('Linux runs ios_lock_refusals but its simulator builds', () {
      final HostPlan plan = linuxPlans['rules_flutter/ios_lock_refusals']!;
      expect(plan.commands, hasLength(13));
      expect(plan.commands.where((c) => c.contains('simulator')), isEmpty);
      expect(plan.commands.where((c) => c.contains('on a Mac')), isEmpty);
      expect(plan.needs, isNull);
    });

    test('a step not taken is a NEEDS row, counted apart from failures', () {
      const rows = [
        SweepResult(
          module: 'rules_flutter',
          name: 'apple_pin',
          outcome: Outcome.needsStep,
          seconds: 0,
          note: 'needs flutter pub get first',
        ),
      ];
      final table = renderTable(rows);
      expect(table, contains('| rules_flutter/apple_pin | NEEDS | 0 | yes |'));
      expect(
        table,
        contains(
          '0 failed, 0 cannot run on this host, '
          '1 need a step first',
        ),
      );
    });
  });

  group('runSweep', () {
    late Directory root;
    late String runner;

    setUp(() {
      root = Directory.systemTemp.createTempSync('sweep_run_');
      for (final name in ['apple_pin', 'ios_pods', 'plain']) {
        final ws = Directory('${root.path}/rules_flutter/e2e/$name')
          ..createSync(recursive: true);
        File('${ws.path}/MODULE.bazel').writeAsStringSync('');
        File('${ws.path}/e2e.yaml').writeAsStringSync('');
      }
      // A stand-in for the module's runner: prints its arguments, one a line.
      runner = '${root.path}/runner.sh';
      File(
        runner,
      ).writeAsStringSync('#!/bin/sh\nfor a in "\$@"; do echo "\$a"; done\n');
      Process.runSync('chmod', ['+x', runner]);
    });

    tearDown(() => root.deleteSync(recursive: true));

    SweepConfig config({bool whole = false}) => SweepConfig(
      repoRoot: root.path,
      client: 'bazel',
      jobs: 1,
      logDir: '${root.path}/logs',
      timeout: const Duration(minutes: 1),
      only: const [],
      includeUnrunnable: whole,
    );

    List<String> argsOf(String name) =>
        File('${root.path}/logs/rules_flutter-$name.log').readAsLinesSync();

    test(
      'runs a plan\'s commands and holds a workspace for its step',
      () async {
        final rows = await runSweep(config(), {'rules_flutter': runner});
        final byName = {for (final r in rows) r.name: r};
        expect(byName['apple_pin']!.outcome, Outcome.needsStep);
        expect(
          File('${root.path}/logs/rules_flutter-apple_pin.log').existsSync(),
          isFalse,
        );
        expect(byName['ios_pods']!.outcome, Outcome.passed);
        expect(byName['ios_pods']!.note, 'the 11 commands this host runs');
        expect(argsOf('ios_pods').where((a) => a.startsWith('--command=')), [
          for (final c in linuxPlans['rules_flutter/ios_pods']!.commands)
            '--command=$c',
        ]);
        expect(byName['plain']!.outcome, Outcome.passed);
        expect(
          argsOf('plain').where((a) => a.startsWith('--command=')),
          isEmpty,
        );
      },
    );

    test('runs apple_pin once its step has run', () async {
      File(
          '${root.path}/rules_flutter/e2e/apple_pin/ios/Flutter/Generated.xcconfig',
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('');
      final rows = await runSweep(config(), {'rules_flutter': runner});
      expect(
        rows.firstWhere((r) => r.name == 'apple_pin').outcome,
        Outcome.passed,
      );
    });

    test('--include-unrunnable runs every spec whole', () async {
      final rows = await runSweep(config(whole: true), {
        'rules_flutter': runner,
      });
      expect(rows.map((r) => r.outcome), everyElement(Outcome.passed));
      expect(
        argsOf('ios_pods').where((a) => a.startsWith('--command=')),
        isEmpty,
      );
    });
  }, skip: Platform.isWindows ? 'the stand-in runner is a shell script' : null);

  group('namedInWorkflows', () {
    const dart = Workspace('rules_dart', 'smoke', '/x');
    const flutter = Workspace('rules_flutter', 'smoke', '/y');
    final workflows = {
      'dart-ci.yaml': 'run: bazel test //... in rules_dart/e2e/smoke',
      'flutter-ci.yaml': 'run: bazel run -- --workspace=e2e/smoke_extra',
    };

    test('matches by module family and whole name', () {
      expect(namedInWorkflows(workflows, dart), isTrue);
      expect(namedInWorkflows(workflows, flutter), isFalse);
    });
  });

  group('discover', () {
    test('lists workspaces by name and tells helpers from workspaces', () {
      final root = Directory.systemTemp.createTempSync('sweep_test_');
      addTearDown(() => root.deleteSync(recursive: true));
      for (final name in ['zeta', 'alpha', '_helper']) {
        Directory('${root.path}/rules_dart/e2e/$name')
            .createSync(recursive: true);
      }
      File('${root.path}/rules_dart/e2e/zeta/MODULE.bazel')
          .writeAsStringSync('');
      File('${root.path}/rules_dart/e2e/zeta/e2e.yaml').writeAsStringSync('');
      File('${root.path}/rules_dart/e2e/alpha/MODULE.bazel')
          .writeAsStringSync('');
      final found = discover(root.path, 'rules_dart');
      expect(found.map((w) => w.name), ['_helper', 'alpha', 'zeta']);
      expect(found.map((w) => w.isWorkspace), [false, true, true]);
      expect(found.map((w) => w.hasSpec), [false, false, true]);
      expect(found.first.id, 'rules_dart/_helper');
    });
  });
}
