// Links an executable's kernel from the kernels its entry reaches, or a shared
// base kernel from `--seed-module` directories. Run by `kernel_link_action` in
// `dart/private/dart_kernel.bzl`.
//
// The arguments are a params file holding optional flags (`--write-keys <path>`,
// `--base-keys <path>`, repeatable `--seed-module <dir>`), `<output>`, the entry
// module's directory (when `--seed-module` is not used), and then each dependency
// module's directory, one per line. Each directory holds an `index.json` that
// lists its kernels: the file of each, the keys of the libraries it defines, and
// the keys it imports. The entry's index names the entry kernel and what the
// entry imports.
//
// The link walks the imports from the entry (or seed modules), and writes only
// the kernels it reaches. The entry kernel comes first, then each dependency
// kernel after every kernel it imports. When `--base-keys <path>` is passed, any
// dependency kernel whose `<dir>:<dill>` key is already in the base kernel is
// skipped from the output (while still traversed during reachability so
// transitive imports through base modules are discovered).
//
// The entry comes first because the VM runs the `main` of the first component that
// has one, and a dependency's component can have a `main` of its own: a library that
// defines `main` for its CLI, say. Linking the entry last ran that library's `main`
// instead of the test's, and the test hung. With the entry first the test's `main` runs.
//
// The VM loads a file of concatenated kernels as one program. This is a compiled
// `dart_binary` of the exec platform, so the link runs without the SDK as an input,
// and a `dart_test` can name it as an executable attribute.
//
// Supports both one-shot execution (with `@flagfile` expansion) and Bazel's
// `--persistent_worker` binary protobuf protocol over stdin/stdout, caching
// parsed `index.json` manifests, `--base-keys` sets, and `.dill` bytes across
// requests. The caches hold at most `--max-cache-mb=N` megabytes together
// (1024 by default, enough for every kernel of an app of about 60k files),
// least recently used first out; `--max-cache-mb=0` keeps nothing. The flag
// is a startup argument: `--worker_extra_flag=DartKernelLink=--max-cache-mb=N`.
// The linked kernel is written as it is read, so the output is never held in
// memory whole.
//
// With `--worker-timing` (or `RULES_DART_WORKER_TIMING=1`; see
// `lib/worker_timing.dart`) each request also writes one line to stderr: the
// time each phase took, what the caches served and read, and why they dropped
// what they kept.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// Shared through `srcs`: this binary is
// an implicit exec tool of every `dart_library`, so it takes no
// `dart_library` dependency (that would be a cycle).
import 'lib/worker_protocol.dart';
import 'lib/worker_timing.dart';

const _tool = 'kernel_link';

/// A kernel an index lists: its file, its `<dir>:<dill>` key, and what it defines and imports.
///
/// A kernel in a bundle (an index entry with `bundle`, `offset` and `length`)
/// is the [length] bytes at [offset] of the file [path], which holds other
/// kernels too; any other is the whole of its file.
class _Kernel {
  _Kernel(
    this.path,
    this.key,
    this.defines,
    this.imports, {
    this.offset,
    this.length,
  });

  final String path;
  final String key;
  final List<String> defines;
  final List<String> imports;
  final int? offset;
  final int? length;

  /// What messages call this kernel: its file, or its key when its file holds
  /// others too.
  String get name => offset == null ? path : key;

  /// The bytes of this kernel in [file], the contents of [path].
  Uint8List bytesIn(Uint8List file) {
    final int? start = offset;
    final int? size = length;
    if (start == null || size == null) return file;
    if (start < 0 || size < 0 || start + size > file.length) {
      throw FormatException(
        'kernel_link: the index lists $key at bytes $start to ${start + size} '
        'of $path, which has ${file.length}.',
      );
    }
    return Uint8List.sublistView(file, start, start + size);
  }
}

