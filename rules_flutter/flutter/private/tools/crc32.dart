/// IEEE 802.3 CRC-32 over bytes, with no package dependencies.
///
/// Both the Mach-O post-processing and the deterministic ZIP writers checksum
/// payloads with it; the tables live here so the tools share one copy.
///
/// `dart:io`'s zlib binding offers no CRC-32 of its own, so this is the
/// table-driven "slicing-by-8" form: eight 256-entry tables let the loop fold
/// eight bytes per step instead of one. On a `Uint8List` (what file reads
/// return) that is several times faster than the byte-at-a-time loop, which
/// matters for the debug kernel the framework archive checksums on every edit.
library;

import 'dart:typed_data';

/// `_crc32Tables[k][b]` is the CRC of byte `b` followed by `k` zero bytes.
final List<Uint32List> _crc32Tables = () {
  final tables = List<Uint32List>.generate(8, (_) => Uint32List(256));
  final Uint32List t0 = tables[0];
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var k = 0; k < 8; k++) {
      if ((c & 1) != 0) {
        c = 0xEDB88320 ^ (c >>> 1);
      } else {
        c = c >>> 1;
      }
    }
    t0[i] = c;
  }
  for (var k = 1; k < 8; k++) {
    final Uint32List prev = tables[k - 1];
    final Uint32List cur = tables[k];
    for (var i = 0; i < 256; i++) {
      final int c = prev[i];
      cur[i] = t0[c & 0xFF] ^ (c >>> 8);
    }
  }
  return tables;
}();

/// Feeds [bytes] (or its first [length] bytes) into the running CRC [crc].
int crc32Update(int crc, List<int> bytes, [int? length]) {
  final int end = length ?? bytes.length;
  if (bytes is Uint8List) {
    return _crc32UpdateBytes(crc, bytes, end);
  }
  final Uint32List t0 = _crc32Tables[0];
  var c = crc;
  for (var i = 0; i < end; i++) {
    c = t0[(c ^ bytes[i]) & 0xFF] ^ (c >>> 8);
  }
  return c;
}

/// [crc32Update] over a `Uint8List`, eight bytes per step.
int _crc32UpdateBytes(int crc, Uint8List b, int end) {
  final Uint32List t0 = _crc32Tables[0];
  final Uint32List t1 = _crc32Tables[1];
  final Uint32List t2 = _crc32Tables[2];
  final Uint32List t3 = _crc32Tables[3];
  final Uint32List t4 = _crc32Tables[4];
  final Uint32List t5 = _crc32Tables[5];
  final Uint32List t6 = _crc32Tables[6];
  final Uint32List t7 = _crc32Tables[7];
  var c = crc;
  var i = 0;
  final int end8 = end - (end & 7);
  while (i < end8) {
    final int lo =
        c ^ (b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24));
    final int hi =
        b[i + 4] | (b[i + 5] << 8) | (b[i + 6] << 16) | (b[i + 7] << 24);
    c =
        t7[lo & 0xFF] ^
        t6[(lo >>> 8) & 0xFF] ^
        t5[(lo >>> 16) & 0xFF] ^
        t4[lo >>> 24] ^
        t3[hi & 0xFF] ^
        t2[(hi >>> 8) & 0xFF] ^
        t1[(hi >>> 16) & 0xFF] ^
        t0[hi >>> 24];
    i += 8;
  }
  for (; i < end; i++) {
    c = t0[(c ^ b[i]) & 0xFF] ^ (c >>> 8);
  }
  return c;
}

/// The IEEE 802.3 CRC-32 checksum of [bytes].
int crc32(List<int> bytes) {
  final int c = crc32Update(0xFFFFFFFF, bytes);
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
