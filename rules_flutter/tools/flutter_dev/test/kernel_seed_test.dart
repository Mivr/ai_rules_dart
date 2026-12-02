import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_dev/src/kernel_seed.dart';
import 'package:test/test.dart';

import 'kernel_fixture.dart';

Uint8List _rebase(
  Uint8List c, {
  String? Function(String uri)? mapUri,
  Uint8List? Function(String uri)? sourceOf,
  SeedStats? stats,
}) {
  final b = BytesBuilder();
  rebaseComponent(
    c,
    mapUri: mapUri ?? (String _) => null,
    sourceOf: sourceOf,
    stats: stats,
  ).forEach(b.add);
  return b.takeBytes();
}

/// Everything but the source table is the same in [a] and [b].
void _expectSameSections(Component a, Component b) {
  expect(a.libraries, b.libraries);
  expect(a.libraryOffsets, b.libraryOffsets);
  expect(a.constants, b.constants);
  expect(a.constantIndex, b.constantIndex);
  expect(a.links, b.links);
  expect(a.payloads, b.payloads);
  expect(a.mappings, b.mappings);
  expect(a.strings, b.strings);
  expect(a.mainReference, b.mainReference);
}

String? _app(String uri) => uri.startsWith('org-dartlang-app:///')
    ? 'file:///ws/${uri.substring('org-dartlang-app:///'.length)}'
    : null;