/// The kernel an index entry of [dir] lists. An entry with `bundle` must
/// give `offset` and `length` as whole numbers: one that does not fails the
/// link naming the kernel and its bundle.
_Kernel _kernelOf(String dir, Map<String, dynamic> scc) {
  final String key = '$dir:${scc['dill']}';
  final Object? bundle = scc['bundle'];
  int? offset;
  int? length;
  if (bundle != null) {
    final Object? at = scc['offset'];
    final Object? size = scc['length'];
    if (at is! int || size is! int) {
      throw FormatException(
        'kernel_link: the index lists $key in the bundle $dir/$bundle '
        'without a whole-number offset and length '
        '(offset: $at, length: $size).',
      );
    }
    offset = at;
    length = size;
  }
  return _Kernel(
    '$dir/${bundle ?? scc['dill']}',
    key,
    (scc['defines'] as List).cast<String>(),
    (scc['imports'] as List).cast<String>()..sort(),
    offset: offset,
    length: length,
  );
}

class _CachedEntry<T> {
  _CachedEntry({
    required this.value,
    required this.inputDigest,
    required this.contentSha256,
    required this.byteSize,
    required this.tick,
  });

  final T value;
  final Uint8List? inputDigest;
  final Uint8List? contentSha256;
  final int byteSize;
  int tick;
}

/// Caches parsed `index.json` manifests, `--base-keys` sets, and `.dill` bytes
/// across persistent-worker requests within a single byte budget.
///
/// Bazel 9.3.0 expands tree artifacts (`declare_directory`, such as `.kmod` and
/// `.koutline`) in `WorkRequest.inputs` into individual file entries, each with
/// its own SHA-256 digest, and never sends an entry for the tree-artifact
/// directory itself. Cache lookups therefore match exact or normalized file
/// paths in `WorkRequest.inputs` and fall back to reading from disk when no
/// per-file digest is present.
class KernelLinkCache {
  KernelLinkCache({
    this.maxCacheBytes = defaultMaxCacheBytes,
    int? maxIndexCacheBytes,
    int? maxBaseKeysCacheBytes,
    int? maxSingleDillBytes,
  }) : maxIndexCacheBytes =
           maxIndexCacheBytes ??
           _share(maxCacheBytes, indexShare, minMaxIndexCacheBytes),
       maxBaseKeysCacheBytes =
           maxBaseKeysCacheBytes ??
           _share(maxCacheBytes, indexShare, minMaxBaseKeysCacheBytes),
       maxSingleDillBytes =
           maxSingleDillBytes ??
           _share(maxCacheBytes, singleDillShare, minMaxSingleDillBytes);

  /// The default budget of all caches together. The kernels an app of about
  /// 60k files links come to about 850 MB: with less, every link evicts what
  /// the next one reads.
  static const int defaultMaxCacheBytes = 1024 * 1024 * 1024;

  /// The parsed `index.json` manifests, and the `--base-keys` sets, may each
  /// take up to this share of the budget (an app of about 600 modules has
  /// about 20 MB of manifests), but never less than their minimum.
  static const int indexShare = 8;
  static const int minMaxIndexCacheBytes = 8 * 1024 * 1024;
  static const int minMaxBaseKeysCacheBytes = 8 * 1024 * 1024;

  /// A single kernel is cached when it is at most this share of the budget,
  /// or at most its minimum.
  static const int singleDillShare = 16;
  static const int minMaxSingleDillBytes = 16 * 1024 * 1024;

  /// [total] / [share], and at least [floor], but never more than [total].
  static int _share(int total, int share, int floor) {
    final int part = total ~/ share;
    final atLeast = part < floor ? floor : part;
    return atLeast < total ? atLeast : total;
  }

  final int maxCacheBytes;
  final int maxIndexCacheBytes;
  final int maxBaseKeysCacheBytes;
  final int maxSingleDillBytes;

  final _indexCache = <String, _CachedEntry<List<_Kernel>>>{};
  final _baseKeysCache = <String, _CachedEntry<Set<String>>>{};
  final _dillCache = <String, _CachedEntry<Uint8List>>{};
  int _indexBytesTotal = 0;
  int _baseKeysBytesTotal = 0;
  int _dillBytesTotal = 0;
  int _clock = 0;

  int get indexBytes => _indexBytesTotal;
  int get baseKeysBytes => _baseKeysBytesTotal;
  int get dillBytes => _dillBytesTotal;
  int get totalBytes =>
      _indexBytesTotal + _baseKeysBytesTotal + _dillBytesTotal;

