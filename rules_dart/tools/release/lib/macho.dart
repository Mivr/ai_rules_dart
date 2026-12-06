/// Makes the macOS executables `dart compile exe` builds reproducible, for the
/// release's own prebuilt tools only (`tools build` calls it; no user build
/// does).
///
/// `dart compile exe` writes its snapshot through a scratch directory with a
/// random name and leaves the path in the string table of the snapshot image it
/// appends to the runtime: `rules_dart_compile_home.XXXXXX/YYYYYY/snapshot.aot`,
/// the two names made of 6 random letters and digits. Nothing reads that
/// string; it is the file name of the compiler's own output, kept as a symbol.
/// The snapshot image has an ad-hoc code directory of its own, whose page hash
/// covers the string, and the executable's signature covers both. Two builds
/// of one program therefore differ in exactly those 12 bytes and the hashes
/// that follow from them.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

final RegExp _scratchPath = RegExp(
  r'rules_dart_compile_home\.[A-Za-z0-9]{6}/[A-Za-z0-9]{6}/',
);
const String _fixedScratchPath = 'rules_dart_compile_home.xxxxxx/xxxxxx/';

const int _machoMagic64 = 0xfeedfacf;
const int _lcCodeSignature = 0x1d;
const int _csMagicEmbeddedSignature = 0xfade0cc0;
const int _csMagicCodeDirectory = 0xfade0c02;

/// [bytes] of the Mach-O executable [name] with the random scratch names
/// replaced by constants of the same length and the page hashes of the
/// snapshot image inside it made again; null when the executable holds no
/// scratch path (nothing to make reproducible). The executable's own
/// signature is stale in the result: the caller signs it again.
///
/// Throws a [FormatException] naming [name] (the caller says platform and
/// path) and what was not found, when the file holds the path but no signed
/// snapshot image that the hashes can be made for.
Uint8List? normalizeScratchPath(Uint8List bytes, String name) {
  final String text = latin1.decode(bytes);
  if (!_scratchPath.hasMatch(text)) return null;
  final Uint8List out = Uint8List.fromList(
    latin1.encode(text.replaceAll(_scratchPath, _fixedScratchPath)),
  );
  final int at = _scratchPath.firstMatch(text)!.start;
  final int? start = _snapshotImageStart(out, at);
  if (start == null) {
    throw FormatException(
      '$name: the scratch path is at offset $at, but no 4096-aligned Mach-O '
      'header before it has a code signature after it (the snapshot image '
      'was not found; this Dart SDK may lay executables out differently)',
    );
  }
  _rehashPages(out, start, name);
  return out;
}

/// The file offset of the signed snapshot image that holds the path at [at]:
/// the nearest 4096-aligned offset before it where a Mach-O header starts
/// whose code signature lies after [at]. The layout of the runtime before the
/// image differs by architecture, so no segment table is read. Null when there
/// is none.
int? _snapshotImageStart(Uint8List bytes, int at) {
  final view = ByteData.sublistView(bytes);
  for (var start = at - at % 4096; start >= 4096; start -= 4096) {
    if (start + 32 > bytes.length ||
        view.getUint32(start, Endian.little) != _machoMagic64) {
      continue;
    }
    final int? sig = _signatureOffset(view, start);
    if (sig != null && sig > at) return start;
  }
  return null;
}

/// The file offset of the code signature of the Mach-O image at [start], or
/// null when the image has none or its load commands are cut off.
int? _signatureOffset(ByteData view, int start) {
  final int count = view.getUint32(start + 16, Endian.little);
  var at = start + 32;
  for (var i = 0; i < count; i++) {
    if (at + 16 > view.lengthInBytes) return null;
    final int size = view.getUint32(at + 4, Endian.little);
    if (size < 8) return null;
    if (view.getUint32(at, Endian.little) == _lcCodeSignature) {
      return start + view.getUint32(at + 8, Endian.little);
    }
    at += size;
  }
  return null;
}

/// Writes the SHA-256 page hashes of the signed image at [start] in [bytes]
/// again, in the CodeDirectory the image carries.
void _rehashPages(Uint8List bytes, int start, String name) {
  final view = ByteData.sublistView(bytes);
  final int? sig = _signatureOffset(view, start);
  if (sig == null ||
      sig + 20 > bytes.length ||
      view.getUint32(sig) != _csMagicEmbeddedSignature) {
    throw FormatException(
      '$name: the snapshot image (at offset $start) has no embedded code '
      'signature',
    );
  }
  final int cd = sig + view.getUint32(sig + 16);
  if (cd + 40 > bytes.length || view.getUint32(cd) != _csMagicCodeDirectory) {
    throw FormatException(
      '$name: the snapshot image (at offset $start) has no CodeDirectory',
    );
  }
  final int hashes = cd + view.getUint32(cd + 16);
  final int special = view.getUint32(cd + 24);
  final int count = view.getUint32(cd + 28);
  final int limit = view.getUint32(cd + 32);
  final int hashSize = view.getUint8(cd + 36);
  final int hashType = view.getUint8(cd + 37);
  final int pageSize = 1 << view.getUint8(cd + 39);
  if (special != 0 ||
      hashSize != 32 ||
      hashType != 2 ||
      hashes + count * 32 > bytes.length ||
      start + limit > bytes.length) {
    throw FormatException(
      '$name: the snapshot image has a signature this tool does not know '
      '(special slots $special, hash size $hashSize, type $hashType)',
    );
  }
  for (var page = 0; page < count; page++) {
    final int from = start + page * pageSize;
    final int to =
        start +
        (from - start + pageSize < limit ? from - start + pageSize : limit);
    bytes.setRange(
      hashes + page * 32,
      hashes + page * 32 + 32,
      sha256.convert(Uint8List.sublistView(bytes, from, to)).bytes,
    );
  }
}
