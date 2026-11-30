// Patches an SDK AOT snapshot so comma-containing `-D` / `--define` values
// survive the front end.
//
// `Parser._setOption` splits `addMultiOption` values on `,` (`0x2C`), so
// `-DFOO=a,b` arrives as two defines (`FOO=a` and `b`). This file rewrites the
// comparison in the `kernel_worker` and `gen_kernel` AOT snapshots so the
// split never fires, letting the value reach constant evaluation unchanged.
//
// This is the only implementation of the patch. It runs exactly once per SDK
// as a declared Bazel action (the `dart_toolchain` rule patches its snapshots
// into action outputs the compiles take as tool inputs); no compile patches,
// caches, or executes a snapshot from a shared temporary directory. See the
// `dart_toolchain` rule in `dart/toolchain.bzl`.
//
// As a library it exposes the pure pieces (`patchSnapshotSplitCommasBytes`,
// `hasCommaDefineArgs`, `unpatchedCommaDefinesError`), which the compile
// tools use to refuse a comma-containing compile whose snapshot was not
// patched, and which tests use to exercise the patch without a build.
import 'dart:io';
import 'dart:typed_data';

/// Patches `Parser._setOption` in a `kernel_worker` or `gen_kernel` AOT
/// snapshot byte buffer so `addMultiOption` options (`-D` / `--define`) do not
/// split values on `,` (`0x2C`), allowing comma-containing defines to reach
/// the front end's constant evaluation unchanged.
///
/// Returns `true` if the pattern was found and patched in [bytes].
bool patchSnapshotSplitCommasBytes(Uint8List bytes) {
  final int x64Idx = _findBytesPattern(bytes, _x64SplitCommasPattern);
  if (x64Idx >= 0) {
    bytes[x64Idx + 11] = 0x90; // nop
    bytes[x64Idx + 12] = 0xe9; // jmp rel32 (+0x13a)
    return true;
  }
  final int arm64Idx = _findBytesPattern(bytes, _arm64SplitCommasPattern);
  if (arm64Idx >= 0) {
    bytes[arm64Idx + 8] = 0x4e; // b +0x138
    bytes[arm64Idx + 9] = 0x00;
    bytes[arm64Idx + 10] = 0x00;
    bytes[arm64Idx + 11] = 0x14;
    return true;
  }
  return false;
}

/// Whether any `-D` / `--define` option in [args] carries a comma in its value.
///
/// Only then does the front end need the snapshot patch
/// ([patchSnapshotSplitCommasBytes]).
bool hasCommaDefineArgs(List<String> args) {
  for (var i = 0; i < args.length; i++) {
    final String arg = args[i];
    if (arg == '-D' || arg == '--define') {
      if (i + 1 < args.length && args[i + 1].contains(',')) return true;
    } else if (arg.startsWith('-D') && arg.length > 2) {
      if (arg.substring(2).contains(',')) return true;
    } else if (arg.startsWith('--define=')) {
      if (arg.substring('--define='.length).contains(',')) return true;
    }
  }
  return false;
}

/// The error refusing a compile whose `-D` / `--define` values contain a
/// comma but whose [snapshotKind] snapshot was not patched, or null when the
/// compile may proceed (no comma define, or [snapshotPatched]).
///
/// A compile that ignored this would silently split `-DFOO=a,b` into two
/// defines, so the check fails loudly instead.
String? unpatchedCommaDefinesError(
  List<String> args, {
  required bool snapshotPatched,
  required String snapshotKind,
  required String toolName,
}) {
  if (snapshotPatched || !hasCommaDefineArgs(args)) return null;
  return '$toolName: a `-D` / `--define` value contains a comma, but the '
      '$snapshotKind snapshot was not comma-patched; compiling it as is would '
      'silently split the value into two defines. Patch the snapshot with '
      'comma_patch.dart first.';
}