  int get indexEntryCount => _indexCache.length;
  int get baseKeysEntryCount => _baseKeysCache.length;
  int get dillEntryCount => _dillCache.length;

  // What the caches did since the last [takeCounts].
  int _hits = 0;
  int _reads = 0;
  int _stale = 0;
  int _evicted = 0;
  int _uncacheable = 0;

  /// What the caches did since the last call, and resets it: `hits`, inputs
  /// served from a cache; `reads`, inputs read from disk; `stale`, of those,
  /// inputs whose cached copy was dropped because it changed; `evicted`,
  /// entries dropped to stay within the byte budgets; `uncacheable`, inputs
  /// too large to keep.
  Map<String, int> takeCounts() {
    final counts = <String, int>{
      'hits': _hits,
      'reads': _reads,
      'stale': _stale,
      'evicted': _evicted,
      'uncacheable': _uncacheable,
    };
    _hits = _reads = _stale = _evicted = _uncacheable = 0;
    return counts;
  }

  /// Returns an unpinned copy of [bytes] when it views a larger [ByteBuffer].
  static Uint8List _unpin(Uint8List bytes) =>
      bytes.buffer.lengthInBytes == bytes.lengthInBytes
      ? bytes
      : Uint8List.fromList(bytes);

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static Uint8List? _lookupDigest(String path, Map<String, Uint8List>? inputs) {
    if (inputs == null) return null;
    final Uint8List? direct = inputs[path];
    if (direct != null && direct.isNotEmpty) return direct;
    final String norm = normalizePath(path);
    if (norm != path) {
      final Uint8List? normHit = inputs[norm];
      if (normHit != null && normHit.isNotEmpty) return normHit;
    }
    if (!norm.startsWith('/')) {
      final Uint8List? dotHit = inputs['./$norm'];
      if (dotHit != null && dotHit.isNotEmpty) return dotHit;
    }
    return null;
  }

  void _evictForTotalBudget(int incomingBytes) {
    while (totalBytes + incomingBytes > maxCacheBytes) {
      String? oldestIndexKey;
      int? oldestIndexTick;
      if (_indexCache.isNotEmpty) {
        final MapEntry<String, _CachedEntry<List<_Kernel>>> first =
            _indexCache.entries.first;
        oldestIndexKey = first.key;
        oldestIndexTick = first.value.tick;
      }

      String? oldestBaseKey;
      int? oldestBaseTick;
      if (_baseKeysCache.isNotEmpty) {
        final MapEntry<String, _CachedEntry<Set<String>>> first =
            _baseKeysCache.entries.first;
        oldestBaseKey = first.key;
        oldestBaseTick = first.value.tick;
      }

      String? oldestDillKey;
      int? oldestDillTick;
      if (_dillCache.isNotEmpty) {
        final MapEntry<String, _CachedEntry<Uint8List>> first =
            _dillCache.entries.first;
        oldestDillKey = first.key;
        oldestDillTick = first.value.tick;
      }

      if (oldestIndexTick == null &&
          oldestBaseTick == null &&
          oldestDillTick == null) {
        break;
      }

      // Evict the globally least-recently-used entry across all three maps.
      int minTick = oldestDillTick ?? oldestIndexTick ?? oldestBaseTick!;
      if (oldestIndexTick != null && oldestIndexTick < minTick) {
        minTick = oldestIndexTick;
      }
      if (oldestBaseTick != null && oldestBaseTick < minTick) {
        minTick = oldestBaseTick;
      }

      if (oldestDillTick != null && oldestDillTick == minTick) {
        final _CachedEntry<Uint8List> removed = _dillCache.remove(
          oldestDillKey!,
        )!;
        _dillBytesTotal -= removed.byteSize;
        _evicted++;
      } else if (oldestIndexTick != null && oldestIndexTick == minTick) {
        final _CachedEntry<List<_Kernel>> removed = _indexCache.remove(
          oldestIndexKey!,
        )!;
        _indexBytesTotal -= removed.byteSize;
        _evicted++;
      } else if (oldestBaseTick != null) {
        final _CachedEntry<Set<String>> removed = _baseKeysCache.remove(
          oldestBaseKey!,
        )!;
        _baseKeysBytesTotal -= removed.byteSize;
        _evicted++;
      }
    }
  }

