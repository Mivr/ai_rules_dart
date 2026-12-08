/// The seed of the stock tool's compiler: the debug kernel Bazel built, with its file URIs moved
/// to the ones the stock tool compiles from.
///
/// The stock frontend server starts from a kernel (`--initialize-from-dill`) when every `package:`
/// library in it has the file URI its own package config gives that library; one mismatch and it
/// compiles the whole program. Bazel's kernel names its files `org-dartlang-app:///<path>`, while
/// the stock tool's package config (`.dart_tool/package_config.json`, `idePackageConfig`) names
/// the same files with `file:` URIs. Library file URIs are indices into each component's source
/// table, so rewriting the URI strings of that table is enough: no tree is read.
///
/// The frontend server also compares the source text a kernel holds for each file with the file
/// on disk and recompiles the files that differ. Bazel's module kernels hold no source text, so
/// the seed gets each file's current text, when the file is older than the build: what Bazel
/// compiled. A newer file gets none, and the frontend server recompiles it.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const int _componentFileTag = 0x90ABCDEF;

/// Fields of a component index before the library offsets (`fixedFieldsBeforeLibraries`).
const int _fieldsBeforeLibraries = 9;

/// Fields after them: the library count and the component size.
const int _fieldsAfterLibraries = 2;

/// A kernel file whose layout the seed writer does not know.
class KernelFormatException implements Exception {
  /// A layout problem, described by [message].
  KernelFormatException(this.message);

  /// What did not match.
  final String message;

  @override
  String toString() => 'unexpected kernel layout: $message';
}

/// What [writeKernelSeed] did.
class SeedStats {
  /// The components of the kernel file.
  int components = 0;

  /// Its source table entries, over all components.
  int uris = 0;

  /// Entries whose URI was rewritten.
  int rewritten = 0;

  /// Entries that got the text of their file.
  int sources = 0;

  /// The size of the seed in bytes.
  int bytes = 0;

  @override
  String toString() =>
      'components=$components uris=$uris rewritten=$rewritten sources=$sources bytes=$bytes';
}

/// Writes the seed of [kernel] to [seed]: every source table URI that [mapUri] maps rewritten,
/// and the text [sourceOf] gives for an entry that holds none.
///
/// Reads and writes one component at a time. Throws a [KernelFormatException] when [kernel] is
/// not laid out as expected, and leaves no [seed] then.
SeedStats writeKernelSeed(
  String kernel,
  String seed, {
  required String? Function(String uri) mapUri,
  Uint8List? Function(String uri)? sourceOf,
}) {
  final stats = SeedStats();
  final RandomAccessFile input = File(kernel).openSync();
  final out = File(seed);
  RandomAccessFile? output;
  var done = false;
  try {
    final List<(int, int)> components = _components(input);
    output = out.openSync(mode: FileMode.write);
    for (final (int start, int size) in components) {
      input.setPositionSync(start);
      final Uint8List bytes = input.readSync(size);
      if (bytes.length != size) throw KernelFormatException('short read');
      for (final List<int> chunk in rebaseComponent(
        bytes,
        mapUri: mapUri,
        sourceOf: sourceOf,
        stats: stats,
      )) {
        output.writeFromSync(chunk);
        stats.bytes += chunk.length;
      }
      stats.components++;
    }
    done = true;
  } finally {
    input.closeSync();
    output?.closeSync();
    if (!done && out.existsSync()) out.deleteSync();
  }
  return stats;
}

/// The (start, size) of each component of a kernel file, first to last. A file of concatenated
/// components ends each with its own size.
List<(int, int)> _components(RandomAccessFile file) {
  final int length = file.lengthSync();
  final result = <(int, int)>[];
  var end = length;
  while (end > 0) {
    if (end < 8) throw KernelFormatException('truncated component');
    file.setPositionSync(end - 4);
    final int size = _u32(file.readSync(4), 0);
    if (size <= 0 || size > end || size % 8 != 0) {
      throw KernelFormatException('component size $size at offset $end');
    }
    result.add((end - size, size));
    end -= size;
  }
  return result.reversed.toList();
}

