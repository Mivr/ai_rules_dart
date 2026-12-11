// What the `analyzer_summary` worker keeps between requests: the analyzer's
// own byte store (parsed units, linked library cycles, each file's
// diagnostics), so a request re-reads only what changed since an earlier one.
//
// The analyzer keys an entry by the content of the source files it was made
// from, and by nothing it read from a summary: a library that comes from a
// `--summary` file is not a source file and adds nothing to any key. So each
// request reads and writes its entries under a salt, the digest of everything
// it resolves against that is not one of its own sources (the summaries, the
// SDK summary, the package config): two requests share an entry only when the
// analyzer's own key and those inputs both agree. A parsed unit
// (`.unlinked2`) depends on its file's bytes alone, so it is shared across
// salts.
//
// A summary request also writes which `--summary` files it did not read
// (`unused_inputs_list`). The analyzer loads the libraries of a cached linked
// bundle lazily, so a request that links from the store would see fewer of
// them loaded than one that links from source, and list a summary as unused
// that the linking did read. A summary request therefore reads linked bundles
// from the store only when an earlier request with the same salt and the same
// API signature of every source linked from source and recorded its list
// ([SummarizeMemo]); otherwise it links from source and records it.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:analyzer/src/dart/analysis/byte_store.dart' show ByteStore;
import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;

/// The default budget of the store, per worker process.
const int defaultAnalysisCacheMb = 1024;

/// The startup flag setting the budget in MB; `0` turns the store off.
const String analysisCacheMbFlag = '--analysis-cache-mb';

/// The startup flag that checks every cached request against one run without
/// the store, and fails the request when the two differ.
const String verifyAnalysisCacheFlag = '--verify-analysis-cache';

/// The key suffix of a parsed unit, which depends on its file's bytes alone.
const String _unlinkedSuffix = '.unlinked2';

/// Bumped whenever what goes into a salt changes meaning.
const String _saltFormat = 'rules_dart-analysis-cache-1';

/// An LRU byte store bounded by the total length of its values.
final class AnalysisByteCache {
  AnalysisByteCache({required this.maxBytes});

  /// The budget: least recently used entries go first once it is exceeded.
  final int maxBytes;

  // A LinkedHashMap: insertion order is use order.
  final Map<String, Uint8List> _entries = <String, Uint8List>{};
  int _bytes = 0;

  /// The summed length of the stored values.
  int get bytes => _bytes;

  /// The number of stored entries.
  int get length => _entries.length;

  Uint8List? get(String key) {
    final Uint8List? value = _entries.remove(key);
    if (value != null) _entries[key] = value;
    return value;
  }

  void put(String key, Uint8List value) {
    final Uint8List? old = _entries.remove(key);
    if (old != null) _bytes -= old.length;
    if (value.length > maxBytes) return;
    _entries[key] = value;
    _bytes += value.length;
    while (_bytes > maxBytes && _entries.isNotEmpty) {
      final String oldest = _entries.keys.first;
      _bytes -= _entries.remove(oldest)!.length;
    }
  }

  /// Drops every entry.
  void clear() {
    _entries.clear();
    _bytes = 0;
  }
}

/// How a request may read the store.
enum CacheReads {
  /// Every entry the request asks for.
  all,

  /// Parsed units only: linking and resolution start from source. The
  /// request still writes what it computes.
  unlinkedOnly,
}

/// One request's view of an [AnalysisByteCache]: its keys under its salt.
final class SaltedByteStore implements ByteStore {
  SaltedByteStore(this._cache, this.salt, {this.reads = CacheReads.all})
    : _prefix = '$salt/';

  final AnalysisByteCache _cache;

  /// The request's salt (see [requestSalt]).
  final String salt;
  final String _prefix;

  /// What [get] may return; may change during the request.
  CacheReads reads;

  /// Entries [get] found.
  int hits = 0;

  /// Entries [get] did not find, or was not allowed to return.
  int misses = 0;

  /// Entries [putGet] stored.
  int puts = 0;

  String _key(String key) =>
      key.endsWith(_unlinkedSuffix) ? key : '$_prefix$key';

  @override
  Uint8List? get(String key) {
    if (reads == CacheReads.unlinkedOnly && !key.endsWith(_unlinkedSuffix)) {
      misses++;
      return null;
    }
    final Uint8List? value = _cache.get(_key(key));
    if (value == null) {
      misses++;
    } else {
      hits++;
    }
    return value;
  }

  @override
  Uint8List putGet(String key, Uint8List bytes) {
    puts++;
    _cache.put(_key(key), bytes);
    return bytes;
  }

  @override
  void release(Iterable<String> keys) {}
}

/// The unused-inputs lists of summary requests that linked from source, by
/// [summarizeMemoKey]. Bounded by entry count; each list is small.
final class SummarizeMemo {
  SummarizeMemo({this.maxEntries = 4096});

