// Tests `baseline_slice.dart`'s command line: Bazel passes it as one
// `@<params>` file, one argument per line.

import 'dart:io';

import 'package:test/test.dart';

import 'baseline_slice.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('baseline_slice'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('flags given inline are parsed', () {
    final SliceArgs args = parseSliceArgs([
      '--file',
      'pkg/lib/a.dart',
      '--config',
      '//:config',
      '--baseline',
      'baseline.json',
      '--out',
      'out.json',
    ]);
    expect(args.config, '//:config');
    expect(args.baselineDisplay, 'baseline.json');
    expect(args.files, ['pkg/lib/a.dart']);
    expect(args.validateOnly, isFalse);
  });

  test('a @params file carries the whole command line', () {
    // A target of 5,000 files names each with `--file`: 239 KB of arguments.
    final List<String> files = [
      for (var i = 0; i < 5000; i++) 'pkg/lib/src/f$i.dart',
    ];
    final params = File('${dir.path}/baseline_slice-0.params')
      ..writeAsStringSync(
        [
          for (final f in files) ...['--file', f],
          '--config',
          '//:config',
          '--baseline',
          'baseline.json',
          '--baseline-display',
          'analysis_baseline.json',
          '--out',
          'out.json',
        ].join('\n'),
      );
    final SliceArgs args = parseSliceArgs(['@${params.path}']);
    expect(args.files, files);
    expect(args.config, '//:config');
    expect(args.baseline, 'baseline.json');
    expect(args.baselineDisplay, 'analysis_baseline.json');
    expect(args.out, 'out.json');
  });

  test('--validate-only reads from a @params file too', () {
    final params = File('${dir.path}/validate-0.params')
      ..writeAsStringSync(
        [
          '--validate-only',
          '--config',
          '//:config',
          '--baseline',
          'baseline.json',
          '--out',
          'out.json',
        ].join('\n'),
      );
    final SliceArgs args = parseSliceArgs(['@${params.path}']);
    expect(args.validateOnly, isTrue);
    expect(args.files, isEmpty);
  });
}