  /// Evicts index entries, then others, until [entryBytes] more fit.
  void _makeRoomForIndex(int entryBytes) {
    while (_indexBytesTotal + entryBytes > maxIndexCacheBytes &&
        _indexCache.isNotEmpty) {
      final _CachedEntry<List<_Kernel>> removed = _indexCache.remove(
        _indexCache.keys.first,
      )!;
      _indexBytesTotal -= removed.byteSize;
      _evicted++;
    }
    _evictForTotalBudget(entryBytes);
  }

  List<_Kernel> kernelsOf(String dir, Map<String, Uint8List>? inputs) {
    final String normDir = normalizePath(dir);
    final indexPath = '$dir/index.json';
    final Uint8List? digest = _lookupDigest(indexPath, inputs);
    final bool hasDigest = digest != null && digest.isNotEmpty;
    final _CachedEntry<List<_Kernel>>? cached = _indexCache.remove(normDir);
    if (cached != null) {
      if (hasDigest &&
          cached.inputDigest != null &&
          _sameBytes(digest, cached.inputDigest!)) {
        cached.tick = ++_clock;
        _indexCache[normDir] = cached;
        _hits++;
        return cached.value;
      }
      _indexBytesTotal -= cached.byteSize;
    }

    final Uint8List bytes = File(indexPath).readAsBytesSync();
    final int entryBytes = bytes.length;
    final Uint8List? contentSha256 = hasDigest ? null : sha256Of(bytes);
    if (!hasDigest &&
        cached != null &&
        cached.byteSize == entryBytes &&
        cached.contentSha256 != null &&
        _sameBytes(contentSha256!, cached.contentSha256!)) {
      if (entryBytes <= maxIndexCacheBytes && entryBytes <= maxCacheBytes) {
        _makeRoomForIndex(entryBytes);
        cached.tick = ++_clock;
        _indexCache[normDir] = cached;
        _indexBytesTotal += entryBytes;
      }
      _hits++;
      return cached.value;
    }
    _reads++;
    if (cached != null) _stale++;

    final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final List<_Kernel> kernels = [
      for (final scc in (json['sccs'] as List).cast<Map<String, dynamic>>())
        _kernelOf(dir, scc),
    ];
    if (entryBytes > maxIndexCacheBytes || entryBytes > maxCacheBytes) {
      _uncacheable++;
    }
    if (entryBytes <= maxIndexCacheBytes && entryBytes <= maxCacheBytes) {
      _makeRoomForIndex(entryBytes);
      _indexCache[normDir] = _CachedEntry(
        value: kernels,
        inputDigest: hasDigest ? _unpin(digest) : null,
        contentSha256: contentSha256,
        byteSize: entryBytes,
        tick: ++_clock,
      );
      _indexBytesTotal += entryBytes;
    }
    return kernels;
  }

  /// Evicts base-key entries, then others, until [entryBytes] more fit.
  void _makeRoomForBaseKeys(int entryBytes) {
    while (_baseKeysBytesTotal + entryBytes > maxBaseKeysCacheBytes &&
        _baseKeysCache.isNotEmpty) {
      final _CachedEntry<Set<String>> removed = _baseKeysCache.remove(
        _baseKeysCache.keys.first,
      )!;
      _baseKeysBytesTotal -= removed.byteSize;
      _evicted++;
    }
    _evictForTotalBudget(entryBytes);
  }