/// Copies the SDK snapshot at [inputPath] to [outputPath] with
/// [patchSnapshotSplitCommasBytes] applied.
///
/// Returns null on success, or an error describing why no patched snapshot
/// was written: the input is unreadable, or it matches no known AOT snapshot
/// pattern, in which case comma-containing defines cannot compile with this
/// SDK and the caller fails loudly.
String? patchSnapshotFile({
  required String inputPath,
  required String outputPath,
  required String sdkVersion,
  required String snapshotKind,
}) {
  final Uint8List bytes;
  try {
    bytes = File(inputPath).readAsBytesSync();
  } on FileSystemException catch (error) {
    return 'comma_patch: cannot read the $snapshotKind snapshot at '
        '$inputPath (Dart SDK $sdkVersion): $error';
  }
  if (!patchSnapshotSplitCommasBytes(bytes)) {
    return 'comma_patch: the $snapshotKind snapshot at $inputPath (Dart SDK '
        '$sdkVersion) matches no known comma-split pattern, so '
        'comma-containing `-D` / `--define` values (e.g. `-DFOO=a,b`) cannot '
        'compile with this SDK. The SDK layout changed across versions; the '
        'patch patterns in comma_patch.dart need one for this snapshot.';
  }
  final String? signError = resignMachOAdHoc(bytes);
  if (signError != null) {
    return 'comma_patch: cannot re-sign the patched $snapshotKind snapshot '
        'at $inputPath (Dart SDK $sdkVersion): $signError';
  }
  try {
    File(outputPath).writeAsBytesSync(bytes, flush: true);
  } on FileSystemException catch (error) {
    return 'comma_patch: cannot write the patched $snapshotKind snapshot to '
        '$outputPath (Dart SDK $sdkVersion): $error';
  }
  return null;
}

/// The Bazel action entry point: reads one SDK snapshot, writes its patched
/// copy, and fails loudly when the snapshot matches no known pattern.
///
/// Usage: `dart comma_patch.dart --input=<sdk snapshot> --output=<out>
/// --sdk-version=<version> --kind=<snapshotKind>`. Prints nothing on success.
int runPatchCli(List<String> argv) {
  String? input;
  String? output;
  String? sdkVersion;
  String? kind;
  for (final arg in argv) {
    if (arg.startsWith('--input=')) {
      input = arg.substring('--input='.length);
    } else if (arg.startsWith('--output=')) {
      output = arg.substring('--output='.length);
    } else if (arg.startsWith('--sdk-version=')) {
      sdkVersion = arg.substring('--sdk-version='.length);
    } else if (arg.startsWith('--kind=')) {
      kind = arg.substring('--kind='.length);
    } else {
      stderr.writeln('comma_patch: unknown argument $arg');
      _usage();
      return 2;
    }
  }
  if (input == null ||
      input.isEmpty ||
      output == null ||
      output.isEmpty ||
      sdkVersion == null ||
      sdkVersion.isEmpty ||
      kind == null ||
      kind.isEmpty) {
    stderr.writeln(
      'comma_patch: --input, --output, --sdk-version and --kind '
      'are required.',
    );
    _usage();
    return 2;
  }
  final String? error = patchSnapshotFile(
    inputPath: input,
    outputPath: output,
    sdkVersion: sdkVersion,
    snapshotKind: kind,
  );
  if (error != null) {
    stderr.writeln(error);
    return 1;
  }
  return 0;
}

void _usage() {
  stderr.writeln(
    'usage: dart comma_patch.dart --input=<sdk snapshot> --output=<out> '
    '--sdk-version=<version> --kind=<snapshotKind>',
  );
}

void main(List<String> argv) {
  exit(runPatchCli(argv));
}

const _x64SplitCommasPattern = <int>[
  0x48, 0x8b, 0x45, 0xf0, // mov rax, [rbp-0x10]
  0x48, 0x8b, 0x48, 0x5f, // mov rcx, [rax+0x5f]
  0xf6, 0xc1, 0x10, // test cl, 0x10
  0x0f, 0x85, 0x3a, 0x01, 0x00, 0x00, // jnz +0x13a
  0x48, 0x8b, 0x4d, 0xe8, // mov rcx, [rbp-0x18]
  0x8b, 0x51, 0xff, // mov edx, [rcx-0x1]
];

const _arm64SplitCommasPattern = <int>[
  0xa3, 0x03, 0x5f, 0xf8, // ldur x3, [fp, #-16]
  0x60, 0xf0, 0x45, 0xf8, // ldur x0, [x3, #95]
  0xc0, 0x09, 0x20, 0x37, // tbnz w0, #4, +0x138
  0xa0, 0x83, 0x5e, 0xf8, // ldur x0, [fp, #-24]
  0x01, 0xf0, 0x5f, 0xf8, // ldur w1, [x0, #-1]
];

