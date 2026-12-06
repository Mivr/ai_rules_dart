// What a module's compile read of the Dart environment, and the per-flavour
// fix-up of a module compiled without it.
//
// The front end evaluates `String.fromEnvironment`, `int.fromEnvironment`,
// `bool.fromEnvironment` and `bool.hasEnvironment` where a library compiles,
// against the environment of the compile, and the VM target reads
// `dart.vm.product` from it. Every such read goes through the map the compile
// was given: [RecordingDefines] is that map, and records each key read and
// the value the compile saw. Any other use of the map (its keys, its length,
// a copy of it) records that the compile read all of it.
//
// A debug application compiles its modules once without its environment and
// then, per flavour, fixes each module up ([fixupReason]): a module whose
// compile read no key the flavour gives another value, and which used nothing
// of a dependency the flavour compiled again that changed, is the same bytes
// in the flavour, and is copied ([copyShared]); any other module compiles
// again with the flavour's environment, as it would without sharing.
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:io';

/// The environment of one compile, recording what the compile reads of it
/// while [armed].
class RecordingDefines extends MapBase<String, String> {
  RecordingDefines(Map<String, String> defines) : _defines = Map.of(defines);

  final Map<String, String> _defines;

  /// Whether reads are recorded: only while the front end compiles.
  bool armed = false;

  /// Keys whose reads are not recorded, because the reader records them
  /// itself, only where they matter (see [record] and `_ProductRecording`).
  final Set<String> exempt = {};

  /// Records that the compile read [key], as a read of it would.
  void record(String key) {
    if (armed) read[key] = _defines[key];
  }

  /// Each key read, with the value the compile saw (null: not defined).
  final Map<String, String?> read = {};

  /// Whether the compile used the map otherwise than by key.
  bool all = false;

  @override
  String? operator [](Object? key) {
    final String? value = _defines[key];
    if (armed && !exempt.contains(key)) {
      if (key is String) {
        read[key] = value;
      } else {
        all = true;
      }
    }
    return value;
  }

  @override
  bool containsKey(Object? key) {
    if (armed && !exempt.contains(key)) {
      if (key is String) {
        read[key] = _defines[key];
      } else {
        all = true;
      }
    }
    return _defines.containsKey(key);
  }

  @override
  Iterable<String> get keys {
    if (armed) all = true;
    return _defines.keys;
  }

  @override
  int get length {
    if (armed) all = true;
    return _defines.length;
  }

  @override
  bool get isEmpty {
    if (armed) all = true;
    return _defines.isEmpty;
  }

  @override
  bool get isNotEmpty => !isEmpty;

  @override
  void operator []=(String key, String value) {
    if (armed) all = true;
    _defines[key] = value;
  }

  @override
  String? remove(Object? key) {
    if (armed) all = true;
    return _defines.remove(key);
  }

  @override
  void clear() {
    if (armed) all = true;
    _defines.clear();
  }
}

/// What the compiles of one request read of the environment: the union of
/// every compile's reads, and, for a module the worker keeps, of the reads of
/// the compiles whose libraries it reuses.
class EnvReads {
  final Map<String, String?> read = {};
  bool all = false;

  void add(EnvReads other) {
    read.addAll(other.read);
    all |= other.all;
  }

  void addRecorded(RecordingDefines defines) {
    read.addAll(defines.read);
    all |= defines.all;
  }

  /// Writes the record `--output-env-record` names: a JSON object with
  /// `all` and `read`, each key read with its value, null for none.
  void write(String path) {
    final List<String> keys = read.keys.toList()..sort();
    File(path).writeAsStringSync(
      '${jsonEncode({
        'all': all,
        'read': {for (final String key in keys) key: read[key]},
      })}\n',
    );
  }
}

/// What a flavour's fix-up of a module is given of the module's shared
/// compile (`--fixup-of`).
typedef FixupOf = ({
  String kmod,
  String outline,
  String excluded,
  String unused,
  String envRecord,
  String? digests,
});

/// One dependency module of a fix-up (`--fixup-dep`): its outline in the
/// flavour, the flavour's marker of it, and its shared outline.
typedef FixupDep = ({String outline, String marker, String sharedOutline});

/// The marker of a module the flavour copied from the shared compile.
const fixupCopied = 'copied';

/// The marker of a module the flavour compiled again, to the shared bytes.
const fixupSame = 'compiled-same';

/// The marker of a module the flavour compiled again, to other bytes.
const fixupCompiled = 'compiled';