  Set<String> baseKeysOf(String path, Map<String, Uint8List>? inputs) {
    final String key = normalizePath(path);
    final Uint8List? digest = _lookupDigest(path, inputs);
    final bool hasDigest = digest != null && digest.isNotEmpty;
    final _CachedEntry<Set<String>>? cached = _baseKeysCache.remove(key);
    if (cached != null) {
      if (hasDigest &&
          cached.inputDigest != null &&
          _sameBytes(digest, cached.inputDigest!)) {
        cached.tick = ++_clock;
        _baseKeysCache[key] = cached;
        _hits++;
        return cached.value;
      }
      _baseKeysBytesTotal -= cached.byteSize;
    }

    final Uint8List bytes = File(path).readAsBytesSync();
    final int entryBytes = bytes.length;
    final Uint8List? contentSha256 = hasDigest ? null : sha256Of(bytes);
    if (!hasDigest &&
        cached != null &&
        cached.byteSize == entryBytes &&
        cached.contentSha256 != null &&
        _sameBytes(contentSha256!, cached.contentSha256!)) {
      if (entryBytes <= maxBaseKeysCacheBytes && entryBytes <= maxCacheBytes) {
        _makeRoomForBaseKeys(entryBytes);
        cached.tick = ++_clock;
        _baseKeysCache[key] = cached;
        _baseKeysBytesTotal += entryBytes;
      }
      _hits++;
      return cached.value;
    }
    _reads++;
    if (cached != null) _stale++;

    final keys = <String>{};
    for (final String line in const LineSplitter().convert(
      utf8.decode(bytes),
    )) {
      final String trimmed = line.trim();
      if (trimmed.isNotEmpty) keys.add(trimmed);
    }
    if (entryBytes > maxBaseKeysCacheBytes || entryBytes > maxCacheBytes) {
      _uncacheable++;
    }
    if (entryBytes <= maxBaseKeysCacheBytes && entryBytes <= maxCacheBytes) {
      _makeRoomForBaseKeys(entryBytes);
      _baseKeysCache[key] = _CachedEntry(
        value: keys,
        inputDigest: hasDigest ? _unpin(digest) : null,
        contentSha256: contentSha256,
        byteSize: entryBytes,
        tick: ++_clock,
      );
      _baseKeysBytesTotal += entryBytes;
    }
    return keys;
  }

  Uint8List dillBytesOf(String path, Map<String, Uint8List>? inputs) {
    final String key = normalizePath(path);
    final Uint8List? digest = _lookupDigest(path, inputs);
    final bool hasDigest = digest != null && digest.isNotEmpty;
    final _CachedEntry<Uint8List>? cached = _dillCache.remove(key);
    if (cached != null) {
      if (hasDigest &&
          cached.inputDigest != null &&
          _sameBytes(digest, cached.inputDigest!)) {
        cached.tick = ++_clock;
        _dillCache[key] = cached;
        _hits++;
        return cached.value;
      }
      _dillBytesTotal -= cached.byteSize;
      _stale++;
    }

    final Uint8List bytes = _unpin(File(path).readAsBytesSync());
    final int entryBytes = bytes.length;
    _reads++;
    if (entryBytes > maxSingleDillBytes || entryBytes > maxCacheBytes) {
      _uncacheable++;
    }
    if (entryBytes <= maxSingleDillBytes && entryBytes <= maxCacheBytes) {
      while (_dillBytesTotal + entryBytes > maxCacheBytes &&
          _dillCache.isNotEmpty) {
        final String oldestKey = _dillCache.keys.first;
        final _CachedEntry<Uint8List> removed = _dillCache.remove(oldestKey)!;
        _dillBytesTotal -= removed.byteSize;
        _evicted++;
      }
      _evictForTotalBudget(entryBytes);
      _dillCache[key] = _CachedEntry(
        value: bytes,
        inputDigest: hasDigest ? _unpin(digest) : null,
        contentSha256: null,
        byteSize: entryBytes,
        tick: ++_clock,
      );
      _dillBytesTotal += entryBytes;
    }
    return bytes;
  }
}

Future<void> main(List<String> args) async {
  final List<String> expanded = expandParamFiles(args);
  final bool timing = takeWorkerTiming(expanded);
  final int? maxCacheMb = takeMaxCacheMb(expanded);
  final cache = maxCacheMb == null
      ? KernelLinkCache()
      : KernelLinkCache(maxCacheBytes: maxCacheMb << 20);
  if (expanded.contains('--persistent_worker')) {
    await _runPersistentWorker(cache, timing: timing);
    return;
  }
  final WorkerTiming? timed = timing ? WorkerTiming(_tool) : null;
  final int code = linkOne(
    expanded,
    cache: cache,
    errSink: stderr,
    timing: timed,
  );
  if (timed != null) _reportTiming(timed, cache, code, 0);
  if (code != 0) exit(code);
}

