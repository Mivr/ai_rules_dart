/// Deterministic framework ZIP archives and framework verification.
///
/// Creates and extracts versioned `.framework` ZIP bundles and verifies
/// on-disk frameworks ([verifyMacosFramework]) and their archives.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'crc32.dart' as crc32lib;

import 'macho_constants.dart';
import 'macho_copy.dart' show createSymlinkReplacingSync;
import 'macho_fat.dart' show extractFatSlices, isFatMachO, isMachO64;
import 'macho_parse.dart' show parseLoadCommands;

/// An entry in a deterministic framework ZIP archive.
class FrameworkZipEntry {
  final String path;
  final Uint8List data;
  final bool isExecutable;
  final bool isSymlink;

  const FrameworkZipEntry({
    required this.path,
    required this.data,
    this.isExecutable = false,
    this.isSymlink = false,
  });
}

/// Writes a deterministic ZIP archive of [frameworkDir] (e.g. `App.framework`)
/// to [outputPath], for `rules_apple`'s `AppleBundleInfo.archive`
/// (`bundle_merge_zips`).
///
/// Only file and symlink entries are emitted (no directory entries), matching
/// `rules_apple`'s `imported_dynamic_framework_processor.py` and `bundletool.py`.
/// Symbolic links are stored with Unix mode `0120777` (`S_IFLNK`) and their
/// target bytes; [executableRelPaths] receive `0100755`. Entries are sorted by
/// path and carry a fixed DOS timestamp, so the same tree gives the same bytes.
///
/// Every entry is stored, never deflated. The archive is an intermediate:
/// rules_apple's bundletool reads each entry back and writes it into the
/// bundle with its own compression setting, so deflating here bought nothing
/// and cost a deflate of the whole debug kernel on every Dart edit. Files
/// stream to [outputPath] in chunks, so neither the archive nor a large entry
/// is ever held in memory whole.
///
/// Throws a [StateError] if the archive would need ZIP64 (an entry, an offset
/// or the central directory past 4 GiB, or 65,535 entries or more), which this
/// writer does not emit, or if a file's size changes while it is read.
void writeFrameworkZip(
  Directory frameworkDir,
  String outputPath, {
  required String archiveRootName,
  Set<String> executableRelPaths = const {},
}) {
  final List<_FrameworkZipSource> entries = _collectFrameworkEntries(
    frameworkDir,
    archiveRootName,
    executableRelPaths,
  )..sort((a, b) => a.path.compareTo(b.path));
  if (entries.length >= _zip32MaxEntries) {
    throw StateError(
      '${frameworkDir.path} has ${entries.length} entries; the framework '
      'archive does not write ZIP64, which $_zip32MaxEntries or more need.',
    );
  }

  final out = File(outputPath);
  out.parent.createSync(recursive: true);
  final sink = _ZipFileSink(out.openSync(mode: FileMode.write));
  try {
    final central = BytesBuilder(copy: false);
    for (final entry in entries) {
      final Uint8List nameBytes = utf8.encode(entry.path);
      final int headerOffset = sink.offset;
      _checkZip32(headerOffset, 'the offset of ${entry.path}');
      _checkZip32(entry.size, entry.path);
      final int crc = _writeStoredEntry(sink, entry, nameBytes);
      central.add(
        _zipCentralHeader(
          nameBytes,
          crc: crc,
          size: entry.size,
          externalAttrs: _zipExternalAttrs(entry),
          localOffset: headerOffset,
        ),
      );
    }
    final int centralOffset = sink.offset;
    final Uint8List centralBytes = central.takeBytes();
    _checkZip32(centralOffset, 'the central directory offset');
    _checkZip32(centralBytes.length, 'the central directory');
    sink.add(centralBytes);
    sink.add(
      _zipEndOfCentralDirectory(
        entries.length,
        centralBytes.length,
        centralOffset,
      ),
    );
    sink.flush();
  } finally {
    sink.close();
  }
}

/// One file or symlink to archive: a symlink's target bytes, or a file read
/// when it is written.
typedef _FrameworkZipSource = ({
  String path,
  File? file,
  Uint8List? linkTarget,
  int size,
  bool isExecutable,
});