  final int maxEntries;
  final Map<String, String> _lists = <String, String>{};

  String? get(String key) {
    final String? value = _lists.remove(key);
    if (value != null) _lists[key] = value;
    return value;
  }

  void put(String key, String unused) {
    _lists.remove(key);
    _lists[key] = unused;
    while (_lists.length > maxEntries) {
      _lists.remove(_lists.keys.first);
    }
  }

  void clear() => _lists.clear();
}

/// What a worker keeps between requests, and how it checks itself.
final class AnalysisCache {
  AnalysisCache({required int maxBytes, this.verify = false})
    : store = AnalysisByteCache(maxBytes: maxBytes);

  /// The analyzer's entries.
  final AnalysisByteCache store;

  /// The unused-inputs lists of summary requests that linked from source.
  final SummarizeMemo summarizeMemo = SummarizeMemo();

  /// Whether every cached request is checked against an uncached run.
  final bool verify;

  /// Drops everything kept.
  void clear() {
    store.clear();
    summarizeMemo.clear();
  }
}

/// The settings a worker's startup flags give the cache, with those flags
/// removed from [args]: `null` when the store is off.
AnalysisCache? takeAnalysisCacheFlags(List<String> args) {
  int mb = defaultAnalysisCacheMb;
  var verify = false;
  final rest = <String>[];
  for (final arg in args) {
    if (arg == verifyAnalysisCacheFlag) {
      verify = true;
    } else if (arg.startsWith('$analysisCacheMbFlag=')) {
      final int? value = int.tryParse(
        arg.substring(analysisCacheMbFlag.length + 1),
      );
      if (value == null || value < 0) {
        throw FormatException('bad $arg: expected a non-negative integer');
      }
      mb = value;
    } else {
      rest.add(arg);
    }
  }
  args
    ..clear()
    ..addAll(rest);
  if (mb == 0) return null;
  return AnalysisCache(maxBytes: mb * 1024 * 1024, verify: verify);
}

/// The digest of the file at [path]: the one Bazel gave in the request's
/// inputs when there is one, else the SHA-256 of its bytes. A file that does
/// not exist has the digest `missing`.
String inputDigest(String path, Map<String, Uint8List> inputDigests) {
  final String norm = p.normalize(p.absolute(path));
  final Uint8List? given = inputDigests[norm];
  if (given != null && given.isNotEmpty) return 'bazel:${_hex(given)}';
  final file = File(norm);
  if (!file.existsSync()) return 'missing';
  return 'sha256:${sha256.convert(file.readAsBytesSync())}';
}

/// The salt of one request: the digest of everything it resolves against
/// that the analyzer's keys do not cover.
///
/// [summaryPaths] are the `--summary` files, [sdkSummaryPath] the SDK
/// summary, [packageConfigPath] the package config the request reads,
/// [sdkPath] the SDK directory. [inputDigests] maps normalized absolute
/// paths to the digests of the request's inputs.
String requestSalt({
  required String sdkPath,
  required String sdkSummaryPath,
  required List<String> summaryPaths,
  required String packageConfigPath,
  required Map<String, Uint8List> inputDigests,
}) {
  final lines = <String>[
    _saltFormat,
    'sdk\t${p.normalize(p.absolute(sdkPath))}',
    'sdk-summary\t${inputDigest(sdkSummaryPath, inputDigests)}',
    for (final String s in ([
      for (final String path in summaryPaths) p.normalize(p.absolute(path)),
    ]..sort()))
      'summary\t$s\t${inputDigest(s, inputDigests)}',
  ];
  final config = File(packageConfigPath);
  lines.add(
    'packages\t${config.existsSync() ? sha256.convert(config.readAsBytesSync()) : 'missing'}',
  );
  return sha256.convert(utf8.encode(lines.join('\n'))).toString();
}

/// The key of a summary request's unused-inputs list: its salt, the API
/// signature of every source it links (its own and any dependency staged as
/// source), the libraries it writes and the summaries it lists.
String summarizeMemoKey({
  required String salt,
  required Map<String, Uint8List> apiSignatures,
  required List<String> libraryUris,
  required List<String> summaryArgs,
}) {
  final lines = <String>[
    salt,
    for (final String path in apiSignatures.keys.toList()..sort())
      'api\t$path\t${_hex(apiSignatures[path]!)}',
    for (final String uri in libraryUris) 'lib\t$uri',
    for (final String arg in summaryArgs) 'arg\t$arg',
  ];
  return sha256.convert(utf8.encode(lines.join('\n'))).toString();
}

String _hex(Uint8List bytes) {
  final buffer = StringBuffer();
  for (final b in bytes) {
    buffer.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}