/// Writes [timing]'s line to stderr, with what [cache] did for the request;
/// [served] is how many requests came before it.
void _reportTiming(
  WorkerTiming timing,
  KernelLinkCache cache,
  int code,
  int served,
) {
  final Map<String, int> counts = cache.takeCounts();
  counts.forEach(timing.fact);
  timing
    ..fact('cache', '${(cache.totalBytes + (1 << 19)) >> 20}MB')
    ..fact('exit', code);
  if (served == 0) {
    timing.reason('cold-start: the first request of this worker');
  }
  if (counts['stale']! > 0) {
    timing.reason('changed: ${counts['stale']} cached inputs had new contents');
  }
  if (counts['evicted']! > 0) {
    timing.reason(
      'evicted: ${counts['evicted']} cached inputs, to stay within '
      '${cache.maxCacheBytes >> 20} MB',
    );
  }
  if (counts['uncacheable']! > 0) {
    timing.reason(
      'uncacheable: ${counts['uncacheable']} inputs over the size limits',
    );
  }
  stderr.writeln(timing.line());
}

/// Removes every `--max-cache-mb=N` from [args], and returns the last N: the
/// budget of the link caches, in megabytes.
int? takeMaxCacheMb(List<String> args) {
  const flag = '--max-cache-mb=';
  int? megabytes;
  args.removeWhere((String arg) {
    if (!arg.startsWith(flag)) return false;
    final int? value = int.tryParse(arg.substring(flag.length));
    if (value == null || value < 0) {
      throw FormatException(
        '$arg: --max-cache-mb takes a number of megabytes, 0 or more.',
      );
    }
    megabytes = value;
    return true;
  });
  return megabytes;
}

Future<void> _runPersistentWorker(
  KernelLinkCache cache, {
  required bool timing,
}) async {
  var served = 0;
  await for (final bytes in WorkerFrames(stdin)) {
    final request = WorkerRequest.read(bytes, copyDigests: false);
    if (request.cancel) continue;
    final output = StringBuffer();
    var code = 1;
    final WorkerTiming? timed = timing ? WorkerTiming(_tool) : null;
    try {
      final List<String> expanded = expandParamFiles(request.arguments);
      code = linkOne(
        expanded,
        cache: cache,
        inputs: request.inputs,
        errSink: output,
        timing: timed,
      );
    } on Object catch (e, st) {
      // A worker must answer every request, so this stays broad; the error
      // goes to the work response and to stderr (Bazel keeps worker stderr
      // in the worker log).
      stderr.writeln('kernel_link: unhandled exception: $e');
      stderr.writeln(st);
      output
        ..writeln('kernel_link: unhandled exception: $e')
        ..writeln(st);
      code = 1;
    }
    if (timed != null) _reportTiming(timed, cache, code, served);
    served++;
    stdout.add(
      WorkerResponse(
        exitCode: code,
        output: output.toString(),
        requestId: request.requestId,
      ).write(),
    );
    await stdout.flush();
  }
}