/// Collects the framework's file and symlink entries.
List<_FrameworkZipSource> _collectFrameworkEntries(
  Directory frameworkDir,
  String archiveRootName,
  Set<String> executableRelPaths,
) {
  final entries = <_FrameworkZipSource>[];
  _walkFrameworkEntries(
    frameworkDir,
    archiveRootName,
    entries,
    executableRelPaths,
  );
  return entries;
}

/// Walks [dir] depth-first, appending file and symlink entries to [into].
void _walkFrameworkEntries(
  Directory dir,
  String relPrefix,
  List<_FrameworkZipSource> into,
  Set<String> executableRelPaths,
) {
  final List<FileSystemEntity> children = dir.listSync(followLinks: false)
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final entity in children) {
    final String name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
    final relPath = '$relPrefix/$name';
    if (entity is Link) {
      final Uint8List target = utf8.encode(entity.targetSync());
      into.add((
        path: relPath,
        file: null,
        linkTarget: target,
        size: target.length,
        isExecutable: false,
      ));
    } else if (entity is Directory) {
      _walkFrameworkEntries(entity, relPath, into, executableRelPaths);
    } else if (entity is File) {
      final FileStat stat = entity.statSync();
      final bool isExec =
          executableRelPaths.contains(relPath) || ((stat.mode & 0x49) != 0);
      into.add((
        path: relPath,
        file: entity,
        linkTarget: null,
        size: stat.size,
        isExecutable: isExec,
      ));
    }
  }
}

/// Entries this size or smaller are read whole; larger ones stream through a
/// buffer of this size.
const int _zipChunkSize = 1 << 20;

/// The first entry count that needs ZIP64.
const int _zip32MaxEntries = 0xFFFF;

/// Throws unless [value] fits a 32-bit ZIP field.
void _checkZip32(int value, String what) {
  if (value >= 0xFFFFFFFF) {
    throw StateError(
      '$what reaches $value bytes; the framework archive does not write '
      'ZIP64, which 4 GiB or more need.',
    );
  }
}

/// Writes [entry]'s local header and stored payload and returns its CRC-32.
///
/// A small entry is read whole, checksummed, and written after its header. A
/// large one streams: its header goes out with a zero CRC, the payload is
/// checksummed as it is copied, and the CRC is patched into the header after.
int _writeStoredEntry(
  _ZipFileSink sink,
  _FrameworkZipSource entry,
  Uint8List nameBytes,
) {
  final File? file = entry.file;
  final Uint8List? whole =
      entry.linkTarget ??
      (entry.size <= _zipChunkSize ? file!.readAsBytesSync() : null);
  if (whole != null) {
    if (whole.length != entry.size) {
      throw StateError('${entry.path} changed size while it was archived.');
    }
    final int crc = crc32lib.crc32(whole);
    sink.add(_zipLocalHeader(nameBytes, crc: crc, size: entry.size));
    sink.add(whole);
    return crc;
  }
  final int headerOffset = sink.offset;
  sink.add(_zipLocalHeader(nameBytes, crc: 0, size: entry.size));
  final int crc = sink.copyFile(file!, entry.size, entry.path);
  sink.patchUint32(headerOffset + 14, crc);
  return crc;
}

/// A buffered writer over the archive file that tracks its offset.
class _ZipFileSink {
  _ZipFileSink(this._file);

  final RandomAccessFile _file;
  final BytesBuilder _pending = BytesBuilder(copy: false);
  final Uint8List _chunk = Uint8List(_zipChunkSize);

  /// Bytes written so far, buffered or not.
  int offset = 0;

  /// Buffers [bytes], writing the buffer out once it holds a chunk or more.
  void add(Uint8List bytes) {
    _pending.add(bytes);
    offset += bytes.length;
    if (_pending.length >= _zipChunkSize) {
      flush();
    }
  }

  /// Writes the buffered bytes to the file.
  void flush() {
    if (_pending.isNotEmpty) {
      _file.writeFromSync(_pending.takeBytes());
    }
  }

  /// Copies [source] into the archive in chunks and returns its CRC-32.
  /// Throws if the file does not hold exactly [size] bytes.
  int copyFile(File source, int size, String what) {
    flush();
    final RandomAccessFile input = source.openSync();
    try {
      var crc = 0xFFFFFFFF;
      var copied = 0;
      while (true) {
        final int n = input.readIntoSync(_chunk);
        if (n <= 0) {
          break;
        }
        crc = crc32lib.crc32Update(crc, _chunk, n);
        _file.writeFromSync(_chunk, 0, n);
        copied += n;
      }
      if (copied != size) {
        throw StateError('$what changed size while it was archived.');
      }
      offset += copied;
      return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
    } finally {
      input.closeSync();
    }
  }

