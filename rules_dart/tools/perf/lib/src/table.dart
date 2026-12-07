/// The plan's target table (section 1) with a measured "today" for every
/// row, written from ledger rows.
library;

import 'growth_fit.dart';
import 'ledger.dart';
import 'stats.dart';

/// Mnemonics of actions that build Dart or package the app, not native code.
const dartMnemonics = {
  'DartKernel',
  'DartKernelBig',
  'DartKernelLink',
  'DartImportCheck',
  'FlutterAndroidDebugAssets',
  'FlutterKernelCompile',
  'RdfApk',
  'RdfZip',
  ...iosPackagingMnemonics,
};

/// The iOS simulator app's packaging actions: the debug assets, their copy
/// into the bundle, the plist merge, and rules_apple's bundling and signing.
const iosPackagingMnemonics = {
  'BundleApp',
  'BundleTreeApp',
  'FlutterIOSCopyAssets',
  'FlutterIOSDebugAssets',
  'FlutterPlistMerge',
  'ProcessAndSign',
};

String _fmt(Row? r) {
  if (r == null) return 'not run';
  if (r.status == 'not_available') return 'not available here';
  if (r.status == 'exceeded') {
    return 'exceeded ${RegExp(r'exceeded (\d+) minutes').firstMatch(r.notes)?.group(1) ?? '?'} minutes${r.noisy ? ' *' : ''}';
  }
  if (r.status != 'ok' || r.median == null) {
    return 'failed (see ledger)';
  }
  final s = [...r.runs]..sort();
  final unit = r.unit == 's' ? ' s' : ' ${r.unit}';
  return '${_n(r.median!)}$unit (${_n(s.first)}–${_n(s.last)}, n=${s.length})${r.noisy ? ' *' : ''}';
}

String _n(double v) => v >= 100
    ? v.toStringAsFixed(0)
    : v >= 10
    ? v.toStringAsFixed(1)
    : v.toStringAsFixed(v >= 1 ? 2 : 3);

/// The row of each id that the table shows: the latest that is ok and not
/// noisy, else the latest that is ok, else the latest.
Map<String, Row> byId(List<Row> rows) {
  int rank(Row r) => r.status != 'ok' ? 0 : (r.noisy ? 1 : 2);
  final out = <String, Row>{};
  for (final r in rows) {
    // Rows of a paired run are shown by [pairedTable], not as the flow's row.
    if (r.arm != null) continue;
    final had = out[r.id];
    if (had == null || rank(r) >= rank(had)) out[r.id] = r;
  }
  return out;
}

String? _exponent(Map<String, Row> r, String shape, String mode) {
  final a = r['analysis.${shape}2000.$mode'];
  final b = r['analysis.${shape}5000.$mode'];
  if (a?.median == null || b?.median == null) return null;
  final e = fitGrowthExponent([(2000, a!.median!), (5000, b!.median!)]);
  return '${e.toStringAsFixed(2)}${a.noisy || b.noisy ? ' *' : ''}';
}

String? _ratio(Row? a, Row? b) {
  if (a?.median == null || b?.median == null || b!.median == 0) return null;
  return '${(a!.median! / b.median!).toStringAsFixed(2)}x${a.noisy || b.noisy ? ' *' : ''}';
}

String _native(Row? r) {
  if (r == null || r.status != 'ok') return _fmt(r);
  final native = {
    for (final e in r.mnemonics.entries)
      if (!e.key.endsWith('(cached)') && !dartMnemonics.contains(e.key))
        e.key: e.value,
  };
  final ran = [
    for (final k in r.mnemonics.keys)
      if (!k.endsWith('(cached)')) k,
  ];
  final cached = r.mnemonics.entries
      .where((e) => e.key.endsWith('(cached)'))
      .fold(0, (n, e) => n + e.value);
  if (native.isNotEmpty) {
    return native.entries.map((e) => '${e.key} ${e.value}').join(', ');
  }
  return [
    'none',
    if (ran.isNotEmpty) 'ran: ${ran.join(', ')}',
    if (cached > 0) '$cached actions from the cache',
  ].join('; ');
}