int linkOne(
  List<String> rawArgs, {
  required KernelLinkCache cache,
  Map<String, Uint8List>? inputs,
  required StringSink errSink,
  WorkerTiming? timing,
}) {
  final _LinkArgs parsed = _parseLinkArgs(rawArgs);
  final String output = parsed.paths[0];
  timing?.subject = output;
  final _Kernel? entry;
  final Iterable<String> depDirs;
  if (parsed.seedModules.isEmpty) {
    entry = cache.kernelsOf(parsed.paths[1], inputs).single;
    depDirs = parsed.paths.skip(2);
  } else {
    entry = null;
    depDirs = parsed.paths.skip(1);
  }

  final ({Map<String, List<_Kernel>> kernelsByDir, Map<String, _Kernel> owner})
  indexed = _indexKernels(
    cache,
    seedModules: parsed.seedModules,
    depDirs: depDirs,
    inputs: inputs,
  );
  final Set<String> baseKeys = parsed.baseKeysPath != null
      ? cache.baseKeysOf(parsed.baseKeysPath!, inputs)
      : const <String>{};
  timing?.lap('index');

  final walker = _LinkWalker(
    owner: indexed.owner,
    baseKeys: baseKeys,
    errSink: errSink,
  );
  if (entry != null) {
    walker.visitImports(entry.imports, importerPath: entry.path);
  } else {
    walker.visitSeeds(indexed.kernelsByDir, parsed.seedModules);
  }
  if (walker.missingModule) return 1;

  final List<_Kernel> linked = [if (entry != null) entry, ...walker.order];
  if (!_checkDuplicateDefines(linked, errSink)) return 1;
  timing?.lap('walk');

  _emitLinked((
    output: output,
    platform: parsed.platform,
    entry: entry,
    order: walker.order,
    baseKeys: baseKeys,
    writeKeysPath: parsed.writeKeysPath,
    cache: cache,
    inputs: inputs,
    timing: timing,
  ));
  return 0;
}

/// Parsed `linkOne` command line.
typedef _LinkArgs = ({
  String? writeKeysPath,
  String? baseKeysPath,
  String? platform,
  List<String> seedModules,
  List<String> paths,
});

/// Splits the runner flags from the output, entry, and dependency paths.
_LinkArgs _parseLinkArgs(List<String> rawArgs) {
  String? writeKeysPath;
  String? baseKeysPath;
  String? platform;
  final seedModules = <String>[];
  final paths = <String>[];
  for (var i = 0; i < rawArgs.length; i++) {
    final String arg = rawArgs[i];
    if (arg.isEmpty) continue;
    if (arg == '--write-keys') {
      writeKeysPath = rawArgs[++i];
    } else if (arg == '--base-keys') {
      baseKeysPath = rawArgs[++i];
    } else if (arg == '--seed-module') {
      seedModules.add(rawArgs[++i]);
    } else if (arg == '--platform' && i + 1 < rawArgs.length) {
      platform = rawArgs[++i];
    } else if (arg.startsWith('--platform=')) {
      platform = arg.substring('--platform='.length);
    } else {
      paths.add(arg);
    }
  }
  return (
    writeKeysPath: writeKeysPath,
    baseKeysPath: baseKeysPath,
    platform: platform,
    seedModules: seedModules,
    paths: paths,
  );
}

/// The kernels each seed and dependency directory provides, and which kernel
/// owns each defined library.
({Map<String, _Kernel> owner, Map<String, List<_Kernel>> kernelsByDir})
_indexKernels(
  KernelLinkCache cache, {
  required List<String> seedModules,
  required Iterable<String> depDirs,
  required Map<String, Uint8List>? inputs,
}) {
  final owner = <String, _Kernel>{};
  final kernelsByDir = <String, List<_Kernel>>{};
  for (final dir in <String>{...seedModules, ...depDirs}) {
    final List<_Kernel> kernels = cache.kernelsOf(dir, inputs);
    kernelsByDir[dir] = kernels;
    for (final kernel in kernels) {
      for (final String key in kernel.defines) {
        owner.putIfAbsent(key, () => kernel);
      }
    }
  }
  return (owner: owner, kernelsByDir: kernelsByDir);
}

/// Walks kernel imports in dependency order, reporting missing modules.
class _LinkWalker {
  _LinkWalker({
    required this.owner,
    required this.baseKeys,
    required this.errSink,
  });

  final Map<String, _Kernel> owner;
  final Set<String> baseKeys;
  final StringSink errSink;
  final List<_Kernel> order = [];
  final Set<_Kernel> visited = {};
  var missingModule = false;

  void visit(_Kernel kernel) {
    if (baseKeys.contains(kernel.key) || !visited.add(kernel)) return;
    visitImports(kernel.imports, importerPath: kernel.path);
    order.add(kernel);
  }