  /// Overwrites the little-endian 32-bit word at [at], which must already be
  /// on disk, and returns to the end of the file.
  void patchUint32(int at, int value) {
    flush();
    final word = ByteData(4)..setUint32(0, value, Endian.little);
    _file.setPositionSync(at);
    _file.writeFromSync(word.buffer.asUint8List());
    _file.setPositionSync(offset);
  }

  /// Closes the file. Buffered bytes not yet flushed are dropped.
  void close() => _file.closeSync();
}

/// The ZIP external-attributes word for [entry]'s file type and mode.
int _zipExternalAttrs(_FrameworkZipSource entry) {
  if (entry.linkTarget != null) {
    return 0xA1FF << 16; // lrwxrwxrwx (0120777)
  }
  if (entry.isExecutable) {
    return 0x81ED << 16; // -rwxr-xr-x (0100755)
  }
  return 0x81A4 << 16; // -rw-r--r-- (0100644)
}

// Fixed header fields: a DOS timestamp of 1980-01-01 00:00, "made by" Unix
// (3) at ZIP 2.0, UTF-8 names (flag bit 11) and the stored method (0).
const int _zipDosTime = 0x0000;
const int _zipDosDate = 0x0021;
const int _zipVersionMadeBy = (3 << 8) | 20;
const int _zipVersionNeeded = 20;
const int _zipFlagUtf8 = 0x0800;
const int _zipMethodStored = 0;

/// A local file header for a stored entry of [size] bytes.
Uint8List _zipLocalHeader(
  Uint8List nameBytes, {
  required int crc,
  required int size,
}) {
  final header = ByteData(30 + nameBytes.length);
  header.setUint32(0, 0x04034b50, Endian.little);
  header.setUint16(4, _zipVersionNeeded, Endian.little);
  header.setUint16(6, _zipFlagUtf8, Endian.little);
  header.setUint16(8, _zipMethodStored, Endian.little);
  header.setUint16(10, _zipDosTime, Endian.little);
  header.setUint16(12, _zipDosDate, Endian.little);
  header.setUint32(14, crc, Endian.little);
  header.setUint32(18, size, Endian.little);
  header.setUint32(22, size, Endian.little);
  header.setUint16(26, nameBytes.length, Endian.little);
  header.setUint16(28, 0, Endian.little);
  final Uint8List bytes = header.buffer.asUint8List();
  bytes.setRange(30, bytes.length, nameBytes);
  return bytes;
}

/// A central directory header for a stored entry of [size] bytes whose local
/// header starts at [localOffset].
Uint8List _zipCentralHeader(
  Uint8List nameBytes, {
  required int crc,
  required int size,
  required int externalAttrs,
  required int localOffset,
}) {
  final header = ByteData(46 + nameBytes.length);
  header.setUint32(0, 0x02014b50, Endian.little);
  header.setUint16(4, _zipVersionMadeBy, Endian.little);
  header.setUint16(6, _zipVersionNeeded, Endian.little);
  header.setUint16(8, _zipFlagUtf8, Endian.little);
  header.setUint16(10, _zipMethodStored, Endian.little);
  header.setUint16(12, _zipDosTime, Endian.little);
  header.setUint16(14, _zipDosDate, Endian.little);
  header.setUint32(16, crc, Endian.little);
  header.setUint32(20, size, Endian.little);
  header.setUint32(24, size, Endian.little);
  header.setUint16(28, nameBytes.length, Endian.little);
  header.setUint16(30, 0, Endian.little);
  header.setUint16(32, 0, Endian.little);
  header.setUint16(34, 0, Endian.little);
  header.setUint16(36, 0, Endian.little);
  header.setUint32(38, externalAttrs, Endian.little);
  header.setUint32(42, localOffset, Endian.little);
  final Uint8List bytes = header.buffer.asUint8List();
  bytes.setRange(46, bytes.length, nameBytes);
  return bytes;
}