/// One component of a kernel file, rebased: its source table rewritten, and everything after it
/// moved, as the chunks of the new component.
///
/// The layout (`pkg/kernel/binary.md`): libraries, the source table, the constant table and its
/// index, the link table, padding to 8 bytes, the metadata payloads and mappings, the string
/// table, padding, and the component index, whose fields hold the offsets of those sections from
/// the component's start. Nothing before the source table moves, so library and node offsets
/// stay; the metadata payloads stay 8-byte aligned.
List<List<int>> rebaseComponent(
  Uint8List c, {
  required String? Function(String uri) mapUri,
  Uint8List? Function(String uri)? sourceOf,
  SeedStats? stats,
}) {
  final int n = c.length;
  if (n < 16 || _u32(c, 0) != _componentFileTag) {
    throw KernelFormatException('no kernel component (magic)');
  }
  final int libraryCount = _u32(c, n - 8);
  if (_u32(c, n - 4) != n) {
    throw KernelFormatException('component size field');
  }
  final int fields =
      _fieldsBeforeLibraries + libraryCount + 1 + _fieldsAfterLibraries;
  final int indexStart = n - fields * 4;
  if (indexStart < 0) throw KernelFormatException('component index');
  int field(int i) => _u32(c, indexStart + i * 4);
  final int sourceTable = field(0);
  final int constantTable = field(1);
  final int constantIndex = field(2);
  final int linkTable = field(3);
  final int payloads = field(4);
  final int mappings = field(5);
  final int stringTable = field(6);
  final int indexOffset = field(7);
  final int mainReference = field(8);
  final int librariesEnd = field(_fieldsBeforeLibraries + libraryCount);
  final order = <int>[
    librariesEnd,
    sourceTable,
    constantTable,
    constantIndex,
    linkTable,
    payloads,
    mappings,
    stringTable,
    indexOffset,
    indexStart,
  ];
  for (var i = 1; i < order.length; i++) {
    if (order[i] < order[i - 1]) {
      throw KernelFormatException('section offsets out of order');
    }
  }
  if (librariesEnd != sourceTable) {
    throw KernelFormatException('source table does not follow the libraries');
  }
  for (var i = indexOffset; i < indexStart; i++) {
    if (c[i] != 0) throw KernelFormatException('component index padding');
  }

  // The link table ends where the padding before the metadata payloads starts.
  final link = _Reader(c, linkTable);
  final int names = link.uint30();
  for (var i = 0; i < 2 * names; i++) {
    link.uint30();
  }
  final int linkEnd = link.offset;
  if (linkEnd > payloads || payloads - linkEnd >= 8 || payloads % 8 != 0) {
    throw KernelFormatException('metadata payload alignment');
  }
  for (var i = linkEnd; i < payloads; i++) {
    if (c[i] != 0) throw KernelFormatException('metadata payload padding');
  }

  // The source table: each entry is its URI, its text, its line starts (delta encoded), its
  // import URI and the constructors of its constant coverage; then the offset of each entry.
  final table = _Writer();
  final src = _Reader(c, sourceTable);
  final int count = src.uint32();
  table.uint32(count);
  final entryOffsets = <int>[];
  final oldOffsets = <int>[];
  for (var i = 0; i < count; i++) {
    entryOffsets.add(sourceTable + table.length);
    oldOffsets.add(src.offset);
    final String uri = src.string();
    final int textStart = src.offset;
    final int textLength = src.uint30();
    src.skip(textLength);
    final int textEnd = src.offset;
    final int restStart = src.offset;
    final int lines = src.uint30();
    for (var j = 0; j < lines; j++) {
      src.uint30();
    }
    src.skip(src.uint30()); // the import URI
    final int coverage = src.uint30();
    for (var j = 0; j < coverage; j++) {
      src.uint30();
    }
    final int restEnd = src.offset;

    final String? mapped = mapUri(uri);
    final String newUri = mapped ?? uri;
    stats?.uris++;
    if (mapped != null && mapped != uri) stats?.rewritten++;
    table.string(newUri);
    // Only an entry with line starts is a file's own: one without (a mixin application's, say)
    // must stay empty, or it could replace the file's entry when the components merge.
    final Uint8List? text = textLength == 0 && lines > 0 && sourceOf != null
        ? sourceOf(newUri)
        : null;
    if (text != null && text.isNotEmpty) {
      table.uint30(text.length);
      table.bytes(text);
      stats?.sources++;
    } else {
      table.bytes(Uint8List.sublistView(c, textStart, textEnd));
    }
    table.bytes(Uint8List.sublistView(c, restStart, restEnd));
  }
  for (var i = 0; i < count; i++) {
    if (src.uint32() != oldOffsets[i]) {
      throw KernelFormatException('source table index');
    }
  }
  if (src.offset != constantTable) {
    throw KernelFormatException(
      'source table does not end at the constant table',
    );
  }
  entryOffsets.forEach(table.uint32);
  final Uint8List newTable = table.takeBytes();

  // Where everything after the source table lands.
  final int delta = newTable.length - (constantTable - sourceTable);
  final int newLinkEnd = linkEnd + delta;
  final int newPayloads = (newLinkEnd + 7) & ~7;
  final int delta2 = newPayloads - payloads;
  final int newIndexOffset = indexOffset + delta2;
  final int unaligned = newIndexOffset + fields * 4;
  final int padding = ((unaligned + 7) & ~7) - unaligned;
  final int newSize = unaligned + padding;

  final index = _Writer()
    ..zeros(padding)
    ..uint32(sourceTable)
    ..uint32(constantTable + delta)
    ..uint32(constantIndex + delta)
    ..uint32(linkTable + delta)
    ..uint32(newPayloads)
    ..uint32(mappings + delta2)
    ..uint32(stringTable + delta2)
    ..uint32(newIndexOffset)
    ..uint32(mainReference);
  for (var i = 0; i <= libraryCount; i++) {
    index.uint32(field(_fieldsBeforeLibraries + i));
  }
  index
    ..uint32(libraryCount)
    ..uint32(newSize);

  return <List<int>>[
    Uint8List.sublistView(c, 0, sourceTable),
    newTable,
    Uint8List.sublistView(c, constantTable, linkEnd),
    Uint8List(newPayloads - newLinkEnd),
    Uint8List.sublistView(c, payloads, indexOffset),
    index.takeBytes(),
  ];
}

