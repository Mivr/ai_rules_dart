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
//
// With fine-grained dependencies a summary session links again only the
// cycles whose requirements an edit breaks and reads the others from the
// store. It may then use only links it made itself, kept apart from every
// other request's: the libraries those read stay recorded with the session,
// and the list names no summary that holds one.
//
// A summarize request whose sources differ from an earlier request of the
// same target only in text that leaves every API signature alone writes what
// that request wrote ([SummaryRecords]): a summary is a function of the API
// signatures of its sources and of everything else the request reads, which
// is what the analyzer's own linked-bundle keys assume.
//
// An analyze request may also be answered from a session ([AnalysisSessions]):
// the project an earlier request of the same target laid out, with its
// analysis context left open. A session answers only a request whose
// arguments, layout manifest and set of inputs are the ones it was opened
// with and whose changed inputs (by Bazel's digests) are Dart files it
// staged; it tells the analyzer those files changed and checks only them
// again. Any other change opens a new session.
import 'dart:async';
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

/// The startup flag that turns on the analyzer's fine-grained dependencies
/// in analyze requests and in the sessions of summarize requests: a library
/// whose files did not change keeps its diagnostics, and a cycle its link,
/// while the API it uses did not change, not only while its dependencies' API
/// did not.
const String analysisFineDependenciesFlag = '--analysis-fine-dependencies';

/// The startup flag naming an absolute directory the store also keeps its
/// entries in, so a new worker (after `bazel shutdown`, or a changed worker
/// flag) starts from them; unset, the store lives in memory only.
const String analysisCacheDirFlag = '--analysis-cache-dir';

/// The startup flag bounding [analysisCacheDirFlag]'s directory, in MB.
const String analysisCacheDirMbFlag = '--analysis-cache-dir-mb';

/// The default of [analysisCacheDirMbFlag].
const int defaultAnalysisCacheDirMb = 4096;

/// The startup flag bounding how many analyzed files the open sessions of a
/// worker may hold; `0` turns sessions off.
const String analysisSessionFilesFlag = '--analysis-session-files';

/// The default of [analysisSessionFilesFlag].
const int defaultAnalysisSessionFiles = 30000;

/// The startup flag naming the fewest inputs (analyze) or staged sources
/// (summarize) a request keeps a session for.
const String analysisSessionMinFilesFlag = '--analysis-session-min-files';

/// The default of [analysisSessionMinFilesFlag]: a session holds the SDK's
/// and the dependencies' elements as well as the package's, about 40 MB
/// for a 300-file package of the 61k bench, and opening one that small
/// anew costs about 0.1 s more than answering from it.
const int defaultAnalysisSessionMinFiles = 1024;

/// What one session costs in [AnalysisSessions.maxFiles] beyond its files:
/// its fixed share of memory, as the files of 25 KB that take as much.
const int defaultSessionOverheadFiles = 1600;

/// The key suffix of a parsed unit, which depends on its file's bytes alone.
const String _unlinkedSuffix = '.unlinked2';

/// Bumped whenever what goes into a salt changes meaning.
const String _saltFormat = 'rules_dart-analysis-cache-1';

/// An LRU byte store bounded by the total length of its values, backed by a
/// [DiskTier] when one is given.
final class AnalysisByteCache {
  AnalysisByteCache({required this.maxBytes, this.disk});