/// The end-of-central-directory record.
Uint8List _zipEndOfCentralDirectory(
  int entryCount,
  int centralSize,
  int centralOffset,
) {
  final eocd = ByteData(22);
  eocd.setUint32(0, 0x06054b50, Endian.little);
  eocd.setUint16(4, 0, Endian.little);
  eocd.setUint16(6, 0, Endian.little);
  eocd.setUint16(8, entryCount, Endian.little);
  eocd.setUint16(10, entryCount, Endian.little);
  eocd.setUint32(12, centralSize, Endian.little);
  eocd.setUint32(16, centralOffset, Endian.little);
  eocd.setUint16(20, 0, Endian.little);
  return eocd.buffer.asUint8List();
}

/// One central-directory entry of a framework ZIP with its payload inflated.
/// Mode bits stay packed: each reader interprets [externalAttrs] itself.
List<({String path, Uint8List data, int externalAttrs})>
readRawFrameworkZipEntries(
  ByteData bd,
  Uint8List zipBytes,
  int entryCount,
  int cdOffset,
) {
  final rawInflate = ZLibCodec(raw: true);
  final entries = <({String path, Uint8List data, int externalAttrs})>[];
  var pos = cdOffset;
  for (var i = 0; i < entryCount; i++) {
    if (bd.getUint32(pos, Endian.little) != 0x02014b50) {
      throw FormatException('Invalid central directory header at $pos.');
    }
    final int method = bd.getUint16(pos + 10, Endian.little);
    final int compressedSize = bd.getUint32(pos + 20, Endian.little);
    final int nameLen = bd.getUint16(pos + 28, Endian.little);
    final int extraLen = bd.getUint16(pos + 30, Endian.little);
    final int commentLen = bd.getUint16(pos + 32, Endian.little);
    final int externalAttrs = bd.getUint32(pos + 38, Endian.little);
    final int localOffset = bd.getUint32(pos + 42, Endian.little);

    final String path = utf8.decode(
      zipBytes.sublist(pos + 46, pos + 46 + nameLen),
    );
    pos += 46 + nameLen + extraLen + commentLen;

    final int localNameLen = bd.getUint16(localOffset + 26, Endian.little);
    final int localExtraLen = bd.getUint16(localOffset + 28, Endian.little);
    final int dataStart = localOffset + 30 + localNameLen + localExtraLen;
    final Uint8List rawPayload = zipBytes.sublist(
      dataStart,
      dataStart + compressedSize,
    );

    final Uint8List data;
    if (method == 0) {
      data = Uint8List.fromList(rawPayload);
    } else if (method == 8) {
      data = Uint8List.fromList(rawInflate.decode(rawPayload));
    } else {
      throw UnsupportedError('Unsupported ZIP compression method: $method');
    }
    entries.add((path: path, data: data, externalAttrs: externalAttrs));
  }
  return entries;
}

/// Decodes a ZIP archive into [FrameworkZipEntry] items for inspection/testing.
List<FrameworkZipEntry> readFrameworkZipEntries(Uint8List zipBytes) {
  final bd = ByteData.sublistView(zipBytes);
  var eocdOffset = -1;
  for (int i = zipBytes.length - 22; i >= 0; i--) {
    if (bd.getUint32(i, Endian.little) == 0x06054b50) {
      eocdOffset = i;
      break;
    }
  }
  if (eocdOffset == -1) {
    throw const FormatException('Invalid ZIP archive: EOCD not found.');
  }
  final int entryCount = bd.getUint16(eocdOffset + 10, Endian.little);
  final int cdOffset = bd.getUint32(eocdOffset + 16, Endian.little);

  final entries = <FrameworkZipEntry>[];
  for (final ({Uint8List data, int externalAttrs, String path}) raw
      in readRawFrameworkZipEntries(
        bd,
        zipBytes,
        entryCount,
        cdOffset,
      )) {
    final int unixMode = (raw.externalAttrs >>> 16) & 0xFFFF;
    final int fileType = unixMode & 0xF000;
    final isSymlink = fileType == 0xA000;
    entries.add(
      FrameworkZipEntry(
        path: raw.path,
        data: raw.data,
        isExecutable: !isSymlink && ((unixMode & 0x49) != 0),
        isSymlink: isSymlink,
      ),
    );
  }
  return entries;
}