/// The table as Markdown.
String planTable(List<Row> rows) {
  final r = byId(rows);
  final b = StringBuffer()
    ..writeln('| Flow | Target | Stock | Rules today |')
    ..writeln('|---|---|---|---|');
  void row(String flow, String target, String stock, String today) =>
      b.writeln('| $flow | $target | $stock | $today |');

  for (final shape in ['deep', 'wide']) {
    for (final n in [2000, 5000]) {
      final rules = r['analysis.$shape$n.rules'];
      final aspects = r['analysis.$shape$n.aspects'];
      row(
        'Analysis phase, $n generated libraries, $shape: rules only / with the analyze and format aspects',
        n == 2000
            ? 'aspects at most 2x rules-only'
            : 'growth exponent at most 1.1 up to 5,000',
        '`dart analyze` on the twin, cold: ${_fmt(r['analysis.$shape$n.stock'])}',
        '${_fmt(rules)} / ${_fmt(aspects)}; ratio ${_ratio(aspects, rules) ?? '-'}',
      );
    }
    row(
      'Analysis growth exponent 2,000 to 5,000, $shape',
      'at most 1.1',
      '-',
      'rules only ${_exponent(r, shape, 'rules') ?? '-'}, with aspects ${_exponent(r, shape, 'aspects') ?? '-'}',
    );
  }
  row(
    'Actions registered per source file, library',
    'none',
    '-',
    _fmt(r['actions_per_source.library.rules']),
  );
  row(
    'Actions registered per source file, test (closure)',
    'none',
    '-',
    _fmt(r['actions_per_source.test.rules']),
  );
  row(
    'Dart: leaf body edit to a rebuilt test kernel, small',
    'at most 1 s',
    'no same step',
    _fmt(r['dart.body.small.rules']),
  );
  row(
    'Dart: leaf body edit to a rebuilt test kernel, 500k lines',
    'at most 3 s',
    'no same step',
    _fmt(r['dart.body.500k.rules']),
  );
  row(
    'Dart: leaf API edit to a rebuilt test kernel, small / 500k lines',
    '-',
    'no same step',
    '${_fmt(r['dart.api.small.rules'])} / ${_fmt(r['dart.api.500k.rules'])}',
  );
  for (final (name, id) in [
    ('kernel binary, body edit', 'dart.bin_kernel.body.rules'),
    ('kernel binary, API edit', 'dart.bin_kernel.api.rules'),
    ('auto binary, body edit', 'dart.bin_auto_kernel.body.rules'),
    ('exe binary, linked modules, body edit', 'dart.bin_exe_link.body.rules'),
    ('one test, body edit', 'dart.test1.body.rules'),
    ('analyze check, API edit', 'dart.analyze_api.rules'),
    ('analyze check, body edit', 'dart.analyze_body.rules'),
  ]) {
    row(
      'Dart: leaf edit, warm, 2,000 libraries, $name',
      '-',
      'no same step',
      _fmt(r[id]),
    );
  }
  for (final (name, id) in [
    ('plain app', 'plain'),
    ('app with defines and a flavor', 'defines'),
    ('app with nine plugins', 'plugins'),
    ('app with native assets (Linux bundle)', 'native_assets'),
    ('500k-line app', '500k'),
  ]) {
    row(
      'Flutter: debug app edit, $name',
      id == '500k' ? 'at most 3 s' : 'at most 1 s',
      id == 'native_assets'
          ? 'no same step (stock runs the sqlite3 hook, which downloads)'
          : '`flutter build bundle --debug`: ${_fmt(r['flutter.$id.stock'])}',
      _fmt(r['flutter.$id.rules']),
    );
  }
  row(
    'Native actions executed after a Dart-only edit (Android, nine plugins)',
    'none',
    '-',
    _native(r['android.dart.rules']),
  );
  row(
    'Dart-only edit, rebuilt Android app (splits), nine plugins',
    'kernel build plus at most 3 s',
    'Gradle: ${_fmt(r['android.dart.stock'])}',
    _fmt(r['android.dart.rules']),
  );
  row(
    'Install after a Dart-only edit, Android emulator',
    'at most 3 s',
    '`adb install -r` of the debug APK: ${_fmt(r['android.install.stock'])}',
    _fmt(r['android.install.rules']),
  );
  row(
    'Dart-only update, iOS simulator',
    'kernel plus at most 1 s',
    'not measured (needs stock Flutter and a booted simulator)',
    '${_fmt(r['ios.sim_body.rules'])} body edit, '
        '${_fmt(r['ios.sim_api.rules'])} API edit, '
        '${_fmt(r['ios.sim_app.rules'])} app edit (build only, 500 libraries); '
        'tree artifacts: ${_fmt(r['ios.sim_body.tree'])} body edit, '
        '${_fmt(r['ios.sim_app.tree'])} app edit',
  );
  row(
    'Edit to the app\'s own Kotlin',
    'at most 10 s, and faster than Gradle',
    'Gradle: ${_fmt(r['android.kotlin_app.stock'])}',
    '${_fmt(r['android.kotlin_app.rules'])}; ${_ratio(r['android.kotlin_app.rules'], r['android.kotlin_app.stock']) ?? '-'} of Gradle',
  );
  row(
    'Edit to a plugin\'s Kotlin',
    'faster than Gradle',
    'Gradle: ${_fmt(r['android.kotlin_plugin.stock'])}',
    '${_fmt(r['android.kotlin_plugin.rules'])}; ${_ratio(r['android.kotlin_plugin.rules'], r['android.kotlin_plugin.stock']) ?? '-'} of Gradle',
  );
  row(
    'Edit to the app\'s own Swift',
    'at most 15 s',
    'not available here',
    'not available here (no Mac)',
  );
  final add = r['android.add_plugin.rules'];
  row(
    'Adding one plugin',
    'only that plugin\'s targets rebuild',
    'Gradle: ${_fmt(r['android.add_plugin.stock'])}',
    '${_fmt(add)}${add?.mnemonics.isNotEmpty ?? false ? '; ran: ${add!.mnemonics.entries.map((e) => '${e.key} ${e.value}').join(', ')}' : ''}'
        '${add?.extra['pin_s'] is List ? '; pin ${(add!.extra['pin_s'] as List).map((v) => _n((v as num).toDouble())).join(', ')} s' : ''}',
  );
  row(
    'Nothing changed, Android',
    '-',
    'Gradle: ${_fmt(r['android.nochange.stock'])}',
    _fmt(r['android.nochange.rules']),
  );
  row(
    'Fresh checkout with a warm cache (disk cache here; no remote cache on this host)',
    'no native compile at all',
    '-',
    '${_fmt(r['android.warm_cache.rules'])}; native actions run: ${_native(r['android.warm_cache.rules'])}',
  );
  final gradle =
      'Gradle clean, warm daemon: ${_fmt(r['android.clean.stock'])}; new daemon: '
      '${_fmt(r['android.clean_new_daemon.stock'])}';
  row(
    'Clean build, warm cache',
    'at most 0.2x the stock tool',
    gradle,
    '${_ratio(r['android.warm_cache.rules'], r['android.clean.stock']) ?? '-'} of Gradle with a warm daemon',
  );
  row(
    'Clean build, cold caches, Android nine plugins (5 jobs)',
    'at most 1.2x the stock tool',
    gradle,
    '${_fmt(r['android.clean.rules'])}; ${_ratio(r['android.clean.rules'], r['android.clean.stock']) ?? '-'} of a warm daemon, '
        '${_ratio(r['android.clean.rules'], r['android.clean_new_daemon.stock']) ?? '-'} of a new one',
  );
  row(
    'Clean build, cold caches, Android nine plugins (all processors; on request)',
    'at most 1.2x the stock tool',
    gradle,
    _fmt(r['android.clean_all_jobs.rules']),
  );
  for (final (p, k) in [
    ('counter', 'apk'),
    ('counter', 'web'),
    ('flavors_defines', 'apk'),
    ('flavors_defines', 'web'),
    ('large', 'web'),
    ('dart_pkg', 'exe'),
  ]) {
    row(
      'Clean build, cold caches, corpus $p $k',
      'at most 1.2x the stock tool',
      _fmt(r['clean.$p.$k.stock']),
      '${_fmt(r['clean.$p.$k.rules'])}; ${_ratio(r['clean.$p.$k.rules'], r['clean.$p.$k.stock']) ?? '-'}',
    );
  }
  row(
    'First build with no cache but downloads, corpus dart_pkg exe (output base expunged)',
    '-',
    '-',
    _fmt(r['first.dart_pkg.exe.rules']),
  );
  row(
    'Web: edit to a rebuilt dart2js bundle, corpus counter',
    '-',
    '`flutter build web`: ${_fmt(r['web.counter.edit.stock'])}',
    '${_fmt(r['web.counter.edit.rules'])}; ${_ratio(r['web.counter.edit.rules'], r['web.counter.edit.stock']) ?? '-'}',
  );
  for (final (name, id) in [
    ('small (petitparser)', 'small'),
    ('500k lines', '500k'),
  ]) {
    row(
      'One-file edit, then the package\'s tests, $name',
      'at most 0.2x `dart test`',
      '`dart test`: ${_fmt(r['dart.test.$id.stock'])}',
      '${_fmt(r['dart.test.$id.rules'])}; ${_ratio(r['dart.test.$id.rules'], r['dart.test.$id.stock']) ?? '-'}',
    );
  }
  final addPub = r['pub.add.rules'];
  row(
    'Module resolution, 300-package lock (local mirror)',
    '1 s warm, 15 s cold; adding one package fetches one repository',
    '-',
    'cold ${_fmt(r['pub.cold.rules'])}; warm ${_fmt(r['pub.warm.rules'])}; add ${_fmt(addPub)}'
        '${addPub?.extra['repositories_fetched'] is List ? ', repositories fetched ${(addPub!.extra['repositories_fetched'] as List).join(', ')}' : ''}',
  );
  for (final step in ['start', 'reload', 'restart']) {
    row(
      'Dev loop on the Android emulator: $step',
      step == 'reload' ? 'equal to stock `flutter run`' : '-',
      '`flutter run`: ${_fmt(r['devloop.$step.stock'])}',
      '`flutter_dev run`: ${_fmt(r['devloop.$step.flutter_dev'])}',
    );
  }
  for (final s in ['cold', 'warm', 'edit']) {
    row(
      'Code generation, $s, 200 files',
      '-',
      '`build_runner`: ${_fmt(r['codegen.$s.stock'])}',
      _fmt(r['codegen.$s.rules']),
    );
  }
  row(
    'Linux desktop debug edit, stock',
    '-',
    'not available here',
    _fmt(r['flutter.native_assets.rules']),
  );
  b
    ..writeln()
    ..writeln(
      'Numbers are medians with (min–max, number of runs). `*` marks a row with a run above the load threshold (noisy).',
    );
  return b.toString();
}