  /// Visits each import's owning kernel, refusing unowned libraries.
  void visitImports(Iterable<String> imports, {required String importerPath}) {
    for (final key in imports) {
      if (baseKeys.contains(key)) continue;
      final _Kernel? dependency = owner[key];
      if (dependency != null) {
        visit(dependency);
      } else if (!key.startsWith('dart:')) {
        errSink.writeln(
          'kernel_link: missing module for imported library $key (imported by $importerPath)',
        );
        missingModule = true;
      }
    }
  }

  /// Visits every seed kernel, keeping only the test API for test seeds.
  void visitSeeds(
    Map<String, List<_Kernel>> kernelsByDir,
    List<String> seedModules,
  ) {
    for (final seedDir in seedModules) {
      final List<_Kernel> kernels = kernelsByDir[seedDir]!;
      final bool isPackageTest = kernels.any(
        (k) => k.defines.any((d) => d.endsWith('/lib/bootstrap/vm.dart')),
      );
      for (final kernel in kernels) {
        if (isPackageTest && !_isTestApiKernel(kernel)) continue;
        visit(kernel);
      }
    }
  }

  /// Whether [kernel] is part of `package:test`'s own API.
  bool _isTestApiKernel(_Kernel kernel) => kernel.defines.any(
    (d) =>
        d.endsWith('/lib/test.dart') ||
        d.endsWith('/lib/scaffolding.dart') ||
        d.endsWith('/lib/expect.dart') ||
        d.endsWith('/lib/bootstrap/vm.dart') ||
        d.endsWith('/lib/fake.dart'),
  );
}

/// Refuses linked kernels that define the same library twice.
bool _checkDuplicateDefines(List<_Kernel> linked, StringSink errSink) {
  final definedBy = <String, _Kernel>{};
  for (final kernel in linked) {
    for (final String key in kernel.defines) {
      final _Kernel? other = definedBy[key];
      if (other != null) {
        errSink.writeln(
          'kernel_link: $key is defined by ${other.name} and ${kernel.name}.',
        );
        return false;
      }
      definedBy[key] = kernel;
    }
  }
  return true;
}

/// Concatenates the platform and linked kernels into [output], and records
/// the emitted keys when asked.
typedef _LinkedOutput = ({
  String output,
  String? platform,
  _Kernel? entry,
  List<_Kernel> order,
  Set<String> baseKeys,
  String? writeKeysPath,
  KernelLinkCache cache,
  Map<String, Uint8List>? inputs,
  WorkerTiming? timing,
});

/// Concatenates the platform and linked kernels into [output], and records
/// the emitted keys when asked.
void _emitLinked(_LinkedOutput linked) {
  final _Kernel? entry = linked.entry;
  final String? platform = linked.platform;
  final String? writeKeysPath = linked.writeKeysPath;
  final List<_Kernel> emitted = [
    if (entry != null) entry,
    for (final kernel in linked.order)
      if (!linked.baseKeys.contains(kernel.key)) kernel,
  ];

  // Each kernel goes to the output as it is read: the whole program is
  // never held in memory, beside what the cache keeps of it.
  final RandomAccessFile out = File(linked.output)
      .openSync(mode: FileMode.writeOnly);
  try {
    if (platform != null) {
      out.writeFromSync(linked.cache.dillBytesOf(platform, linked.inputs));
    }
    for (final kernel in emitted) {
      out.writeFromSync(
        kernel.bytesIn(linked.cache.dillBytesOf(kernel.path, linked.inputs)),
      );
    }
  } finally {
    out.closeSync();
  }
  linked.timing
    ?..lap('read')
    ..fact('kernels', emitted.length);

  if (writeKeysPath != null) {
    final keysOut = StringBuffer();
    for (final k in emitted) {
      keysOut.writeln(k.key);
      for (final String def in k.defines) {
        keysOut.writeln(def);
      }
    }
    File(writeKeysPath).writeAsStringSync(keysOut.toString());
  }
  linked.timing?.lap('write');
}

/// Decodes the `inputs` map from a raw `WorkRequest` protobuf payload,
/// copying each digest out of [bytes] so the request buffer is not pinned.
Map<String, Uint8List> decodeKernelLinkWorkRequestInputs(Uint8List bytes) =>
    WorkerRequest.read(bytes).inputs;