/// Extracts a framework ZIP archive produced by [writeFrameworkZip] into
/// [destDir], recreating symbolic links with their exact stored targets.
///
/// Bazel does not preserve directory symlinks inside tree artifacts when it
/// stages them as action or test inputs (a link to a directory is materialized
/// as a real directory), so `App.framework` travels between actions as its
/// deterministic `.framework.zip` and each consumer extracts it locally with
/// this helper. Extraction is deterministic: entries are applied in sorted
/// path order, and only file contents and link targets affect the result.
///
/// Entry paths and symlink targets must be relative and free of `..`
/// segments; anything else throws, since archives only ever come from the
/// rules' own producer.
void extractFrameworkZip(Uint8List zipBytes, Directory destDir) {
  final List<FrameworkZipEntry> entries = readFrameworkZipEntries(zipBytes)
    ..sort((a, b) => a.path.compareTo(b.path));
  if (entries.isEmpty) {
    throw const FormatException('Refusing to extract an empty ZIP archive.');
  }
  for (final entry in entries) {
    final List<String> segments = entry.path.split('/');
    if (segments.any((s) => s.isEmpty || s == '.' || s == '..') ||
        entry.path.startsWith('/')) {
      throw FormatException(
        'Refusing to extract unsafe ZIP entry: ${entry.path}',
      );
    }
    final destPath = '${destDir.path}/${entry.path}';
    if (entry.isSymlink) {
      final String target = utf8.decode(entry.data);
      final List<String> targetSegments = target.split('/');
      if (target.isEmpty ||
          target.startsWith('/') ||
          targetSegments.any((s) => s == '..')) {
        throw FormatException(
          'Refusing to extract unsafe symlink ${entry.path} -> $target',
        );
      }
      Directory(destPath).parent.createSync(recursive: true);
      createSymlinkReplacingSync(destPath, target);
    } else {
      final destFile = File(destPath);
      destFile.parent.createSync(recursive: true);
      destFile.writeAsBytesSync(entry.data);
    }
  }
}

void _verifyMachODylibBytes(Uint8List bytes, String description) {
  if (!isMachO64(bytes) && !isFatMachO(bytes)) {
    throw FormatException(
      '$description is not a 64-bit or universal Mach-O binary.',
    );
  }
  final List<Uint8List> slices = isFatMachO(bytes)
      ? extractFatSlices(bytes).map((s) => s.bytes).toList()
      : <Uint8List>[bytes];
  for (final slice in slices) {
    final bd = ByteData.sublistView(slice);
    final int filetype = bd.getUint32(12, Endian.little);
    if (filetype != mhDylib) {
      throw FormatException(
        '$description has Mach-O filetype 0x${filetype.toRadixString(16)}, '
        'expected MH_DYLIB (0x6).',
      );
    }
    parseLoadCommands(slice);
  }
}

void _verifyFrameworkInfoPlistXml(
  String plistXml,
  String frameworkName,
  String sourceDesc,
) {
  final RegExpMatch? pkgTypeMatch = RegExp(
    r'<key>\s*CFBundlePackageType\s*</key>\s*<string>\s*([^<\s]+)\s*</string>',
  ).firstMatch(plistXml);
  if (pkgTypeMatch == null || pkgTypeMatch.group(1) != 'FMWK') {
    throw FormatException(
      '$sourceDesc must declare CFBundlePackageType = FMWK, got: '
      '${pkgTypeMatch?.group(1)}',
    );
  }
  final RegExpMatch? execMatch = RegExp(
    r'<key>\s*CFBundleExecutable\s*</key>\s*<string>\s*([^<\s]+)\s*</string>',
  ).firstMatch(plistXml);
  if (execMatch == null || execMatch.group(1) != frameworkName) {
    throw FormatException(
      '$sourceDesc must declare CFBundleExecutable = $frameworkName, got: '
      '${execMatch?.group(1)}',
    );
  }
}