void main() {
  final sources = <Source>[
    Source('org-dartlang-app:///lib/main.dart', lines: <int>[0, 12, 30]),
    Source(
      'org-dartlang-app:///external/hub__flutter/lib/widgets.dart',
      lines: <int>[0, 200],
      importUri: 'package:flutter/widgets.dart',
      coverage: <int>[7, 9],
    ),
    Source('dart:core', text: 'library dart.core;', lines: <int>[0]),
    // A mixin application's entry: no text and no line starts.
    Source('org-dartlang-app:///lib/main.dart', lines: <int>[]),
  ];

  test('a seed that maps nothing is the kernel, byte for byte', () {
    final Uint8List c = writeComponent(Component(sources: sources));
    final stats = SeedStats();
    expect(_rebase(c, stats: stats), c);
    expect(stats.uris, 4);
    expect(stats.rewritten, 0);
  });

  test(
    'rewrites the URIs and moves the later sections, aligned, at every padding',
    () {
      // URIs of every length mod 8, so the metadata payloads and the index need every padding.
      for (var extra = 0; extra < 16; extra++) {
        final Uint8List c = writeComponent(Component(sources: sources));
        final String suffix = 'x' * extra;
        final stats = SeedStats();
        final Uint8List seed = _rebase(
          c,
          mapUri: (String uri) {
            final String? m = _app(uri);
            return m == null ? null : '$m$suffix';
          },
          stats: stats,
        );
        final Component got = readComponent(seed);
        _expectSameSections(got, readComponent(c));
        expect(got.sources.map((Source s) => s.uri), <String>[
          'file:///ws/lib/main.dart$suffix',
          'file:///ws/external/hub__flutter/lib/widgets.dart$suffix',
          'dart:core',
          'file:///ws/lib/main.dart$suffix',
        ]);
        expect(got.sources[1].importUri, 'package:flutter/widgets.dart');
        expect(got.sources[1].coverage, <int>[7, 9]);
        expect(got.sources[1].lines, <int>[0, 200]);
        expect(stats.rewritten, 3);
      }
    },
  );

  test("gives text only to a file's own entry that holds none", () {
    final Uint8List c = writeComponent(Component(sources: sources));
    final asked = <String>[];
    final stats = SeedStats();
    final Component got = readComponent(
      _rebase(
        c,
        mapUri: _app,
        sourceOf: (String uri) {
          asked.add(uri);
          return uri.endsWith('main.dart')
              ? utf8.encode('void main() {}\n${'// pad\n' * 3000}')
              : null;
        },
        stats: stats,
      ),
    );
    // The mapped URI is asked for; the entry with text, and the one without line starts, are not.
    expect(asked, <String>[
      'file:///ws/lib/main.dart',
      'file:///ws/external/hub__flutter/lib/widgets.dart',
    ]);
    expect(got.sources[0].text, startsWith('void main() {}\n'));
    expect(got.sources[0].text.length, 15 + 7 * 3000);
    expect(got.sources[1].text, '', reason: 'no text from sourceOf');
    expect(got.sources[2].text, 'library dart.core;');
    expect(got.sources[3].text, '', reason: 'no line starts');
    expect(stats.sources, 1);
    _expectSameSections(got, readComponent(c));
  });

  test('a long text and URI take the wider length encodings', () {
    final Uint8List c = writeComponent(
      Component(
        sources: <Source>[
          Source('a.dart', lines: <int>[0]),
        ],
      ),
    );
    for (final length in <int>[0x7F, 0x80, 0x3FFF, 0x4000]) {
      final Component got = readComponent(
        _rebase(
          c,
          mapUri: (String _) => 'u' * length,
          sourceOf: (String _) => Uint8List(length)..fillRange(0, length, 65),
        ),
      );
      expect(got.sources.single.uri.length, length);
      expect(got.sources.single.text.length, length);
    }
  });

  group('writeKernelSeed', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('kernel_seed_test'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('rebases each component of a concatenated kernel', () {
      final Uint8List a = writeComponent(Component(sources: sources));
      final Uint8List b = writeComponent(
        Component(
          sources: <Source>[Source('org-dartlang-app:///lib/b.dart')],
          payloads: const <int>[
            1,
            2,
            3,
            4,
            5,
            6,
            7,
            8,
            9,
            10,
            11,
            12,
            13,
            14,
            15,
            16,
            17,
          ],
          mainReference: 0,
        ),
      );
      final kernel = '${tmp.path}/app.dill';
      File(kernel).writeAsBytesSync(<int>[...a, ...b]);
      final seed = '${tmp.path}/seed.dill';
      final SeedStats stats = writeKernelSeed(kernel, seed, mapUri: _app);
      expect(stats.components, 2);
      expect(stats.uris, 5);
      expect(stats.rewritten, 4);
      final Uint8List bytes = File(seed).readAsBytesSync();
      expect(stats.bytes, bytes.length);
      final Uint8List first = _rebase(a, mapUri: _app);
      expect(bytes.sublist(0, first.length), first);
      expect(bytes.sublist(first.length), _rebase(b, mapUri: _app));
      final Component second = readComponent(bytes.sublist(first.length));
      expect(second.sources.single.uri, 'file:///ws/lib/b.dart');
      _expectSameSections(second, readComponent(b));
    });

    test('a kernel it does not know leaves no seed', () {
      final Uint8List good = writeComponent(Component(sources: sources));
      final bad = <String, List<int>>{
        'magic': <int>[0, 0, 0, 0, ...good.sublist(4)],
        'size': <int>[...good.sublist(0, good.length - 1), 9],
        'truncated': good.sublist(8),
        // The constant table's offset (the second field of the index, 14 fields from the end).
        'order': Uint8List.fromList(good)
          ..fillRange(good.length - 13 * 4, good.length - 12 * 4, 0),
        'empty': <int>[0, 0, 0, 0, 0, 0, 0, 0],
      };
      final kernel = '${tmp.path}/app.dill';
      final seed = '${tmp.path}/seed.dill';
      bad.forEach((String name, List<int> bytes) {
        File(kernel).writeAsBytesSync(bytes);
        File(seed).writeAsStringSync('an old seed');
        expect(
          () => writeKernelSeed(kernel, seed, mapUri: _app),
          throwsA(isA<KernelFormatException>()),
          reason: name,
        );
        expect(File(seed).existsSync(), isFalse, reason: name);
      });
    });
  });
}
