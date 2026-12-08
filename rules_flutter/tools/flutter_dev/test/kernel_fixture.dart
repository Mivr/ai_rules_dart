// Handcrafted kernel components for the seed tests: the sections the seed writer reads laid out as
// `pkg/kernel/binary.md` lays them out, and opaque bytes in the sections it only moves.
import 'dart:convert';
import 'dart:typed_data';

/// One source table entry.
class Source {
  Source(
    this.uri, {
    this.text = '',
    this.lines = const <int>[0],
    this.importUri = '',
    this.coverage = const <int>[],
  });

  final String uri;
  final String text;
  final List<int> lines;
  final String importUri;
  final List<int> coverage;

  @override
  String toString() =>
      'Source($uri, ${text.length} chars, ${lines.length} lines)';
}

/// One component: [libraries] holds everything before the source table (the magic included).
class Component {
  Component({
    required this.sources,
    List<int>? libraries,
    this.libraryOffsets = const <int>[8, 20],
    this.constants = const <int>[1, 2, 3, 4, 5],
    this.constantIndex = const <int>[6, 7, 8],
    this.links = const <int>[3, 4, 300, 5],
    this.payloads = const <int>[9, 9, 9, 9, 9, 9, 9, 9, 10, 10, 10],
    this.mappings = const <int>[11, 12, 13],
    this.strings = const <int>[14, 15, 16, 17, 18, 19, 20],
    this.mainReference = 42,
  }) : libraries = libraries ?? _libraries;

  static final List<int> _libraries = <int>[
    0x90, 0xAB, 0xCD, 0xEF, 0, 0, 0, 138, //
    for (var i = 0; i < 24; i++) i + 100,
  ];

  final List<Source> sources;
  final List<int> libraries;

  /// The offset of each library: the libraries end where the source table starts.
  final List<int> libraryOffsets;
  final List<int> constants;
  final List<int> constantIndex;

  /// The link table's (name, parent) pairs, flattened.
  final List<int> links;
  final List<int> payloads;
  final List<int> mappings;
  final List<int> strings;
  final int mainReference;
}

/// [c] in binary: the sections, with the padding of a kernel file and the component index.
Uint8List writeComponent(Component c) {
  final b = BytesBuilder();
  void u32(int v) =>
      b.add(<int>[v >> 24 & 0xFF, v >> 16 & 0xFF, v >> 8 & 0xFF, v & 0xFF]);
  void u30(int v) {
    if (v < 0x80) {
      b.addByte(v);
    } else if (v < 0x4000) {
      b.add(<int>[v >> 8 | 0x80, v & 0xFF]);
    } else {
      b.add(<int>[v >> 24 | 0xC0, v >> 16 & 0xFF, v >> 8 & 0xFF, v & 0xFF]);
    }
  }

  void bytes(List<int> s) {
    u30(s.length);
    b.add(s);
  }

  void pad8() {
    while (b.length % 8 != 0) {
      b.addByte(0);
    }
  }

  b.add(c.libraries);
  final int sourceTable = b.length;
  u32(c.sources.length);
  final offsets = <int>[];
  for (final Source s in c.sources) {
    offsets.add(b.length);
    bytes(utf8.encode(s.uri));
    bytes(utf8.encode(s.text));
    u30(s.lines.length);
    s.lines.forEach(u30);
    bytes(utf8.encode(s.importUri));
    u30(s.coverage.length);
    s.coverage.forEach(u30);
  }
  offsets.forEach(u32);
  final int constantTable = b.length;
  b.add(c.constants);
  final int constantIndex = b.length;
  b.add(c.constantIndex);
  final int linkTable = b.length;
  u30(c.links.length ~/ 2);
  c.links.forEach(u30);
  pad8();
  final int payloads = b.length;
  b.add(c.payloads);
  final int mappings = b.length;
  b.add(c.mappings);
  final int stringTable = b.length;
  b.add(c.strings);
  final int indexOffset = b.length;
  final int libraryCount = c.libraryOffsets.length;
  final int fields = 9 + libraryCount + 1 + 2;
  while ((b.length + fields * 4) % 8 != 0) {
    b.addByte(0);
  }
  <int>[
    sourceTable,
    constantTable,
    constantIndex,
    linkTable,
    payloads,
    mappings,
    stringTable,
    indexOffset,
    c.mainReference,
    ...c.libraryOffsets,
    sourceTable,
    libraryCount,
  ].forEach(u32);
  u32(b.length + 4);
  return b.takeBytes();
}

/// The component in [bytes], read back by its index; checks the alignment a kernel reader needs.
Component readComponent(Uint8List bytes) {
  final int n = bytes.length;
  int u32At(int o) =>
      bytes[o] << 24 | bytes[o + 1] << 16 | bytes[o + 2] << 8 | bytes[o + 3];
  if (u32At(n - 4) != n || n % 8 != 0) {
    throw StateError('component size ${u32At(n - 4)} of $n bytes');
  }
  final int libraryCount = u32At(n - 8);
  final int indexStart = n - (9 + libraryCount + 1 + 2) * 4;
  int field(int i) => u32At(indexStart + i * 4);
  final int payloads = field(4);
  if (payloads % 8 != 0) throw StateError('payloads at $payloads');
  for (int i = field(7); i < indexStart; i++) {
    if (bytes[i] != 0) throw StateError('index padding');
  }

  var o = 0;
  int u30() {
    final int b = bytes[o++];
    if (b & 0x80 == 0) return b;
    if (b & 0x40 == 0) return (b & 0x3F) << 8 | bytes[o++];
    return (b & 0x3F) << 24 | bytes[o++] << 16 | bytes[o++] << 8 | bytes[o++];
  }

  String string() {
    final int length = u30();
    o += length;
    return utf8.decode(bytes.sublist(o - length, o));
  }

  List<int> list() => <int>[for (var i = u30(); i > 0; i--) u30()];

  final int sourceTable = field(0);
  final int count = u32At(sourceTable);
  o = sourceTable + 4;
  final sources = <Source>[];
  final starts = <int>[];
  for (var i = 0; i < count; i++) {
    starts.add(o);
    sources.add(
      Source(
        string(),
        text: string(),
        lines: list(),
        importUri: string(),
        coverage: list(),
      ),
    );
  }
  for (var i = 0; i < count; i++) {
    if (u32At(o + i * 4) != starts[i]) throw StateError('source index $i');
  }
  if (o + count * 4 != field(1)) throw StateError('constant table offset');

  o = field(3);
  final links = <int>[for (int i = u30() * 2; i > 0; i--) u30()];
  for (var i = o; i < payloads; i++) {
    if (bytes[i] != 0) throw StateError('payload padding');
  }
  return Component(
    sources: sources,
    libraries: bytes.sublist(0, sourceTable),
    libraryOffsets: <int>[for (var i = 0; i < libraryCount; i++) field(9 + i)],
    constants: bytes.sublist(field(1), field(2)),
    constantIndex: bytes.sublist(field(2), field(3)),
    links: links,
    payloads: bytes.sublist(payloads, field(5)),
    mappings: bytes.sublist(field(5), field(6)),
    strings: bytes.sublist(field(6), field(7)),
    mainReference: field(8),
  );
}