/// Verifies that a macOS `.framework` directory (and optional `AppleBundleInfo`
/// `.framework.zip` archive) has the canonical versioned layout required by
/// macOS `codesign`:
///   - `Versions/A/<binary>` (Mach-O `MH_DYLIB`),
///   - `Versions/A/Resources/Info.plist` (`CFBundlePackageType = FMWK`),
///   - `Versions/Current -> A` symlink,
///   - top-level symlinks `<binary> -> Versions/Current/<binary>` and
///     `Resources -> Versions/Current/Resources`,
///   - no unversioned regular files or directories at the framework root.
void verifyMacosFramework(
  String frameworkOrWrapperPath, {
  String frameworkName = 'App',
  String? frameworkZipPath,
}) {
  final Directory fwDir = _resolveFrameworkDir(
    frameworkOrWrapperPath,
    frameworkName,
  );

  final versionABinary = File('${fwDir.path}/Versions/A/$frameworkName');
  final versionAPlist = File('${fwDir.path}/Versions/A/Resources/Info.plist');
  _expectFrameworkFile(versionABinary.path);
  _expectFrameworkFile(versionAPlist.path);

  final currentLinkPath = '${fwDir.path}/Versions/Current';
  _expectFrameworkSymlink(currentLinkPath, 'A', 'symlink');

  final topBinaryLinkPath = '${fwDir.path}/$frameworkName';
  _expectFrameworkSymlink(
    topBinaryLinkPath,
    'Versions/Current/$frameworkName',
    'top-level symlink',
  );

  final topResourcesLinkPath = '${fwDir.path}/Resources';
  _expectFrameworkSymlink(
    topResourcesLinkPath,
    'Versions/Current/Resources',
    'top-level symlink',
  );

  _checkFrameworkTopEntries(fwDir, frameworkName);

  if (File(topBinaryLinkPath).resolveSymbolicLinksSync() !=
      versionABinary.resolveSymbolicLinksSync()) {
    throw StateError(
      '$topBinaryLinkPath does not resolve to ${versionABinary.path}.',
    );
  }
  if (File('$topResourcesLinkPath/Info.plist').resolveSymbolicLinksSync() !=
      versionAPlist.resolveSymbolicLinksSync()) {
    throw StateError(
      '$topResourcesLinkPath/Info.plist does not resolve to ${versionAPlist.path}.',
    );
  }

  final Uint8List binaryBytes = versionABinary.readAsBytesSync();
  _verifyMachODylibBytes(binaryBytes, versionABinary.path);
  _verifyFrameworkInfoPlistXml(
    versionAPlist.readAsStringSync(),
    frameworkName,
    versionAPlist.path,
  );

  if (frameworkZipPath != null && frameworkZipPath.isNotEmpty) {
    _verifyFrameworkZipEntries(frameworkZipPath, frameworkName);
  }
}

/// Resolves [frameworkOrWrapperPath] to the framework directory, unwrapping
/// Bazel's symlinked tree-artifact staging when present.
Directory _resolveFrameworkDir(
  String frameworkOrWrapperPath,
  String frameworkName,
) {
  var fwDir = frameworkOrWrapperPath.endsWith('.framework')
      ? Directory(frameworkOrWrapperPath)
      : Directory('$frameworkOrWrapperPath/$frameworkName.framework');
  if (!fwDir.existsSync()) {
    throw StateError('macOS framework directory not found: ${fwDir.path}');
  }

  // When Bazel's sandbox or runfiles tree materializes a tree artifact by
  // symlinking its leaf files into the execroot, unwrap to the underlying
  // tree artifact directory in the execroot so we inspect the real entries.
  final probeBinary = '${fwDir.path}/Versions/A/$frameworkName';
  if (FileSystemEntity.typeSync(probeBinary, followLinks: false) ==
      FileSystemEntityType.link) {
    final String target = Link(probeBinary).targetSync().replaceAll('\\', '/');
    final suffix = '/$frameworkName.framework/Versions/A/$frameworkName';
    if (target.startsWith('/') && target.endsWith(suffix)) {
      fwDir = Directory(
        target.substring(
          0,
          target.length - '/Versions/A/$frameworkName'.length,
        ),
      );
    }
  }
  return fwDir;
}

/// Throws unless [path] is a regular file.
void _expectFrameworkFile(String path) {
  final FileSystemEntityType type = FileSystemEntity.typeSync(
    path,
    followLinks: false,
  );
  if (type != FileSystemEntityType.file) {
    throw StateError('Expected regular file at $path, found $type');
  }
}

/// Throws unless [linkPath] is a symlink pointing at [expectedTarget].
/// [noun] names the link kind in the error ('symlink', 'top-level symlink').
void _expectFrameworkSymlink(
  String linkPath,
  String expectedTarget,
  String noun,
) {
  if (FileSystemEntity.typeSync(linkPath, followLinks: false) !=
      FileSystemEntityType.link) {
    throw StateError(
      'Expected $noun at $linkPath, found '
      '${FileSystemEntity.typeSync(linkPath, followLinks: false)}',
    );
  }
  final String target = Link(linkPath).targetSync();
  if (target != expectedTarget) {
    throw StateError('Expected $linkPath -> "$expectedTarget", got "$target"');
  }
}