int _u32(List<int> b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];

class _Reader {
  _Reader(this.bytes, this.offset);

  final Uint8List bytes;
  int offset;

  int byte() {
    if (offset >= bytes.length) {
      throw KernelFormatException('read past the end');
    }
    return bytes[offset++];
  }

  int uint30() {
    final int b = byte();
    if (b & 0x80 == 0) return b;
    if (b & 0x40 == 0) return ((b & 0x3F) << 8) | byte();
    return ((b & 0x3F) << 24) | (byte() << 16) | (byte() << 8) | byte();
  }

  int uint32() => (byte() << 24) | (byte() << 16) | (byte() << 8) | byte();

  void skip(int n) {
    if (n < 0 || offset + n > bytes.length) {
      throw KernelFormatException('read past the end');
    }
    offset += n;
  }

  String string() {
    final int length = uint30();
    final int start = offset;
    skip(length);
    return utf8.decode(
      Uint8List.sublistView(bytes, start, start + length),
      allowMalformed: true,
    );
  }
}

class _Writer {
  final BytesBuilder _b = BytesBuilder(copy: false);

  int get length => _b.length;

  void uint30(int v) {
    if (v < 0 || v >> 30 != 0) {
      throw KernelFormatException('value $v too large');
    }
    if (v < 0x80) {
      _b.addByte(v);
    } else if (v < 0x4000) {
      _b
        ..addByte((v >> 8) | 0x80)
        ..addByte(v & 0xFF);
    } else {
      _b
        ..addByte((v >> 24) | 0xC0)
        ..addByte((v >> 16) & 0xFF)
        ..addByte((v >> 8) & 0xFF)
        ..addByte(v & 0xFF);
    }
  }

  void uint32(int v) => _b
    ..addByte((v >> 24) & 0xFF)
    ..addByte((v >> 16) & 0xFF)
    ..addByte((v >> 8) & 0xFF)
    ..addByte(v & 0xFF);

  void bytes(List<int> b) => _b.add(b);

  void zeros(int n) {
    if (n > 0) _b.add(Uint8List(n));
  }

  void string(String s) {
    final List<int> b = utf8.encode(s);
    uint30(b.length);
    _b.add(b);
  }

  Uint8List takeBytes() => _b.takeBytes();
}