/// Replaces the code signature of a signed Mach-O image in [bytes] with an
/// ad-hoc one over its current contents.
///
/// macOS SDKs ship their AOT snapshots as Mach-O dylibs signed by the Dart
/// team. Patching a byte breaks the hash of its page, and the kernel kills
/// (SIGKILL) a process the moment it executes code from a page whose hash
/// does not match, which `dartaotruntime` (it disables library validation)
/// would otherwise load without complaint. The ad-hoc signature is the one
/// Apple's signing tool writes for `--sign -`; computing it here keeps the
/// patch action free of host tools, so it runs the same on any exec platform.
///
/// Bytes that are not a thin 64-bit Mach-O with an `LC_CODE_SIGNATURE` (an
/// ELF snapshot on Linux, say) are left unchanged. Returns null on success or
/// when there is nothing to sign, or an error when the image is malformed.
String? resignMachOAdHoc(Uint8List bytes) {
  final view = ByteData.sublistView(bytes);
  if (bytes.length < 32 || view.getUint32(0, Endian.little) != _machOMagic64) {
    return null;
  }
  final int ncmds = view.getUint32(16, Endian.little);
  var cmdOffset = 32;
  int? sigOffset;
  int? sigSize;
  int? textOffset;
  int? textSize;
  for (var i = 0; i < ncmds; i++) {
    if (cmdOffset + 8 > bytes.length) return 'truncated load commands';
    final int cmd = view.getUint32(cmdOffset, Endian.little);
    final int cmdSize = view.getUint32(cmdOffset + 4, Endian.little);
    if (cmdSize < 8) return 'malformed load command';
    if (cmd == _lcCodeSignature && cmdSize >= 16) {
      sigOffset = view.getUint32(cmdOffset + 8, Endian.little);
      sigSize = view.getUint32(cmdOffset + 12, Endian.little);
    } else if (cmd == _lcSegment64 && cmdSize >= 56) {
      final name = String.fromCharCodes(
        bytes.sublist(cmdOffset + 8, cmdOffset + 24).takeWhile((c) => c != 0),
      );
      if (name == '__TEXT') {
        textOffset = view.getUint64(cmdOffset + 40, Endian.little);
        textSize = view.getUint64(cmdOffset + 48, Endian.little);
      }
    }
    cmdOffset += cmdSize;
  }
  if (sigOffset == null || sigSize == null) return null;
  if (sigOffset + sigSize > bytes.length) {
    return 'the code signature lies outside the file';
  }

  // Keep the identifier and page size of the signature being replaced.
  final ({String identifier, int pageSizeLog2}) old =
      _readCodeDirectory(view, sigOffset, sigSize) ??
      (identifier: 'snapshot', pageSizeLog2: 12);
  final List<int> ident = [...old.identifier.codeUnits, 0];
  final int pageSize = 1 << old.pageSizeLog2;
  final int codeLimit = sigOffset;
  final int nCodeSlots = (codeLimit + pageSize - 1) ~/ pageSize;
  const cdHeaderSize = 88; // CodeDirectory version 0x20400.
  final int hashOffset = cdHeaderSize + ident.length;
  final int cdLength = hashOffset + nCodeSlots * 32;
  const int superBlobHeader = 12 + 8; // Header plus one index entry.
  final int total = superBlobHeader + cdLength;
  if (total > sigSize) {
    return 'an ad-hoc signature ($total bytes) does not fit the '
        '$sigSize bytes the image reserves for it';
  }

  final sig = Uint8List(sigSize);
  final s = ByteData.sublistView(sig);
  s
    ..setUint32(0, _csMagicEmbeddedSignature)
    ..setUint32(4, total)
    ..setUint32(8, 1)
    ..setUint32(12, _csSlotCodeDirectory)
    ..setUint32(16, superBlobHeader);
  const cd = superBlobHeader;
  s
    ..setUint32(cd, _csMagicCodeDirectory)
    ..setUint32(cd + 4, cdLength)
    ..setUint32(cd + 8, 0x20400)
    ..setUint32(cd + 12, _csAdhoc)
    ..setUint32(cd + 16, hashOffset)
    ..setUint32(cd + 20, cdHeaderSize)
    ..setUint32(cd + 24, 0) // nSpecialSlots
    ..setUint32(cd + 28, nCodeSlots)
    ..setUint32(cd + 32, codeLimit)
    ..setUint8(cd + 36, 32) // hashSize
    ..setUint8(cd + 37, _csHashTypeSha256)
    ..setUint8(cd + 38, 0) // platform
    ..setUint8(cd + 39, old.pageSizeLog2)
    // spare2, scatterOffset, teamOffset, spare3 and codeLimit64 stay zero.
    ..setUint64(cd + 64, textOffset ?? 0) // execSegBase
    ..setUint64(cd + 72, textSize ?? 0); // execSegLimit; execSegFlags zero.
  sig.setRange(cd + cdHeaderSize, cd + hashOffset, ident);
  for (var page = 0; page < nCodeSlots; page++) {
    final int start = page * pageSize;
    final int end = start + pageSize < codeLimit ? start + pageSize : codeLimit;
    sig.setRange(
      cd + hashOffset + page * 32,
      cd + hashOffset + page * 32 + 32,
      _sha256(Uint8List.sublistView(bytes, start, end)),
    );
  }
  bytes.setRange(sigOffset, sigOffset + sigSize, sig);
  return null;
}