  /// Where entries are also kept, across worker processes.
  final DiskTier? disk;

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
    if (value != null) {
      _entries[key] = value;
      return value;
    }
    final Uint8List? stored = disk?.get(key);
    if (stored != null) _keep(key, stored);
    return stored;
  }

  void put(String key, Uint8List value) {
    _keep(key, value);
    disk?.put(key, value);
  }

  void _keep(String key, Uint8List value) {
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

/// A directory of store entries shared by worker processes: one file per
/// entry, named by the SHA-256 of its key, holding the SHA-256 of the value
/// and the value. An entry is written to a temporary file and renamed into
/// place, so a reader sees all of it or none; one whose checksum does not
/// match is deleted and read as missing. The keys are the analyzer's, which
/// name content, and the salts of `analysis_cache.dart`, so an entry is a
/// cache and never an input.
///
/// Entries are written in the background, a few at a time, so a request
/// does not wait for the disk; one not yet written when the worker exits is
/// simply not there next time.
final class DiskTier {
  /// Opens [dir], first deleting its least recently written entries until
  /// it holds at most 80 % of [maxBytes].
  DiskTier(this.dir, {required this.maxBytes}) {
    Directory(dir).createSync(recursive: true);
    _trim();
  }

  final String dir;
  final int maxBytes;
  int _written = 0;

  static const int _maxInFlight = 16;
  final List<(String, Uint8List)> _queue = [];
  final Set<String> _queued = {};
  int _inFlight = 0;
  Completer<void>? _idle;

  String _path(String key) {
    final h = sha256.convert(utf8.encode(key)).toString();
    return p.join(dir, h.substring(0, 2), h);
  }

  Uint8List? get(String key) {
    final file = File(_path(key));
    final Uint8List bytes;
    try {
      bytes = file.readAsBytesSync();
    } on FileSystemException {
      return null;
    }
    if (bytes.length < 32) return _drop(file);
    final value = Uint8List.sublistView(bytes, 32);
    final List<int> sum = sha256.convert(value).bytes;
    for (var i = 0; i < 32; i++) {
      if (sum[i] != bytes[i]) return _drop(file);
    }
    return value;
  }

  Uint8List? _drop(File file) {
    try {
      file.deleteSync();
    } on FileSystemException {
      // Another worker removed or replaced it.
    }
    return null;
  }

  /// Queues [value] to be written under [key].
  void put(String key, Uint8List value) {
    final String path = _path(key);
    if (!_queued.add(path)) return;
    _queue.add((path, value));
    _pump();
  }

  /// Completes once every queued entry is written.
  Future<void> flush() {
    if (_queue.isEmpty && _inFlight == 0) return Future<void>.value();
    return (_idle ??= Completer<void>()).future;
  }

  void _pump() {
    while (_inFlight < _maxInFlight && _queue.isNotEmpty) {
      final (String path, Uint8List value) = _queue.removeLast();
      _inFlight++;
      unawaited(
        _write(path, value).whenComplete(() {
          _inFlight--;
          _queued.remove(path);
          _pump();
          if (_queue.isEmpty && _inFlight == 0) {
            _idle?.complete();
            _idle = null;
          }
        }),
      );
    }
  }

  Future<void> _write(String path, Uint8List value) async {
    final tmp = File('$path.$pid.tmp');
    try {
      if (File(path).existsSync()) return;
      await tmp.parent.create(recursive: true);
      await tmp.writeAsBytes([...sha256.convert(value).bytes, ...value]);
      await tmp.rename(path);
    } on FileSystemException {
      _drop(tmp);
      return;
    }
    _written += value.length + 32;
    if (_written > maxBytes ~/ 5) {
      _written = 0;
      _trim();
    }
  }

  void _trim() {
    final files = <(File, int, DateTime)>[];
    var total = 0;
    for (final FileSystemEntity e in Directory(dir).listSync(recursive: true)) {
      if (e is! File) continue;
      final FileStat stat = e.statSync();
      files.add((e, stat.size, stat.modified));
      total += stat.size;
    }
    final int keep = maxBytes * 4 ~/ 5;
    if (total <= keep) return;
    files.sort((a, b) => a.$3.compareTo(b.$3));
    for (final (File file, int size, DateTime _) in files) {
      if (total <= keep) break;
      _drop(file);
      total -= size;
    }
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
  SaltedByteStore(
    this._cache,
    String salt, {
    this.reads = CacheReads.all,
    String? requirementsSalt,
    this.requirementEntries,
  }) : _salt = salt,
       _prefix = '$salt/',
       _requirementsPrefix = requirementsSalt == null
           ? null
           : '$requirementsSalt/';

  final AnalysisByteCache _cache;

  /// Where the entries that carry requirements (see [checksRequirements])
  /// are kept instead of in the shared cache, for a session that may use
  /// only those it wrote itself.
  final Map<String, Uint8List>? requirementEntries;

  /// The request's salt (see [requestSalt]).
  String get salt => _salt;
  String _salt;
  String _prefix;

  /// Keys the entries the analyzer reads and writes from now on by [salt]:
  /// a session whose dependency summaries changed under it.
  void resalt(String salt) {
    _salt = salt;
    _prefix = '$salt/';
  }

  /// The prefix of the keys whose entries carry the fine-grained
  /// requirements the analyzer checks them against before use (see
  /// [checksRequirements]), when it is not [_prefix].
  final String? _requirementsPrefix;

  /// Told of every entry that carries requirements [get] finds or [putGet]
  /// stores.
  void Function(String key, Uint8List bytes)? sawRequirements;

  /// What [get] may return; may change during the request.
  CacheReads reads;

  /// Entries [get] found.
  int hits = 0;

  /// Entries [get] did not find, or was not allowed to return.
  int misses = 0;

  /// Entries [putGet] stored.
  int puts = 0;

  /// The contents of every file of the library whose diagnostics the
  /// request is reading or writing, when it has more than one; see
  /// [librarySalt].
  String library = '';

  String _key(String key) {
    if (key.endsWith(_unlinkedSuffix)) return key;
    final String? requirements = _requirementsPrefix;
    final String prefix = requirements != null && checksRequirements(key)
        ? requirements
        : _prefix;
    if (library.isNotEmpty &&
        (key.endsWith(_resolvedSuffix) || key.contains(_diagnosticsSuffix))) {
      return '$prefix$key/$library';
    }
    return '$prefix$key';
  }

  @override
  Uint8List? get(String key) {
    if (reads == CacheReads.unlinkedOnly && !key.endsWith(_unlinkedSuffix)) {
      misses++;
      return null;
    }
    final Map<String, Uint8List>? own = requirementEntries;
    final Uint8List? value = own != null && checksRequirements(key)
        ? own[key]
        : _cache.get(_key(key));
    if (value == null) {
      misses++;
    } else {
      hits++;
      if (checksRequirements(key)) sawRequirements?.call(key, value);
    }
    return value;
  }

  @override
  Uint8List putGet(String key, Uint8List bytes) {
    puts++;
    if (checksRequirements(key)) sawRequirements?.call(key, bytes);
    final Map<String, Uint8List>? own = requirementEntries;
    if (own != null && checksRequirements(key)) {
      own[key] = bytes;
    } else {
      _cache.put(_key(key), bytes);
    }
    return bytes;
  }

  @override
  void release(Iterable<String> keys) {}
}

const String _resolvedSuffix = '.resolved';

/// Ends the key of a library's diagnostics found with fine-grained
/// dependencies, and is in that of their digest.
const String _diagnosticsSuffix = '.resolved2';

/// The key the bundle libraries' manifests are kept under, so that a new
/// context gives the declarations that did not change their old IDs.
const String bundleManifestsKey = 'rules_dart.bundle_manifests.2';

/// The key of the manifests that replaced some of [bundleManifestsKey]'s
/// since, after dependency summaries changed under a session.
const String bundleManifestChangesKey = 'rules_dart.bundle_manifests.2.changes';

/// Whether the analyzer with fine-grained dependencies uses the entry of
/// [key] only once the requirements it carries are met by the manifests of
/// the libraries it was resolved against (the bundle libraries' among
/// them): a linked library cycle, a library's diagnostics, the digest of
/// either, and [bundleManifestsKey] and [bundleManifestChangesKey], whose
/// entries only give IDs back.
///
/// A file's resolved unit (`.resolved`), which such an analyzer still reads
/// when a library's diagnostics do not meet their requirements, is keyed by
/// API signatures that do not cover summaries, so it is not one.
bool checksRequirements(String key) =>
    key.endsWith('.linked') ||
    key.endsWith('.resolved2') ||
    key.endsWith('.digest') ||
    key == bundleManifestsKey ||
    key == bundleManifestChangesKey;

/// The salt of the diagnostics of a library of [files], each a path and a
/// content hash: empty for a library of one file. Those it includes with a
/// `part` that are no parts of it are among them.
///
/// The analyzer keys the diagnostics of each file of a library by that
/// file's content and the API signatures it depends on, not by the content
/// of the library's other files, though they are found by analyzing the
/// library as a whole: an unused private declaration of the library file is
/// used, or not, in the body of one of its parts. Within one analysis that
/// holds, as it reads a file's diagnostics again only after analyzing the
/// file that changed; a store kept across requests could return the
/// diagnostics of a library file found with an earlier version of its part.
/// Nor does any key tell what an included file that is no part of the
/// library is, a library or another's part, which the diagnostics name.
String librarySalt(Iterable<(String, String)> files) {
  final List<String> lines = [
    for (final (String path, String hash) in files) '$path\t$hash',
  ];
  if (lines.length < 2) return '';
  lines.sort();
  return sha256.convert(utf8.encode(lines.join('\n'))).toString();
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

/// One open session: a laid-out project and its analysis context.
abstract interface class AnalysisSession {
  /// The files it analyzes, which [AnalysisSessions.maxFiles] bounds.
  int get files;

  /// Closes the context and removes the laid-out project.
  Future<void> dispose();
}

/// The open sessions of a worker, one per project path, least recently used
/// closed first once their files exceed [maxFiles].
final class AnalysisSessions {
  AnalysisSessions({
    required this.maxFiles,
    this.minFiles = defaultAnalysisSessionMinFiles,
    this.overheadFiles = defaultSessionOverheadFiles,
  });

  /// The bound on the summed [AnalysisSession.files], each with
  /// [overheadFiles] more.
  final int maxFiles;

  /// The fewest files a request keeps a session for (see
  /// [analysisSessionMinFilesFlag]).
  final int minFiles;

  /// What a session costs beyond its files (see
  /// [defaultSessionOverheadFiles]).
  final int overheadFiles;

  // A LinkedHashMap: insertion order is use order.
  final Map<String, AnalysisSession> _byProject = <String, AnalysisSession>{};

  /// The directory a session of request project [project] lays it out in.
  ///
  /// The same for the next worker: the analyzer's keys for fine-grained
  /// dependencies name file paths, so a project laid out at a new path
  /// would find none of an earlier worker's entries. A project takes the
  /// first slot of its own whose lock file this worker can lock; the lock
  /// goes with the process, so two live workers never share one, and a
  /// dead worker's slot is taken again, not left behind.
  String projectDir(String project) => _dirs[project] ??= () {
    final String base = p.join(
      // Worker state, not action output: no output names this directory,
      // and printed paths are mapped back to the request's project.
      // ignore: no_wall_clock_in_actions
      Directory.systemTemp.path,
      'rules_dart_analyze',
      sha256
          .convert(utf8.encode('${Directory.current.path}\u0000$project'))
          .toString()
          .substring(0, 16),
    );
    for (var slot = 0; ; slot++) {
      // Registries of one process (tests make several) share its locks.
      final dir = Directory('$base.$slot${_instance == 0 ? '' : '.$_instance'}')
        ..createSync(recursive: true);
      final RandomAccessFile lock = File(p.join(dir.path, '.lock'))
          .openSync(mode: FileMode.append);
      try {
        lock.lockSync();
      } on FileSystemException {
        lock.closeSync();
        continue;
      }
      _locks.add(lock);
      for (final FileSystemEntity e in dir.listSync()) {
        if (p.basename(e.path) != '.lock') e.deleteSync(recursive: true);
      }
      return p.join(dir.resolveSymbolicLinksSync(), p.basename(project));
    }
  }();

  final Map<String, String> _dirs = {};
  final List<RandomAccessFile> _locks = [];

  // Tells apart the registries of one process (tests make several).
  static int _instances = 0;
  final int _instance = _instances++;

  /// The number of open sessions.
  int get length => _byProject.length;

  /// Removes and returns the session of [project]: the caller owns it until
  /// it [put]s it back or disposes it.
  AnalysisSession? take(String project) => _byProject.remove(project);

  /// Keeps [session] for [project], closing the least recently used ones
  /// while the files exceed [maxFiles]. A session larger than [maxFiles] on
  /// its own is closed at once.
  Future<void> put(String project, AnalysisSession session) async {
    final AnalysisSession? old = _byProject.remove(project);
    if (old != null && !identical(old, session)) await old.dispose();
    _byProject[project] = session;
    var files = 0;
    for (final AnalysisSession s in _byProject.values) {
      files += s.files + overheadFiles;
    }
    while (files > maxFiles && _byProject.isNotEmpty) {
      final String oldest = _byProject.keys.first;
      final AnalysisSession s = _byProject.remove(oldest)!;
      files -= s.files + overheadFiles;
      await s.dispose();
    }
  }

  /// Closes every session, removes the projects they laid out, and gives
  /// up their slots.
  Future<void> close() async {
    for (final AnalysisSession s in _byProject.values) {
      await s.dispose();
    }
    _byProject.clear();
    for (final String dir in _dirs.values) {
      final laid = Directory(dir);
      if (laid.existsSync()) laid.deleteSync(recursive: true);
    }
    _dirs.clear();
    for (final RandomAccessFile lock in _locks) {
      lock.closeSync();
    }
    _locks.clear();
  }
}

/// What one summarize request wrote, and the input digest and analyzer API
/// signature of each of its sources, by normalized input path.
final class SummaryRecord {
  SummaryRecord({
    required this.sources,
    required this.out,
    required this.digest,
    required this.unused,
  });

  /// Updated as later requests with equal API signatures are answered.
  final Map<String, ({Uint8List digest, Uint8List api})> sources;
  final Uint8List out;
  final String? digest;
  final String? unused;

  int get bytes =>
      out.length +
      (digest?.length ?? 0) +
      (unused?.length ?? 0) +
      sources.length * 128;
}

/// The latest [SummaryRecord] of each summarize request identity (its
/// arguments, working directory and the digests of its inputs other than its
/// sources), least recently used dropped first beyond [maxBytes].
final class SummaryRecords {
  SummaryRecords({required this.maxBytes});

  final int maxBytes;
  final Map<String, SummaryRecord> _records = <String, SummaryRecord>{};
  int _bytes = 0;

  int get length => _records.length;

  SummaryRecord? get(String key) {
    final SummaryRecord? r = _records.remove(key);
    if (r != null) _records[key] = r;
    return r;
  }

  void put(String key, SummaryRecord record) {
    final SummaryRecord? old = _records.remove(key);
    if (old != null) _bytes -= old.bytes;
    if (record.bytes > maxBytes) return;
    _records[key] = record;
    _bytes += record.bytes;
    while (_bytes > maxBytes && _records.isNotEmpty) {
      _bytes -= _records.remove(_records.keys.first)!.bytes;
    }
  }

  void clear() {
    _records.clear();
    _bytes = 0;
  }
}

/// What a worker keeps between requests, and how it checks itself.
final class AnalysisCache {
  AnalysisCache({
    required int maxBytes,
    this.verify = false,
    this.fineDependencies = false,
    int sessionFiles = defaultAnalysisSessionFiles,
    int sessionMinFiles = defaultAnalysisSessionMinFiles,
    DiskTier? disk,
  }) : store = AnalysisByteCache(maxBytes: maxBytes, disk: disk),
       summaryRecords = SummaryRecords(maxBytes: maxBytes ~/ 4),
       sessions = sessionFiles > 0
           ? AnalysisSessions(maxFiles: sessionFiles, minFiles: sessionMinFiles)
           : null;

  /// What summarize requests wrote, for one whose API did not change.
  final SummaryRecords summaryRecords;

  /// The open analyze sessions, or null when they are off.
  final AnalysisSessions? sessions;

  /// The analyzer's entries.
  final AnalysisByteCache store;

  /// The unused-inputs lists of summary requests that linked from source.
  final SummarizeMemo summarizeMemo = SummarizeMemo();

  /// Whether every cached request is checked against an uncached run.
  final bool verify;

  /// Whether analyze requests track fine-grained dependencies (see
  /// [analysisFineDependenciesFlag]).
  final bool fineDependencies;

  /// Drops everything kept.
  Future<void> clear() async {
    store.clear();
    summarizeMemo.clear();
    summaryRecords.clear();
    await sessions?.close();
  }
}

/// The settings a worker's startup flags give the cache, with those flags
/// removed from [args]: `null` when the store is off.
AnalysisCache? takeAnalysisCacheFlags(List<String> args) {
  int mb = defaultAnalysisCacheMb;
  int sessionFiles = defaultAnalysisSessionFiles;
  int sessionMinFiles = defaultAnalysisSessionMinFiles;
  int dirMb = defaultAnalysisCacheDirMb;
  String? dir;
  var verify = false;
  var fineDependencies = false;
  final rest = <String>[];
  for (final arg in args) {
    if (arg == verifyAnalysisCacheFlag) {
      verify = true;
    } else if (arg == analysisFineDependenciesFlag) {
      fineDependencies = true;
    } else if (arg.startsWith('$analysisCacheMbFlag=')) {
      final int? value = int.tryParse(
        arg.substring(analysisCacheMbFlag.length + 1),
      );
      if (value == null || value < 0) {
        throw FormatException('bad $arg: expected a non-negative integer');
      }
      mb = value;
    } else if (arg.startsWith('$analysisSessionFilesFlag=')) {
      final int? value = int.tryParse(
        arg.substring(analysisSessionFilesFlag.length + 1),
      );
      if (value == null || value < 0) {
        throw FormatException('bad $arg: expected a non-negative integer');
      }
      sessionFiles = value;
    } else if (arg.startsWith('$analysisSessionMinFilesFlag=')) {
      final int? value = int.tryParse(
        arg.substring(analysisSessionMinFilesFlag.length + 1),
      );
      if (value == null || value < 0) {
        throw FormatException('bad $arg: expected a non-negative integer');
      }
      sessionMinFiles = value;
    } else if (arg.startsWith('$analysisCacheDirFlag=')) {
      dir = arg.substring(analysisCacheDirFlag.length + 1);
      if (!p.isAbsolute(dir)) {
        throw FormatException('bad $arg: expected an absolute directory');
      }
    } else if (arg.startsWith('$analysisCacheDirMbFlag=')) {
      final int? value = int.tryParse(
        arg.substring(analysisCacheDirMbFlag.length + 1),
      );
      if (value == null || value <= 0) {
        throw FormatException('bad $arg: expected a positive integer');
      }
      dirMb = value;
    } else {
      rest.add(arg);
    }
  }
  args
    ..clear()
    ..addAll(rest);
  if (mb == 0) return null;
  return AnalysisCache(
    maxBytes: mb * 1024 * 1024,
    verify: verify,
    fineDependencies: fineDependencies,
    sessionFiles: sessionFiles,
    sessionMinFiles: sessionMinFiles,
    disk: dir == null ? null : DiskTier(dir, maxBytes: dirMb * 1024 * 1024),
  );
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
  bool summaryDigests = true,
}) {
  final lines = <String>[
    _saltFormat,
    'sdk\t${p.normalize(p.absolute(sdkPath))}',
    'sdk-summary\t${inputDigest(sdkSummaryPath, inputDigests)}',
    for (final String s in ([
      for (final String path in summaryPaths) p.normalize(p.absolute(path)),
    ]..sort()))
      if (summaryDigests)
        'summary\t$s\t${inputDigest(s, inputDigests)}'
      else
        'summary\t$s',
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