/// Checks the framework root holds only `Versions/` and approved symlinks,
/// and that `Versions/` holds only `A` and `Current`.
void _checkFrameworkTopEntries(Directory fwDir, String frameworkName) {
  // Ensure no unsealed files or non-Versions directories exist at framework root.
  final allowedTopSymlinks = <String>{
    frameworkName,
    'Resources',
    'Headers',
    'Modules',
  };
  for (final FileSystemEntity entity in fwDir.listSync(followLinks: false)) {
    final String name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (name == 'Versions') {
      if (entity is! Directory || entity is Link) {
        throw StateError('Expected Versions to be a real directory.');
      }
      continue;
    }
    if (entity is! Link || !allowedTopSymlinks.contains(name)) {
      throw StateError(
        'Ambiguous unsealed entry "$name" (${entity.runtimeType}) at root of '
        '${fwDir.path}; macOS codesign requires only Versions/ and top-level '
        'symlinks into Versions/Current/.',
      );
    }
  }

  for (final FileSystemEntity entity
      in Directory('${fwDir.path}/Versions').listSync(
        followLinks: false,
      )) {
    final String name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (name != 'A' && name != 'Current') {
      throw StateError(
        'Unexpected entry "$name" inside ${fwDir.path}/Versions.',
      );
    }
  }
}

/// Verifies the framework ZIP archive entries for [frameworkName].
void _verifyFrameworkZipEntries(
  String frameworkZipPath,
  String frameworkName,
) {
  final zipFile = File(frameworkZipPath);
  if (!zipFile.existsSync()) {
    throw StateError('Framework zip archive not found: $frameworkZipPath');
  }
  final Map<String, FrameworkZipEntry> entries = {
    for (final e in readFrameworkZipEntries(zipFile.readAsBytesSync()))
      e.path: e,
  };
  final prefix = '$frameworkName.framework';
  final FrameworkZipEntry? binEntry =
      entries['$prefix/Versions/A/$frameworkName'];
  if (binEntry == null || binEntry.isSymlink || !binEntry.isExecutable) {
    throw StateError(
      'Expected executable Mach-O entry "$prefix/Versions/A/$frameworkName" '
      'in $frameworkZipPath, got: $binEntry',
    );
  }
  _verifyMachODylibBytes(
    binEntry.data,
    '$frameworkZipPath:$prefix/Versions/A/$frameworkName',
  );

  final FrameworkZipEntry? plistEntry =
      entries['$prefix/Versions/A/Resources/Info.plist'];
  if (plistEntry == null || plistEntry.isSymlink) {
    throw StateError(
      'Expected regular file entry "$prefix/Versions/A/Resources/Info.plist" '
      'in $frameworkZipPath',
    );
  }
  _verifyFrameworkInfoPlistXml(
    utf8.decode(plistEntry.data),
    frameworkName,
    '$frameworkZipPath:$prefix/Versions/A/Resources/Info.plist',
  );

  _checkFrameworkZipSymlinks(entries, frameworkZipPath, prefix, frameworkName);
}

/// Checks the expected symlink entries of a framework ZIP archive.
void _checkFrameworkZipSymlinks(
  Map<String, FrameworkZipEntry> entries,
  String frameworkZipPath,
  String prefix,
  String frameworkName,
) {
  final expectedLinks = <String, String>{
    '$prefix/Versions/Current': 'A',
    '$prefix/$frameworkName': 'Versions/Current/$frameworkName',
    '$prefix/Resources': 'Versions/Current/Resources',
  };
  for (final MapEntry<String, String> expected in expectedLinks.entries) {
    final FrameworkZipEntry? entry = entries[expected.key];
    if (entry == null || !entry.isSymlink) {
      throw StateError(
        'Expected symlink entry "${expected.key}" in $frameworkZipPath, '
        'found: ${entry == null ? "missing" : "regular file"}',
      );
    }
    final String target = utf8.decode(entry.data);
    if (target != expected.value) {
      throw StateError(
        'Expected symlink "${expected.key}" -> "${expected.value}" in '
        '$frameworkZipPath, got "$target"',
      );
    }
  }
}