/// The latest row of each (flow id, arm) of the paired runs in [rows], in
/// the order the flows and arms first appear.
Map<String, List<Row>> _pairedRows(List<Row> rows) {
  final latest = <String, Map<String, Row>>{};
  for (final r in rows) {
    if (r.arm == null) continue;
    (latest[r.id] ??= {})[r.arm!] = r;
  }
  return {for (final e in latest.entries) e.key: e.value.values.toList()};
}

/// The paired runs of [rows] as Markdown: per flow and arm the median, range
/// and number of runs, and for each arm after the first the geometric mean
/// of its paired ratios to the first arm (run i against run i, measured in
/// the same repeat), with the number of pairs and their range. Empty when no
/// row has an arm.
String pairedTable(List<Row> rows) {
  final groups = _pairedRows(rows);
  if (groups.isEmpty) return '';
  final b = StringBuffer()
    ..writeln('| Flow | Arm | Median | Paired ratio to the first arm | Pairs |')
    ..writeln('|---|---|---|---|---|');
  for (final e in groups.entries) {
    final base = e.value.first;
    for (final r in e.value) {
      final pairs = identical(r, base)
          ? <double>[]
          : pairedRatios(base.runs, r.runs);
      final ratio = identical(r, base)
          ? 'baseline'
          : pairs.isEmpty
          ? 'no pairs'
          : '${geomean(pairs).toStringAsFixed(3)}x '
                '(${_n(pairs.reduce((x, y) => x < y ? x : y))}–'
                '${_n(pairs.reduce((x, y) => x > y ? x : y))})';
      final noisy = e.value.any((x) => x.noisy) ? ' *' : '';
      b.writeln(
        '| ${e.key} | ${r.arm} | ${_fmt(r)} | $ratio$noisy | '
        '${identical(r, base) ? '-' : pairs.length} |',
      );
    }
  }
  b
    ..writeln()
    ..writeln(
      'The paired ratio is the geometric mean of arm / first arm over the '
      'repeats, the arms alternating their order from repeat to repeat; '
      'below 1 is faster than the first arm.',
    );
  return b.toString();
}