/// Why a flavour compiles its module again, or null when the shared module
/// is the flavour's own, byte for byte.
///
/// [defines] is the flavour's environment, [inputModules] the dependency
/// outlines of the flavour's compile, [inputLibraryDigests] the digest
/// directory of each that has them, and [sharedDigests] the shared digest
/// directory of each of those, by its outline in the flavour.
String? fixupReason(
  FixupOf of,
  List<FixupDep> deps,
  Map<String, String> sharedDigests,
  Map<String, String> defines,
  List<String> inputModules,
  Map<String, String> inputLibraryDigests,
) {
  final record =
      jsonDecode(File(of.envRecord).readAsStringSync()) as Map<String, dynamic>;
  if (record['all'] != false) {
    return 'env: the shared compile read the whole environment';
  }
  final read = record['read'] as Map<String, dynamic>;
  for (final MapEntry(:String key, :Object? value) in read.entries) {
    if (defines[key] != value) {
      return 'env: the module reads $key, which the flavour sets otherwise';
    }
  }
  final Set<String> dirs = inputModules.toSet();
  final Set<String> mapped = {for (final FixupDep dep in deps) dep.outline};
  if (deps.length != mapped.length ||
      mapped.length != dirs.length ||
      !dirs.containsAll(mapped)) {
    throw const FormatException(
      '--fixup-dep names each --input-kmod of the request once.',
    );
  }
  final Set<String> unused = File(of.unused).readAsLinesSync().toSet();
  for (final FixupDep dep in deps) {
    final String marker = File(dep.marker).readAsStringSync().trim();
    // The flavour's outputs are the shared ones, byte for byte.
    if (marker == fixupCopied || marker == fixupSame) continue;
    if (marker != fixupCompiled) {
      throw FormatException('${dep.marker}: not a fix-up marker: $marker');
    }
    // The dependency compiled again in the flavour. The shared compile used
    // its whole outline unless the unused-inputs list names it.
    if (!unused.contains(dep.sharedOutline)) {
      return 'dep: the module used ${dep.sharedOutline} whole, which the '
          'flavour compiled again';
    }
    final String? flavour = inputLibraryDigests[dep.outline];
    if (flavour == null) continue;
    final String shared =
        sharedDigests[dep.outline] ??
        (throw FormatException(
          '--fixup-dep-digests names no shared digests of ${dep.outline}.',
        ));
    for (final String file in digestFiles(shared)) {
      if (unused.contains('$shared/$file')) continue;
      final source = File('$shared/$file');
      final target = File('$flavour/$file');
      if (!target.existsSync() ||
          !_sameBytes(source.readAsBytesSync(), target.readAsBytesSync())) {
        return 'dep: the module used $shared/$file, which the flavour '
            'changed';
      }
    }
  }
  return null;
}

/// The files of a module's library digests, relative to their directory,
/// sorted: every file the compile wrote there (each library's digest, the
/// list of them, the name shards, the extensions).
List<String> digestFiles(String root) {
  final dir = Directory(root);
  return [
    for (final FileSystemEntity entity in dir.listSync(recursive: true))
      if (entity is File)
        entity.path.substring(dir.path.length + 1).replaceAll(r'\', '/'),
  ]..sort();
}

/// Writes the flavour's outputs as copies of the shared compile's: the
/// module, its outline, its left-out list and its library digests.
void copyShared(
  FixupOf of, {
  required String kmod,
  required String? outline,
  required String? excluded,
  required String? digests,
}) {
  _copyTree(of.kmod, kmod);
  if (outline != null) _copyTree(of.outline, outline);
  if (excluded != null) File(of.excluded).copySync(excluded);
  if (digests != null) {
    final String? shared = of.digests;
    if (shared == null) {
      throw const FormatException(
        '--output-library-digests needs the shared digests in --fixup-of.',
      );
    }
    for (final String file in digestFiles(shared)) {
      final target = File('$digests/$file');
      target.parent.createSync(recursive: true);
      File('$shared/$file').copySync(target.path);
    }
  }
}

/// Whether the flavour's outputs, compiled again, are the shared ones byte for
/// byte: a dependant then needs no other look at them.
bool sameAsShared(
  FixupOf of, {
  required String kmod,
  required String? outline,
  required String? excluded,
  required String? digests,
}) {
  if (!_sameTree(of.kmod, kmod)) return false;
  if (outline != null && !_sameTree(of.outline, outline)) return false;
  if (excluded != null &&
      !_sameBytes(
        File(of.excluded).readAsBytesSync(),
        File(excluded).readAsBytesSync(),
      )) {
    return false;
  }
  if (digests != null) {
    final String? shared = of.digests;
    if (shared == null) return false;
    final List<String> files = digestFiles(shared);
    if (files.length != digestFiles(digests).length) return false;
    for (final String file in files) {
      final target = File('$digests/$file');
      if (!target.existsSync() ||
          !_sameBytes(
            File('$shared/$file').readAsBytesSync(),
            target.readAsBytesSync(),
          )) {
        return false;
      }
    }
  }
  return true;
}

bool _sameTree(String a, String b) {
  final List<String> left = digestFiles(a);
  if (left.length != digestFiles(b).length) return false;
  for (final String file in left) {
    final target = File('$b/$file');
    if (!target.existsSync() ||
        !_sameBytes(
          File('$a/$file').readAsBytesSync(),
          target.readAsBytesSync(),
        )) {
      return false;
    }
  }
  return true;
}

void _copyTree(String from, String to) {
  final source = Directory(from);
  Directory(to).createSync(recursive: true);
  for (final FileSystemEntity entity in source.listSync(recursive: true)) {
    final String rel = entity.path.substring(source.path.length + 1);
    if (entity is Directory) {
      Directory('$to/$rel').createSync(recursive: true);
    } else if (entity is File) {
      File('$to/$rel').parent.createSync(recursive: true);
      entity.copySync('$to/$rel');
    }
  }
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
