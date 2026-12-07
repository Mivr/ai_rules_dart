import 'package:perf/src/flows/catalogue.dart';
import 'package:perf/src/ledger.dart';
import 'package:perf/src/table.dart';
import 'package:test/test.dart';

Row _r(
  String id,
  List<double> runs, {
  bool noisy = false,
  Map<String, int> m = const {},
  String status = 'ok',
  String? arm,
}) => Row(
  date: '',
  tool: 'rules_dart',
  sdk: '',
  corpus: '',
  flow: '',
  state: '',
  id: id,
  unit: id.startsWith('actions') ? 'actions' : 's',
  runs: runs,
  notes: '',
  noisy: noisy,
  mnemonics: m,
  status: status,
  arm: arm,
);

void main() {
  test('the table shows medians, ranges, ratios, exponents and noise', () {
    final md = planTable([
      _r('analysis.deep2000.rules', [2, 2, 2, 2, 2]),
      _r('analysis.deep2000.aspects', [4, 4, 4, 4, 4]),
      _r('analysis.deep5000.rules', [5, 5, 5, 5, 5]),
      _r('analysis.deep5000.aspects', [10, 10, 10, 10, 10], noisy: true),
      _r('dart.body.small.rules', [0.2, 0.1, 0.3, 0.15, 0.12]),
      _r(
        'android.dart.rules',
        [1],
        m: {'DartKernel': 1, 'RdfApk': 1, 'KotlinCompile (cached)': 3},
      ),
      _r('ios.sim_edit.rules', [], status: 'not_available'),
      _r('actions_per_source.test.rules', [0, 0, 0, 0, 0]),
    ]);
    expect(
      md,
      contains(
        '2.00 s (2.00–2.00, n=5) / 4.00 s (4.00–4.00, n=5); ratio 2.00x',
      ),
    );
    expect(md, contains('rules only 1.00, with aspects 1.00 *'));
    expect(md, contains('| 0.150 s (0.100–0.300, n=5) |'));
    expect(
      md,
      contains('none; ran: DartKernel, RdfApk; 3 actions from the cache'),
    );
    expect(md, isNot(contains('KotlinCompile')));
    expect(md, contains('0.000 actions'));
    expect(md, contains('not run'));
  });

  test('the table shows the nightly edit rows of the 2,000-library tier', () {
    final md = planTable([
      _r('dart.bin_kernel.body.rules', [0.8, 0.8, 0.9]),
      _r('dart.analyze_api.rules', [4, 5, 6]),
    ]);
    expect(
      md,
      contains(
        '| Dart: leaf edit, warm, 2,000 libraries, kernel binary, body edit '
        '| - | no same step | 0.800 s (0.800–0.900, n=3) |',
      ),
    );
    expect(md, contains('analyze check, API edit | - | no same step | 5.00 s'));
    expect(md, contains('auto binary, body edit | - | no same step | not run'));
  });

  test('the nightly edit flows exist in the catalogue', () {
    final ids = {for (final f in catalogue()) f.id};
    for (final id in [
      'dart.bin_kernel.body.rules',
      'dart.bin_kernel.api.rules',
      'dart.bin_auto_kernel.body.rules',
      'dart.bin_exe_link.body.rules',
      'dart.test1.body.rules',
      'dart.analyze_api.rules',
      'dart.analyze_body.rules',
    ]) {
      expect(ids, contains(id));
      expect(planTable([]), contains('| not run |'));
    }
  });

  test('the table shows the latest quiet ok row of an id', () {
    final rows = byId([
      _r('dart.body.small.rules', [0.2, 0.2, 0.2, 0.2, 0.2]),
      _r('dart.body.small.rules', [0.5, 0.5, 0.5, 0.5, 0.5], noisy: true),
      _r('dart.body.small.rules', [], status: 'failed'),
    ]);
    expect(rows['dart.body.small.rules']!.median, 0.2);
  });

  test('the paired table gives each arm its median and the geomean of ratios', () {
    final md = pairedTable([
      _r('dart.body.500k.rules', [10, 10, 10, 10], arm: 'a'),
      _r('dart.body.500k.rules', [5, 20, 10, 10], arm: 'b'),
    ]);
    expect(
      md,
      contains(
        '| dart.body.500k.rules | a | 10.0 s (10.0–10.0, n=4) | baseline | - |',
      ),
    );
    // ratios 0.5, 2, 1, 1: geometric mean 1.000, four pairs.
    expect(
      md,
      contains(
        '| dart.body.500k.rules | b | 10.0 s (5.00–20.0, n=4) | 1.000x (0.500–2.00) | 4 |',
      ),
    );
  });

  test('a table of unpaired rows shows no paired section, and paired rows stay out of the plan table', () {
    expect(
      pairedTable([
        _r('dart.body.500k.rules', [1, 2]),
      ]),
      '',
    );
    final md = planTable([
      _r('dart.body.500k.rules', [9, 9, 9], arm: 'a'),
      _r('dart.body.500k.rules', [1, 1, 1], arm: 'b'),
    ]);
    expect(md, isNot(contains('9.00 s')));
  });

  test('the latest rows of each arm are the ones compared', () {
    final md = pairedTable([
      _r('f.rules', [100, 100], arm: 'a'),
      _r('f.rules', [200, 200], arm: 'b'),
      _r('f.rules', [1, 1], arm: 'a'),
      _r('f.rules', [2, 2], arm: 'b'),
    ]);
    expect(md, contains('2.000x (2.00–2.00)'));
  });

  test(
    'the attribution table shows the critical path split of a profiled row',
    () {
      final profiled = Row(
        date: '',
        tool: 'rules_dart',
        sdk: '',
        corpus: '',
        flow: '',
        state: '',
        id: 'dart.bin_exe_link.body.rules',
        unit: 's',
        runs: [8.2, 8.0, 8.1],
        notes: '',
        noisy: true,
        extra: {
          'critical_path_s': [
            {
              'DartKernel': 3.4,
              'DartCompile': 3.9,
              'A': 0.5,
              'B': 0.2,
              'C': 0.1,
            },
            {
              'DartKernel': 3.5,
              'DartCompile': 3.8,
              'A': 0.5,
              'B': 0.2,
              'C': 0.1,
            },
            {
              'DartKernel': 3.3,
              'DartCompile': 3.9,
              'A': 0.5,
              'B': 0.2,
              'C': 0.1,
            },
          ],
          'spawns': [
            {'DartKernel': 2, 'DartCompile': 1},
            {'DartKernel': 2, 'DartCompile': 1},
            {'DartKernel': 2, 'DartCompile': 1},
          ],
          'handle_diffs_s': [0.17, 0.18, 0.16],
          'largest_action': [
            {'mnemonic': 'DartCompile', 'description': 'd', 's': 3.9},
            {'mnemonic': 'DartCompile', 'description': 'd', 's': 3.8},
            {'mnemonic': 'DartCompile', 'description': 'd', 's': 3.9},
          ],
          'linked_bytes': [7877072, 7877072, 7877072],
          'peak_rss_mb': [2900.0, 3000.0, 2950.0],
        },
      );
      final md = attributionTable([
        profiled,
        _r('plain.rules', [1, 2, 3]),
      ]);
      expect(md, contains('Critical path (s) by mnemonic'));
      expect(
        md,
        contains(
          '| dart.bin_exe_link.body.rules | 8.10 * | DartCompile 3.90, DartKernel 3.40, A 0.50 | '
          'DartKernel 2, DartCompile 1 | 0.170 | DartCompile 3.90 s | 7877072 | 2950 |',
        ),
      );
      expect(md, isNot(contains('B 0.20')));
      expect(md, contains('Where the time went'));
      expect(md, isNot(contains('plain.rules')));
      expect(
        attributionTable([
          _r('plain.rules', [1, 2, 3]),
        ]),
        '',
      );
    },
  );

  test('an iOS simulator flow row names its three largest mnemonics', () {
    final row = Row(
      date: '',
      tool: 'rules_flutter',
      sdk: '',
      corpus: '',
      flow: '',
      state: '',
      id: 'ios.sim_body.rules',
      unit: 's',
      runs: [20.0, 21.0, 22.0],
      notes: '',
      noisy: false,
      extra: {
        'critical_path_s': [
          for (final k in [20.0, 21.0, 22.0])
            {
              'DartKernel': k - 12,
              'FlutterIOSDebugAssets': 3.0,
              'FlutterIOSCopyAssets': 2.0,
              'FlutterPlistMerge': 0.2,
            },
        ],
        'peak_rss_mb': [0.0, 0.0, 0.0],
      },
    );
    final md = attributionTable([row]);
    expect(
      md,
      contains(
        '| ios.sim_body.rules | 21.0 | DartKernel 9.00, FlutterIOSDebugAssets 3.00, '
        'FlutterIOSCopyAssets 2.00 |',
      ),
    );
    expect(md, isNot(contains('FlutterPlistMerge')));
    expect(dartMnemonics, containsAll(iosPackagingMnemonics));
    // Peak memory is not measured where there is no /proc: a 0 is a dash.
    expect(md, contains('| - | - | - | - |'));
  });

  test('the plan table shows the iOS simulator edits', () {
    final md = planTable([
      _r('ios.sim_body.rules', [2.0, 2.2, 2.1]),
      _r('ios.sim_api.rules', [3.0, 3.2, 3.1]),
      _r('ios.sim_body.tree', [1.0, 1.2, 1.1]),
    ]);
    expect(md, contains('Dart-only update, iOS simulator'));
    expect(md, contains(RegExp(r'2\.1\d* s[^|]*body edit, 3\.1\d* s')));
    expect(md, contains('app edit (build only, 500 libraries)'));
    expect(md, contains(RegExp(r'tree artifacts: 1\.1\d* s')));
  });
}