List<double> _numbers(Object? v) => [
  if (v is List)
    for (final x in v)
      if (x is num) x.toDouble(),
];

/// The median over the runs of each key of the per-run maps in [v] (a run
/// without the key counts as 0).
Map<String, double> _medianByKey(Object? v) {
  final runs = [
    if (v is List)
      for (final m in v)
        if (m is Map) m,
  ];
  final keys = {for (final m in runs) ...m.keys.cast<String>()};
  return {
    for (final k in keys)
      k: medianOf([for (final m in runs) (m[k] as num? ?? 0).toDouble()]),
  };
}

/// The [top] largest entries of [m] as `key value`, largest first.
String _split(Map<String, double> m, {int digits = 1, int top = 3}) {
  final big = m.entries.where((e) => e.value > 0).toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return big.isEmpty
      ? '-'
      : big
            .take(top)
            .map((e) => '${e.key} ${e.value.toStringAsFixed(digits)}')
            .join(', ');
}

/// The profile attribution of the rows that carry it: the critical path by
/// mnemonic, the actions that ran, `handleDiffs`, the longest action, the
/// bytes of the linked output and the peak resident memory of the Bazel
/// server and its workers; medians over the runs, the critical path and the
/// actions showing their three largest mnemonics (a regression names the
/// action that got slower). Empty when no row has a profile.
String attributionTable(List<Row> rows) {
  final shown = byId(rows).values
      .where((r) => r.status == 'ok' && r.extra['critical_path_s'] != null);
  if (shown.isEmpty) return '';
  final b = StringBuffer()
    ..writeln()
    ..writeln(
      'Where the time went: the profile of the timed command, medians over the '
      'runs; critical path and spawns show the three largest mnemonics.',
    )
    ..writeln()
    ..writeln(
      '| Flow | Wall (s) | Critical path (s) by mnemonic | Spawns | '
      'handleDiffs (s) | Largest action | Linked bytes | Peak RSS (MB) |',
    )
    ..writeln('|---|---|---|---|---|---|---|---|');
  for (final r in shown) {
    final spawns = _medianByKey(r.extra['spawns']);
    final handle = _numbers(r.extra['handle_diffs_s']);
    // A host without /proc (macOS) records 0: no measurement.
    final rss = _numbers(r.extra['peak_rss_mb']).where((v) => v > 0).toList();
    final largest = [
      if (r.extra['largest_action'] case final List l)
        for (final a in l)
          if (a is Map) a,
    ];
    final big = largest.isEmpty
        ? '-'
        : '${largest.last['mnemonic']} ${_n((largest.last['s'] as num).toDouble())} s';
    final bytes = _numbers(r.extra['linked_bytes']);
    b.writeln(
      '| ${r.id} | ${r.median == null ? '-' : _n(r.median!)}${r.noisy ? ' *' : ''} | '
      '${_split(_medianByKey(r.extra['critical_path_s']), digits: 2)} | '
      '${_split(spawns, digits: 0)} | '
      '${handle.isEmpty ? '-' : _n(medianOf(handle))} | $big | '
      '${bytes.isEmpty ? '-' : medianOf(bytes).toStringAsFixed(0)} | '
      '${rss.isEmpty ? '-' : medianOf(rss).toStringAsFixed(0)} |',
    );
  }
  return b.toString();
}