/// The identifier and page size of the first CodeDirectory in the embedded
/// signature at [offset], or null when there is none to read.
({String identifier, int pageSizeLog2})? _readCodeDirectory(
  ByteData view,
  int offset,
  int size,
) {
  if (size < 12 || view.getUint32(offset) != _csMagicEmbeddedSignature) {
    return null;
  }
  final int count = view.getUint32(offset + 8);
  for (var i = 0; i < count; i++) {
    final int entry = offset + 12 + i * 8;
    if (entry + 8 > offset + size) return null;
    final int cd = offset + view.getUint32(entry + 4);
    if (cd + 40 > offset + size ||
        view.getUint32(cd) != _csMagicCodeDirectory) {
      continue;
    }
    final int identStart = cd + view.getUint32(cd + 20);
    final codes = <int>[];
    for (var p = identStart; p < offset + size; p++) {
      final int c = view.getUint8(p);
      if (c == 0) break;
      codes.add(c);
    }
    final int pageSizeLog2 = view.getUint8(cd + 39);
    if (codes.isEmpty || pageSizeLog2 < 12 || pageSizeLog2 > 16) return null;
    return (
      identifier: String.fromCharCodes(codes),
      pageSizeLog2: pageSizeLog2,
    );
  }
  return null;
}

const _machOMagic64 = 0xfeedfacf;
const _lcSegment64 = 0x19;
const _lcCodeSignature = 0x1d;
const _csMagicEmbeddedSignature = 0xfade0cc0;
const _csMagicCodeDirectory = 0xfade0c02;
const _csSlotCodeDirectory = 0;
const _csAdhoc = 0x2;
const _csHashTypeSha256 = 2;

/// The SHA-256 digest of [data] (FIPS 180-4). This file imports only `dart:`
/// libraries, since actions stage it alone beside the tools that import it.
Uint8List _sha256(Uint8List data) {
  final h = Uint32List.fromList(const [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ]);
  final int bitLength = data.length * 8;
  final int padded = ((data.length + 8) ~/ 64 + 1) * 64;
  final message = Uint8List(padded)
    ..setRange(0, data.length, data)
    ..[data.length] = 0x80;
  final m = ByteData.sublistView(message)
    ..setUint32(padded - 8, bitLength ~/ 0x100000000)
    ..setUint32(padded - 4, bitLength & 0xffffffff);
  final w = Uint32List(64);
  for (var block = 0; block < padded; block += 64) {
    for (var t = 0; t < 16; t++) {
      w[t] = m.getUint32(block + t * 4);
    }
    for (var t = 16; t < 64; t++) {
      final int w15 = w[t - 15];
      final int w2 = w[t - 2];
      final int s0 = _rotr(w15, 7) ^ _rotr(w15, 18) ^ (w15 >> 3);
      final int s1 = _rotr(w2, 17) ^ _rotr(w2, 19) ^ (w2 >> 10);
      w[t] = w[t - 16] + s0 + w[t - 7] + s1;
    }
    int a = h[0];
    int b = h[1];
    int c = h[2];
    int d = h[3];
    int e = h[4];
    int f = h[5];
    int g = h[6];
    int hh = h[7];
    for (var t = 0; t < 64; t++) {
      final int s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final int ch = (e & f) ^ (~e & 0xffffffff & g);
      final int t1 = (hh + s1 + ch + _sha256K[t] + w[t]) & 0xffffffff;
      final int s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final int maj = (a & b) ^ (a & c) ^ (b & c);
      final int t2 = (s0 + maj) & 0xffffffff;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }
    h[0] += a;
    h[1] += b;
    h[2] += c;
    h[3] += d;
    h[4] += e;
    h[5] += f;
    h[6] += g;
    h[7] += hh;
  }
  final out = ByteData(32);
  for (var i = 0; i < 8; i++) {
    out.setUint32(i * 4, h[i]);
  }
  return out.buffer.asUint8List();
}

int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xffffffff;

const _sha256K = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

int _findBytesPattern(Uint8List haystack, List<int> needle) {
  final int nLen = needle.length;
  final int limit = haystack.length - nLen;
  if (limit < 0) return -1;
  final int first = needle[0];
  for (var i = 0; i <= limit; i++) {
    if (haystack[i] != first) continue;
    var match = true;
    for (var j = 1; j < nLen; j++) {
      if (haystack[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) return i;
  }
  return -1;
}
