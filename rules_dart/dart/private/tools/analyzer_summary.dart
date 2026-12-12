// Build-action runner for the analyzer-summary mode of the `dart_analyze`
// aspect, which `//dart:analyzer_summaries` selects (on by default).
//
// `summarize` writes one package's summary: `package:analyzer`'s bundle of the
// libraries its own sources declare, linked against the summaries of its
// dependencies. `analyze` checks a staged project's own files against those
// summaries, instead of against every dependency's source, and prints each
// diagnostic in `dart analyze`'s format. Both run the pinned `package:analyzer`
// rather than the SDK's copy, so the lint rules come from the vendored linter
// under //third_party/dart_linter, which is the SDK's own set.
//
// Supports both one-shot execution (with `@flagfile` expansion) and Bazel's
// `--persistent_worker` binary protobuf protocol over stdin/stdout.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:analyzer/dart/analysis/analysis_context.dart';
import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/analysis_options.dart';
import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/sdk/build_sdk_summary.dart';
import 'package:analyzer/diagnostic/diagnostic.dart';
import 'package:analyzer/error/error.dart';
import 'package:analyzer/file_system/file_system.dart' as fs;
import 'package:analyzer/file_system/physical_file_system.dart';
import 'package:analyzer/source/error_processor.dart';
import 'package:analyzer/source/line_info.dart';
import 'package:analyzer/source/source.dart';
// ignore: implementation_imports
import 'package:analyzer/src/analysis_options/analysis_options_parser.dart';
// ignore: implementation_imports
import 'package:analyzer/src/context/source.dart' show SourceFactoryImpl;
// ignore: implementation_imports
import 'package:analyzer/src/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/src/dart/analysis/byte_store.dart' show ByteStore;
// ignore: implementation_imports
import 'package:analyzer/src/dart/analysis/driver.dart';
// ignore: implementation_imports
import 'package:analyzer/src/dart/analysis/driver_based_analysis_context.dart';
import 'package:analyzer/src/dart/analysis/file_content_cache.dart';
import 'package:analyzer/src/dart/analysis/file_state.dart'
    show FileKind, FileState, LibraryFileKind, PartIncludeWithFile;
import 'package:analyzer/src/dart/analysis/library_context.dart'
    show LibraryContext;
import 'package:analyzer/src/dart/analysis/session.dart'
    show AnalysisSessionImpl;
import 'package:analyzer/src/dart/analysis/unlinked_api_signature.dart'
    show computeUnlinkedApiSignature;
import 'package:analyzer/src/dart/ast/ast.dart' show CompilationUnitImpl;
import 'package:analyzer/src/dart/element/class_hierarchy.dart';
import 'package:analyzer/src/dart/element/element.dart'
    show InterfaceElementImpl, LibraryElementImpl;
import 'package:analyzer/src/dart/element/type.dart' show InterfaceTypeImpl;
import 'package:analyzer/src/fine/library_manifest.dart'
    show LibraryManifestHandle;
// ignore: implementation_imports
import 'package:analyzer/src/generated/source.dart'
    show SourceFactory, UriResolver;
import 'package:analyzer/src/summary/api_signature.dart' show ApiSignature;
// ignore: implementation_imports
import 'package:analyzer/src/summary/package_bundle_reader.dart'
    show InSummaryUriResolver;
import 'package:analyzer/src/summary2/bundle_reader.dart' show BundleReader;
import 'package:analyzer/src/summary2/bundle_writer.dart' show BundleWriter;
import 'package:analyzer/src/summary2/linked_element_factory.dart'
    show LinkedElementFactory;
// ignore: implementation_imports
import 'package:analyzer/src/summary2/package_bundle_format.dart'
    show PackageBundleReader;
import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart' show Version;

import 'package:rules_dart_guard/directive_guard.dart';
import 'package:rules_dart_worker/worker_protocol.dart';
import 'package:rules_dart_worker/worker_tool_fs.dart';

import 'analysis_baseline.dart';
import 'analysis_cache.dart';
import 'analysis_model.dart';
import 'analyzer_summary_lints.dart';
import 'bundle_manifests.dart';
import 'lib/worker_timing.dart';
import 'library_requirements.dart';
import 'project_layout.dart';

const _optionsBasename = 'analysis_options.yaml';
const _packageConfig = '.dart_tool/package_config.json';

/// `EX_USAGE`: a bad command line.
const _usage = 64;

/// A check that found problems, or a file that could not be analyzed.
const _failed = 1;

bool _lintRulesRegistered = false;

/// Number of [AnalysisContextCollection] instances disposed across
/// `summarize` and `analyze` requests in this process.
int disposedContextCollectionsCount = 0;

/// Optional hook invoked after each [AnalysisContextCollection] is disposed
/// (used by tests to verify driver / context release).
void Function(AnalysisContextCollection)? onContextCollectionDisposed;

/// Disposes [collection], counting and announcing the release.
///
/// Tear-down failures are swallowed: the request already has its result, so a
/// failure to release the collection must not fail the request. Only
/// [Exception]s are ignored; programming errors still propagate.
Future<void> disposeContextCollection(
  AnalysisContextCollection collection,
) async {
  try {
    await collection.dispose();
  } on Exception {
    // Swallow tear-down exceptions from any older analyzer internals after
    // scheduling driver disposal.
  } finally {
    disposedContextCollectionsCount++;
    onContextCollectionDisposed?.call(collection);
  }
}

/// Registers the vendored lint rules once per process.
void _ensureLintRulesRegistered() {
  if (!_lintRulesRegistered) {
    registerAllLintRules();
    _lintRulesRegistered = true;
  }
}

Future<void> main(List<String> rawArgs) async {
  final List<String> args = expandParamFiles(
    rawArgs,
    skipEmptyLines: true,
    keepMissingArg: true,
  );
  if (args.contains('--persistent_worker')) {
    await _runPersistentWorker(args);
    exit(0);
  }
  final int code = await runSingleRequest(
    args,
    outSink: stdout,
    errSink: stderr,
    resourceProvider: PhysicalResourceProvider.INSTANCE,
  );
  exit(code);
}

/// Runs the Bazel persistent worker loop reading `WorkRequest` protobuf frames
/// from stdin and writing `WorkResponse` frames to stdout.
///
/// [startupArgs] are the worker's own command line: `--persistent_worker`,
/// then any `--worker_extra_flag`s, which are [workerTimingFlag],
/// [analysisCacheMbFlag], [analysisSessionFilesFlag] and
/// [verifyAnalysisCacheFlag]. Any other startup flag fails every request,
/// naming it: a flag that is ignored would measure or check nothing.
Future<void> _runPersistentWorker(List<String> startupArgs) async {
  _ensureLintRulesRegistered();
  final flags = [...startupArgs]..remove('--persistent_worker');
  final bool timing = takeWorkerTiming(flags);
  AnalysisCache? analysisCache;
  String? startupError;
  try {
    analysisCache = takeAnalysisCacheFlags(flags);
  } on FormatException catch (e) {
    startupError = 'analyzer_summary: ${e.message}';
  }
  if (startupError == null && flags.isNotEmpty) {
    startupError =
        'analyzer_summary: unknown worker startup flags: ${flags.join(' ')}';
  }
  final disableCache = Platform.environment['ANALYZER_SUMMARY_NO_CACHE'] == '1';
  final int? envTotalMb = int.tryParse(
    Platform.environment['ANALYZER_SUMMARY_CACHE_MB'] ?? '',
  );
  final int? envInstances = int.tryParse(
    Platform.environment['ANALYZER_SUMMARY_WORKER_INSTANCES'] ?? '',
  );
  final summaryCache = SummaryByteCache(
    totalBudgetBytes: envTotalMb != null && envTotalMb > 0
        ? envTotalMb * 1024 * 1024
        : SummaryByteCache.defaultTotalBudgetBytes,
    workerInstances: envInstances != null && envInstances > 0
        ? envInstances
        : SummaryByteCache.defaultWorkerInstances,
  );

  await for (final bytes in WorkerFrames(stdin)) {
    final request = WorkerRequest.read(bytes);
    if (request.cancel) {
      continue;
    }
    final output = StringBuffer();
    int exitCode = _failed;
    if (startupError != null) {
      stdout.add(
        WorkerResponse(
          exitCode: _usage,
          output: '$startupError\n',
          requestId: request.requestId,
        ).write(),
      );
      await stdout.flush();
      continue;
    }
    final WorkerTiming? requestTiming = timing
        ? WorkerTiming('analyzer_summary')
        : null;
    try {
      final List<String> expandedArgs = expandParamFiles(
        request.arguments,
        skipEmptyLines: true,
        keepMissingArg: true,
      );
      final fs.ResourceProvider provider;
      if (disableCache) {
        provider = PhysicalResourceProvider.INSTANCE;
      } else {
        summaryCache.beginRequest(request.inputs);
        provider = SummaryCachingResourceProvider(
          PhysicalResourceProvider.INSTANCE,
          summaryCache,
        );
      }
      final String cwd = p.current;
      final inputDigests = <String, Uint8List>{
        for (final MapEntry<String, Uint8List> e in request.inputs.entries)
          absoluteInputPath(e.key, cwd): e.value,
      };
      exitCode = await runCachedRequest(
        expandedArgs,
        outSink: output,
        errSink: output,
        resourceProvider: provider,
        requestInputPaths: inputDigests.keys.toSet(),
        analysisCache: disableCache ? null : analysisCache,
        inputDigests: inputDigests,
        timing: requestTiming,
      );
    } on Object catch (e, st) {
      output
        ..writeln('analyzer_summary: unhandled exception: $e')
        ..writeln(st);
      exitCode = _failed;
    }
    if (requestTiming != null) {
      if (analysisCache != null) {
        requestTiming
          ..fact('storeMb', analysisCache.store.bytes ~/ (1024 * 1024))
          ..fact('storeEntries', analysisCache.store.length);
      }
      stderr.writeln(requestTiming.line());
    }
    stdout.add(
      WorkerResponse(
        exitCode: exitCode,
        output: output.toString(),
        requestId: request.requestId,
      ).write(),
    );
    await stdout.flush();
  }
  await analysisCache?.store.disk?.flush();
  await analysisCache?.clear();
}

/// The flags naming files a request writes, compared by
/// [verifyAnalysisCacheFlag].
const _outputFlags = ['stamp', 'out', 'digest-out', 'unused-inputs-out'];

/// Runs one request with [analysisCache]. With the cache's `verify` on, runs
/// it a second time without the cache and fails it, naming what differs,
/// unless both runs exit the same, print the same and write the same bytes.
Future<int> runCachedRequest(
  List<String> args, {
  required StringSink outSink,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  Set<String>? requestInputPaths,
  AnalysisCache? analysisCache,
  Map<String, Uint8List> inputDigests = const {},
  WorkerTiming? timing,
}) async {
  if (analysisCache == null || !analysisCache.verify) {
    return await runSingleRequest(
      args,
      outSink: outSink,
      errSink: errSink,
      resourceProvider: resourceProvider,
      requestInputPaths: requestInputPaths,
      analysisCache: analysisCache,
      inputDigests: inputDigests,
      timing: timing,
    );
  }
  final List<String> outputs = _requestOutputs(args);
  Map<String, Uint8List?> written() => {
    for (final String path in outputs)
      path: File(path).existsSync() ? File(path).readAsBytesSync() : null,
  };
  void clear() {
    for (final path in outputs) {
      if (File(path).existsSync()) File(path).deleteSync();
    }
  }

  clear();
  final cachedText = StringBuffer();
  final int cachedCode = await runSingleRequest(
    args,
    outSink: cachedText,
    errSink: cachedText,
    resourceProvider: resourceProvider,
    requestInputPaths: requestInputPaths,
    analysisCache: analysisCache,
    inputDigests: inputDigests,
    timing: timing,
  );
  final Map<String, Uint8List?> cachedFiles = written();
  clear();
  final freshText = StringBuffer();
  final int freshCode = await runSingleRequest(
    args,
    outSink: freshText,
    errSink: freshText,
    resourceProvider: resourceProvider,
    requestInputPaths: requestInputPaths,
  );
  timing?.lap('verify');
  final Map<String, Uint8List?> freshFiles = written();
  final String? unused = _unusedInputsOut(args);
  final differences = <String>[
    if (cachedCode != freshCode) 'exit code $cachedCode, uncached $freshCode',
    if (cachedText.toString() != freshText.toString()) 'printed output',
    for (final String path in outputs)
      if (path == unused
          ? !_listsNoMoreUnused(cachedFiles[path], freshFiles[path])
          : !_sameBytes(cachedFiles[path], freshFiles[path]))
        path,
  ];
  outSink.write(freshText);
  if (differences.isEmpty) {
    timing?.fact('verify', 'same');
    return freshCode;
  }
  timing?.fact('verify', 'differs');
  errSink
    ..writeln(
      'analyzer_summary: $verifyAnalysisCacheFlag: the cached run differs '
      'from the uncached one in: ${differences.join(', ')}',
    )
    ..writeln('--- cached run printed:')
    ..write(cachedText);
  return _failed;
}

/// The `--unused-inputs-out` [args] name, if any.
String? _unusedInputsOut(List<String> args) {
  final int at = args.indexOf('--unused-inputs-out');
  return at >= 0 && at + 1 < args.length ? args[at + 1] : null;
}

/// Whether the unused-inputs list [cached] names none that [fresh] does
/// not: a summary session may list as used an input a link from nothing
/// would not, which only makes Bazel run the action more often.
bool _listsNoMoreUnused(Uint8List? cached, Uint8List? fresh) {
  if (cached == null || fresh == null) return cached == fresh;
  Set<String> lines(Uint8List bytes) =>
      utf8.decode(bytes).split('\n').where((l) => l.isNotEmpty).toSet();
  return lines(fresh).containsAll(lines(cached));
}

/// The files [args] name as outputs.
List<String> _requestOutputs(List<String> args) => [
  for (var i = 0; i + 1 < args.length; i++)
    if (args[i].startsWith('--') && _outputFlags.contains(args[i].substring(2)))
      args[i + 1],
];

bool _sameStrings(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _sameBytes(Uint8List? a, Uint8List? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Executes a single `sdk`, `summarize`, or `analyze` invocation.
Future<int> runSingleRequest(
  List<String> args, {
  required StringSink outSink,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  Set<String>? requestInputPaths,
  AnalysisCache? analysisCache,
  Map<String, Uint8List> inputDigests = const {},
  WorkerTiming? timing,
}) async {
  _ensureLintRulesRegistered();
  _requestCwd = null;
  if (args.isEmpty) {
    return _usageError(errSink, 'a mode is required: `summarize` or `analyze`');
  }
  if (analysisCache?.sessions case final AnalysisSessions sessions
      when args.first == 'analyze') {
    final int? code = await _analyzeInSession(
      args,
      sessions: sessions,
      outSink: outSink,
      errSink: errSink,
      resourceProvider: resourceProvider,
      cache: (cache: analysisCache, inputDigests: inputDigests, timing: timing),
    );
    if (code != null) return code;
  }
  // An `analyze` request may name its project by a layout manifest: the
  // project is built here, before anything reads it, and removed afterwards.
  final ({List<String> args, String? project}) laidOut;
  try {
    laidOut = applyLayoutArgs(args);
  } on FormatException catch (e) {
    return _usageError(errSink, e.message);
  } on LayoutException catch (e) {
    errSink.writeln(e.message);
    return _failed;
  }
  try {
    timing?.lap('layout');
    return await _runMode(
      laidOut.args,
      outSink: outSink,
      errSink: errSink,
      resourceProvider: resourceProvider,
      requestInputPaths: requestInputPaths,
      cache: (cache: analysisCache, inputDigests: inputDigests, timing: timing),
    );
  } finally {
    if (laidOut.project case final String project) removeLayout(project);
  }
}

/// What a request keeps and measures across requests.
typedef _RequestCache = ({
  AnalysisCache? cache,
  Map<String, Uint8List> inputDigests,
  WorkerTiming? timing,
});

Future<int> _runMode(
  List<String> args, {
  required StringSink outSink,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
  Set<String>? requestInputPaths,
}) async {
  final AnalyzerArgs parsed;
  try {
    parsed = AnalyzerArgs.parse(args.sublist(1));
  } on AnalyzerUsageException catch (e) {
    return _usageError(errSink, e.message);
  }
  try {
    return switch (args.first) {
      'sdk' => await _sdk(parsed, resourceProvider: resourceProvider),
      'summarize' => await _summarize(
        parsed,
        rawArgs: args,
        errSink: errSink,
        resourceProvider: resourceProvider,
        cache: cache,
      ),
      'analyze' => await _analyze(
        parsed,
        outSink: outSink,
        errSink: errSink,
        resourceProvider: resourceProvider,
        requestInputPaths: requestInputPaths,
        cache: cache,
      ),
      _ => _usageError(errSink, 'unknown mode `${args.first}`'),
    };
  } on AnalyzerUsageException catch (e) {
    return _usageError(errSink, e.message);
  }
}

int _usageError(StringSink errSink, String message) {
  errSink.writeln('analyzer_summary: $message');
  return _usage;
}

/// Writes the summary of the SDK's own libraries.
///
/// A dependency's summary refers to the SDK libraries it imports, such as
/// `dart:io`, and those are not in any package's summary. Analysis reads them
/// from this one, which every `summarize` and `analyze` also takes. When
/// `--embedder-yaml` is given, the embedder's libraries (Flutter's `dart:ui`,
/// from `sky_engine`'s `lib/_embedder.yaml`) are built into the summary as
/// well.
Future<int> _sdk(
  AnalyzerArgs args, {
  required fs.ResourceProvider resourceProvider,
}) async {
  final String sdkPath = p.normalize(p.absolute(args.single('sdk')));
  final List<String> embedder = args.all('embedder-yaml');
  final String? embedderYamlPath = embedder.isEmpty
      ? null
      : p.normalize(p.absolute(embedder.single));
  final boundedProvider = BoundedResourceProvider(
    resourceProvider,
    primaryRoot: sdkPath,
    boundaryRoots: {
      sdkPath,
      if (embedderYamlPath != null) p.dirname(embedderYamlPath),
    },
    allowedFiles: {if (embedderYamlPath != null) embedderYamlPath},
    blockAnalysisOptions: true,
  );
  final Uint8List bytes = await buildSdkSummary(
    resourceProvider: boundedProvider,
    sdkPath: sdkPath,
    embedderYamlPath: embedderYamlPath,
  );
  File(args.single('out')).writeAsBytesSync(bytes);
  return 0;
}

/// Infers the staged summary root directory from `--source` and `--uri` pairs.
String inferSummarizeRoot(
  List<String> normSources,
  List<String> uris, {
  p.Context? pathContext,
}) {
  final p.Context ctx = pathContext ?? p.context;
  String root = ctx.dirname(normSources.first);
  final Uri? firstUri = Uri.tryParse(uris.first);
  if (firstUri != null &&
      firstUri.scheme == 'package' &&
      firstUri.pathSegments.length > 1) {
    final int relSegments = firstUri.pathSegments.length - 1;
    String candidate = normSources.first;
    for (var i = 0; i < relSegments; i++) {
      final String parent = ctx.dirname(candidate);
      if (parent == candidate) break;
      candidate = parent;
    }
    root = candidate;
  }
  for (final src in normSources) {
    final String srcDir = ctx.dirname(src);
    while (!ctx.equals(root, srcDir) && !ctx.isWithin(root, srcDir)) {
      final String parent = ctx.dirname(root);
      if (parent == root) break;
      root = parent;
    }
  }
  return root;
}

String? _reanchorThroughSymlink(String rootDir, String targetPath) {
  final String resolvedRoot;
  try {
    resolvedRoot = p.normalize(Directory(rootDir).resolveSymbolicLinksSync());
  } on FileSystemException {
    return null;
  }
  if (p.equals(resolvedRoot, targetPath)) {
    return rootDir;
  }
  if (p.isWithin(resolvedRoot, targetPath)) {
    return p.normalize(
      p.join(rootDir, p.relative(targetPath, from: resolvedRoot)),
    );
  }
  String cur = p.dirname(targetPath);
  while (true) {
    try {
      final String resolvedCur = p.normalize(
        Directory(cur).resolveSymbolicLinksSync(),
      );
      if (p.equals(resolvedCur, resolvedRoot)) {
        return p.normalize(p.join(rootDir, p.relative(targetPath, from: cur)));
      }
    } on FileSystemException {
      // Keep walking up until an existing ancestor is found or root is reached.
    }
    final String parent = p.dirname(cur);
    if (parent == cur) break;
    cur = parent;
  }
  return null;
}

/// Writes the summary of one package's libraries.
///
/// With `--stage-dir`, the request lays out its own sources first, inside
/// that directory, which the action declares as an output, and empties it
/// afterwards: each `--source` (and `--dep-source`) is a path to create, as
/// a link to the declared input its `--stage-from` (`--dep-from`) names, each
/// `--dep-dir` a link to the input directory its `--dep-dir-from` names, and
/// `--packages` is written from the `--package-record`s (`name`, `lib_root`,
/// `language_version`, tab-separated, in order): an `--own-root` (`name`, tab,
/// directory, empty for none) roots an own package, and every other package
/// is rooted at `_deps/<name>` under the `--summary-root`.
Future<int> _summarize(
  AnalyzerArgs args, {
  required List<String> rawArgs,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
}) async {
  final String? stageDir = args.optional('stage-dir');
  if (stageDir == null) {
    return await _summarizeStaged(
      args,
      errSink: errSink,
      resourceProvider: resourceProvider,
      cache: cache,
    );
  }
  final ({String key, Set<String> sources})? identity = _summaryIdentity(
    args,
    rawArgs,
    cache,
  );
  if (identity != null) {
    final bool replayed = _replaySummary(args, identity.key, stageDir, cache);
    cache.timing?.fact('replay', replayed ? 'hit' : 'miss');
    if (replayed) return 0;
    final AnalysisSessions? sessions = cache.cache?.sessions;
    if (sessions != null) {
      final int? code = await _summarizeInSession(
        rawArgs,
        identity.key,
        stageDir,
        sessions: sessions,
        errSink: errSink,
        resourceProvider: resourceProvider,
        cache: cache,
      );
      if (code != null) {
        // Bazel expects the stage directory, as a request that stages
        // leaves it: existing and empty.
        Directory(stageDir).createSync(recursive: true);
        return code;
      }
    }
  }
  try {
    final String? error = _layOutSummary(args, stageDir);
    if (error != null) return _usageError(errSink, error);
    cache.timing?.lap('layout');
    return await _summarizeStaged(
      args,
      errSink: errSink,
      resourceProvider: resourceProvider,
      cache: cache,
      onApiSignatures: identity == null
          ? null
          : (Map<String, Uint8List> byStaged) =>
                _recordSummary(args, identity.key, byStaged, cache),
    );
  } finally {
    _emptyDirectory(stageDir);
  }
}

/// A summarize request kept open: its staged tree, laid out in a directory of
/// the worker's own, and its analysis collection, whose files a later
/// request of the same arguments and inputs only changes.
final class _SummarySession implements AnalysisSession {
  _SummarySession({
    required this.slot,
    required this.dir,
    required this.rawArgs,
    required this.cwd,
    required this.args,
    required this.opened,
    required this.digests,
    required this.staged,
  });

  /// The request's stage directory, under which [AnalysisSessions] keeps it.
  final String slot;

  /// Where the session laid the tree out.
  final String dir;

  /// The request's arguments as they came, and the working directory: a
  /// request with the same of both is answered from the session.
  final List<String> rawArgs;
  final String cwd;

  /// The request's arguments with [dir] for its stage directory.
  final AnalyzerArgs args;
  final _SummaryOpened opened;

  /// The digest of every input when the session last summarized.
  Map<String, Uint8List> digests;

  /// The staged file of each staged input, by normalized input path.
  final Map<String, String> staged;

  @override
  int get files => opened.normSources.length + opened.normDepSources.length;

  @override
  Future<void> dispose() async {
    await disposeContextCollection(opened.collection);
    _removeDirectory(dir);
  }

  /// The staged inputs whose digest differs from [now]; null when another
  /// input changed, or the inputs are not the same.
  List<String>? changedInputs(Map<String, Uint8List> now) {
    if (now.length != digests.length) return null;
    final changed = <String>[];
    for (final MapEntry<String, Uint8List> e in now.entries) {
      final Uint8List? was = digests[e.key];
      if (was == null) return null;
      if (_sameDigest(was, e.value)) continue;
      if (!staged.containsKey(e.key)) return null;
      changed.add(e.key);
    }
    return changed;
  }
}

void _removeDirectory(String path) {
  final dir = Directory(path);
  if (dir.existsSync()) dir.deleteSync(recursive: true);
}

/// Summarizes in a [_SummarySession]: one of the same arguments and inputs
/// whose staged sources alone changed tells its analyzer which and links
/// again what depends on them, so the summary and digests are what a new
/// collection writes without laying out, listing, parsing and linking the
/// package again (the unused-inputs list may name fewer inputs: see
/// [_summarizeFromSession]). Null when the request cannot be answered so;
/// it then stages as usual.
Future<int?> _summarizeInSession(
  List<String> rawArgs,
  String identity,
  String stageDir, {
  required AnalysisSessions sessions,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
}) async {
  // Not on Windows: there the session is never matched (its tests show no
  // session), and the request is answered without one.
  if (Platform.isWindows) return null;
  final String stageAbs = _absNorm(stageDir);
  final String dir = sessions.projectDir(stageAbs);
  // Printed paths name the request's stage directory, not the session's.
  final err = StringBuffer();
  try {
    return await _summarizeInSessionDir(
      rawArgs,
      identity,
      stageDir,
      stageAbs,
      dir,
      sessions: sessions,
      errSink: err,
      resourceProvider: resourceProvider,
      cache: cache,
    );
  } finally {
    errSink.write(err.toString().replaceAll(dir, stageAbs));
  }
}

Future<int?> _summarizeInSessionDir(
  List<String> rawArgs,
  String identity,
  String stageDir,
  String stageAbs,
  String dir, {
  required AnalysisSessions sessions,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
}) async {
  final Map<String, Uint8List> digests = cache.inputDigests;
  // Rewriting and parsing the arguments of a large package takes about
  // 0.1 s: a session is matched on them as they came.
  final String cwd = Directory.current.path;
  final AnalysisSession? taken = sessions.take(stageAbs);
  if (taken is _SummarySession &&
      taken.cwd == cwd &&
      _sameStrings(taken.rawArgs, rawArgs)) {
    final List<String>? changed = taken.changedInputs(digests);
    if (changed != null) {
      return await _summarizeFromSession(
        taken,
        changed,
        identity,
        sessions: sessions,
        errSink: errSink,
        cache: cache,
      );
    }
    cache.timing?.fact('reopen', 'inputs');
  } else if (taken != null) {
    cache.timing?.fact('reopen', 'key');
  }
  // Any other request opens its package anew.
  await taken?.dispose();
  String move(String field) {
    for (final from in {stageDir, stageAbs}) {
      if (field == from) return dir;
      if (field.startsWith('$from/')) {
        return '$dir${field.substring(from.length)}';
      }
    }
    return field;
  }

  final List<String> sessionArgs = [
    for (final String arg in rawArgs) arg.split('\t').map(move).join('\t'),
  ];
  final AnalyzerArgs args;
  try {
    args = AnalyzerArgs.parse(sessionArgs.sublist(1));
  } on AnalyzerUsageException {
    return null;
  }
  final List<String> links = [...args.all('source'), ...args.all('dep-source')];
  final List<String> targets = [
    ...args.all('stage-from'),
    ...args.all('dep-from'),
  ];
  if (links.length != targets.length) return null;
  if (links.length < sessions.minFiles) return null;
  _removeDirectory(dir);
  final String? error = _layOutSummary(args, dir);
  if (error != null) {
    _removeDirectory(dir);
    return null;
  }
  cache.timing?.lap('layout');
  final staged = <String, String>{
    for (var i = 0; i < links.length; i++)
      _absNorm(targets[i]): p.normalize(p.absolute(links[i])),
  };
  _SummaryOpened? kept;
  try {
    final int code = await _summarizeStaged(
      args,
      errSink: errSink,
      resourceProvider: resourceProvider,
      cache: cache,
      onApiSignatures: (Map<String, Uint8List> byStaged) =>
          _recordSummary(args, identity, byStaged, cache),
      keep: (_SummaryOpened opened) {
        kept = opened;
        return true;
      },
    );
    cache.timing?.fact('session', kept != null ? 'new' : 'none');
    if (kept case final _SummaryOpened opened) {
      await sessions.put(
        stageAbs,
        _SummarySession(
          slot: stageAbs,
          dir: dir,
          rawArgs: [...rawArgs],
          cwd: cwd,
          args: args,
          opened: opened,
          digests: digests,
          staged: staged,
        ),
      );
    }
    return code;
  } finally {
    if (kept == null) _removeDirectory(dir);
  }
}

/// Answers a summarize request from [session], whose [changed] staged
/// inputs are all that differ: checks their directives again, tells the
/// analyzer, and links again what depends on them.
Future<int> _summarizeFromSession(
  _SummarySession session,
  List<String> changed,
  String identity, {
  required AnalysisSessions sessions,
  required StringSink errSink,
  required _RequestCache cache,
}) async {
  var keep = false;
  try {
    final AnalysisDriver driver =
        session.opened.collection.contexts.single.driver;
    final List<String> files = [
      for (final input in changed) session.staged[input]!,
    ];
    final List<String> violations = stagedDirectiveViolationsIn(
      {
        for (final path in files)
          path: utf8.decode(File(path).readAsBytesSync(), allowMalformed: true),
      },
      [session.opened.sourceRoot],
      tool: 'analyzer_summary',
      requireTargetsExist: false,
    );
    if (violations.isNotEmpty) {
      violations.forEach(errSink.writeln);
      return _failed;
    }
    files.forEach(driver.changeFile);
    // The analyzer unloads the libraries that depend on the changed files;
    // they are linked again, and the rest stay as linked. With fine-grained
    // dependencies those whose requirements still hold are read back as this
    // session linked them (the store holds no other's). The dependency
    // libraries any link of this session read are in [_SummaryOpened.loaded],
    // so the unused-inputs list names no input a link used, and may name
    // fewer than a new collection's would: an input only listed as used makes
    // Bazel run the action when it changes.
    await driver.applyPendingFileChanges();
    _indexClassHierarchy(driver);
    if (driver.withFineDependencies) {
      _giveSummaryManifests(driver);
      session.opened.store?.reads = CacheReads.all;
    } else {
      session.opened.store?.reads = CacheReads.unlinkedOnly;
    }
    cache.timing
      ?..lap('session')
      ..fact('session', 'hit')
      ..fact('changed', changed.length);
    final SaltedByteStore? store = session.opened.store;
    if (store != null) {
      store
        ..hits = 0
        ..misses = 0
        ..puts = 0;
    }
    final int code = await _finishStagedSummary(
      session.args,
      session.opened,
      cache: cache,
      onApiSignatures: (Map<String, Uint8List> byStaged) =>
          _recordSummary(session.args, identity, byStaged, cache),
      dispose: false,
      exactUnused: false,
    );
    if (code == 0) {
      session.digests = cache.inputDigests;
      keep = true;
    }
    return code;
  } finally {
    if (keep) {
      await sessions.put(session.slot, session);
    } else {
      await session.dispose();
    }
  }
}

/// A summarize request's identity apart from the text of its sources: the
/// working directory, its arguments and the digest of every other input.
/// Null when the request cannot be recorded or replayed: no cache, an input
/// without a digest, or a dependency directory (whose files have no
/// digests of their own here).
({String key, Set<String> sources})? _summaryIdentity(
  AnalyzerArgs args,
  List<String> rawArgs,
  _RequestCache cache,
) {
  final Map<String, Uint8List> digests = cache.inputDigests;
  if (cache.cache == null || digests.isEmpty) return null;
  if (digests.values.any((d) => d.isEmpty)) return null;
  if (args.all('dep-dir').isNotEmpty) return null;
  final sources = <String>{
    for (final String f in args.all('stage-from')) _absNorm(f),
    for (final String f in args.all('dep-from')) _absNorm(f),
  };
  if (!sources.every(digests.containsKey)) return null;
  final List<String> others = [
    for (final MapEntry<String, Uint8List> e in digests.entries)
      if (!sources.contains(e.key)) '${e.key}\t${_hexBytes(e.value)}',
  ]..sort();
  final key = sha256
      .convert(
        utf8.encode(
          [Directory.current.path, ...rawArgs, '', ...others].join('\u0000'),
        ),
      )
      .toString();
  return (key: key, sources: sources);
}

String _hexBytes(Uint8List bytes) {
  final codes = Uint8List(bytes.length * 2);
  for (var i = 0; i < bytes.length; i++) {
    codes[2 * i] = _hexDigits[bytes[i] >> 4];
    codes[2 * i + 1] = _hexDigits[bytes[i] & 15];
  }
  return String.fromCharCodes(codes);
}

final Uint8List _hexDigits = ascii.encode('0123456789abcdef');

/// Writes what the recorded request of the same identity wrote, when every
/// source whose digest changed since is one of the package's own and has the
/// API signature recorded for it. Leaves [stageDir] existing and empty, as
/// a request that stages does.
bool _replaySummary(
  AnalyzerArgs args,
  String key,
  String stageDir,
  _RequestCache cache,
) {
  final AnalysisCache analysisCache = cache.cache!;
  final SummaryRecord? record = analysisCache.summaryRecords.get(key);
  if (record == null) return false;
  final Map<String, Uint8List> digests = cache.inputDigests;
  final List<String> inputs = args.all('stage-from');
  final List<String> uris = args.all('uri');
  final allInputs = <String>[
    for (final String f in inputs) _absNorm(f),
    for (final String f in args.all('dep-from')) _absNorm(f),
  ];
  if (allInputs.length != record.sources.length) return false;
  final updated = <String, ({Uint8List digest, Uint8List api})>{};
  for (var i = 0; i < allInputs.length; i++) {
    final String from = allInputs[i];
    final ({Uint8List digest, Uint8List api})? was = record.sources[from];
    if (was == null) return false;
    final Uint8List now = digests[from]!;
    if (_sameDigest(was.digest, now)) continue;
    // A dependency source has no `--uri` to place it in its package.
    if (i >= inputs.length || i >= uris.length) return false;
    final Uint8List? api = _fileApiSignature(from, uris[i], args);
    if (api == null || !_sameDigest(api, was.api)) return false;
    updated[from] = (digest: now, api: api);
  }
  final String? digestOut = args.optional('digest-out');
  final String? unusedOut = args.optional('unused-inputs-out');
  if ((digestOut != null && record.digest == null) ||
      (unusedOut != null && record.unused == null)) {
    return false;
  }
  Directory(stageDir).createSync(recursive: true);
  _emptyDirectory(stageDir);
  File(args.single('out')).writeAsBytesSync(record.out);
  if (digestOut != null) File(digestOut).writeAsStringSync(record.digest!);
  if (unusedOut != null) File(unusedOut).writeAsStringSync(record.unused!);
  record.sources.addAll(updated);
  cache.timing?.fact('changed', updated.length);
  return true;
}

/// Records what the summarize request just wrote, with the analyzer's API
/// signature of each source ([byStaged], by staged path).
void _recordSummary(
  AnalyzerArgs args,
  String key,
  Map<String, Uint8List> byStaged,
  _RequestCache cache,
) {
  final String packagesDir = p.dirname(
    p.normalize(p.absolute(args.single('packages'))),
  );
  final List<String> staged = [
    ...args.all('source'),
    ...args.all('dep-source'),
  ];
  final List<String> inputs = [
    ...args.all('stage-from'),
    ...args.all('dep-from'),
  ];
  if (staged.length != inputs.length) return;
  final sources = <String, ({Uint8List digest, Uint8List api})>{};
  for (var i = 0; i < staged.length; i++) {
    final Uint8List? api =
        byStaged[_normalizeSummarizeSource(staged[i], packagesDir)];
    final Uint8List? digest = cache.inputDigests[_absNorm(inputs[i])];
    if (api == null || digest == null) return;
    sources[_absNorm(inputs[i])] = (digest: digest, api: api);
  }
  String? read(String? path) => path != null && File(path).existsSync()
      ? File(path).readAsStringSync()
      : null;
  cache.cache!.summaryRecords.put(
    key,
    SummaryRecord(
      sources: sources,
      out: File(args.single('out')).readAsBytesSync(),
      digest: read(args.optional('digest-out')),
      unused: read(args.optional('unused-inputs-out')),
    ),
  );
}

/// The API signature of the source at [path], whose library URI is [uri],
/// computed as the analyzer computes a file's: the unlinked API of the unit
/// parsed with its package's feature set, and that the file exists. Null
/// when it cannot be read. A feature set other than the analyzer's makes a
/// different signature (it is part of the hash), so a wrong one only stops a
/// replay.
Uint8List? _fileApiSignature(String path, String uri, AnalyzerArgs args) {
  final String content;
  try {
    content = File(path).readAsStringSync();
  } on FileSystemException {
    return null;
  }
  var featureSet = FeatureSet.latestLanguageVersion();
  if (uri.startsWith('package:') && uri.contains('/')) {
    final String name = uri.substring('package:'.length, uri.indexOf('/'));
    for (final String record in args.all('package-record')) {
      final List<String> f = record.split('\t');
      if (f.length != 3 || f[0] != name || f[2].isEmpty) continue;
      try {
        featureSet = featureSet.restrictToVersion(Version.parse('${f[2]}.0'));
      } on FormatException {
        return null;
      }
    }
  }
  final ParseStringResult parsed = parseString(
    content: content,
    featureSet: featureSet,
    throwIfDiagnostics: false,
  );
  return (ApiSignature()
        ..addBytes(
          computeUnlinkedApiSignature(parsed.unit as CompilationUnitImpl),
        )
        ..addBool(true))
      .toByteList();
}

/// Deletes everything inside [dir], keeping [dir].
void _emptyDirectory(String dir) {
  final d = Directory(dir);
  if (!d.existsSync()) return;
  for (final FileSystemEntity e in d.listSync(followLinks: false)) {
    e.deleteSync(recursive: true);
  }
}

/// Lays out one summarize request's sources and package config (see
/// [_summarize]). Returns an error message, or null.
String? _layOutSummary(AnalyzerArgs args, String stageDir) {
  _emptyDirectory(stageDir);
  String? linkAll(String linkFlag, String fromFlag) {
    final List<String> links = args.all(linkFlag);
    final List<String> targets = args.all(fromFlag);
    if (links.length != targets.length) {
      return 'every --$linkFlag needs a --$fromFlag';
    }
    for (var i = 0; i < links.length; i++) {
      final String link = p.normalize(p.absolute(links[i]));
      if (!p.isWithin(p.normalize(p.absolute(stageDir)), link)) {
        return '--$linkFlag ${links[i]} is outside --stage-dir';
      }
      if (FileSystemEntity.typeSync(link, followLinks: false) !=
          FileSystemEntityType.notFound) {
        continue;
      }
      Directory(p.dirname(link)).createSync(recursive: true);
      Link(link).createSync(p.normalize(p.absolute(targets[i])));
    }
    return null;
  }

  final String? error =
      linkAll('source', 'stage-from') ??
      linkAll('dep-source', 'dep-from') ??
      linkAll('dep-dir', 'dep-dir-from');
  if (error != null) return error;

  final List<String> records = args.all('package-record');
  if (records.isEmpty) return null;
  final String config = args.single('packages');
  final String configDir = p.dirname(p.normalize(config));
  final String summaryRoot = args.single('summary-root');
  final ownRoots = <String, String>{
    for (final String entry in args.all('own-root'))
      entry.split('\t').first: entry.split('\t').last,
  };
  final entries = <String>[];
  for (final record in records) {
    final List<String> f = record.split('\t');
    if (f.length != 3) return 'bad --package-record `$record`';
    final String name = f[0];
    final String libRoot = f[1];
    final String languageVersion = f[2];
    // An own package with no staged files has no root, as before.
    final String? root = switch (ownRoots[name]) {
      null => '$summaryRoot/_deps/${_mangle(name)}',
      '' => null,
      final String own => own,
    };
    final String rootUri;
    if (root != null) {
      rootUri = packageRootUri(root, configDir);
    } else if (libRoot.isEmpty) {
      rootUri = packageRootUri('.', configDir);
    } else {
      continue;
    }
    final lv = languageVersion.isEmpty
        ? ''
        : ', "languageVersion": "$languageVersion"';
    entries.add(
      '    {"name": "$name", "rootUri": "$rootUri", "packageUri": "lib/"$lv}',
    );
  }
  final file = File(config);
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(
    '{\n  "configVersion": 2,\n  "packages": [\n'
    '${entries.join(',\n')}\n  ]\n}\n',
  );
  return null;
}

/// The `rootUri` of a `package_config.json` in [configDir] for the package
/// rooted at [root]: the relative path with `/` separators, whatever the
/// platform. Bazel passes paths with `/` and [configDir] is normalized with
/// the platform's separators, so on Windows the two must be normalized by the
/// same context before they are compared; `p.posix.relative` of a `/` path
/// from a `\` one climbs out of a single segment and names a directory that
/// does not exist, and every package of the summary then fails to resolve.
String packageRootUri(String root, String configDir, {p.Context? context}) {
  final p.Context ctx = context ?? p.context;
  return ctx
      .split(ctx.relative(ctx.normalize(root), from: ctx.normalize(configDir)))
      .join('/');
}

/// `mangle_package_dir`: path-hostile characters become `_`.
String _mangle(String name) => name.replaceAll(RegExp('[/:.+]'), '_');

Future<int> _summarizeStaged(
  AnalyzerArgs args, {
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
  void Function(Map<String, Uint8List> byStaged)? onApiSignatures,
  bool Function(_SummaryOpened opened)? keep,
}) async {
  final ({_SummaryOpened? opened, int code}) open = _openStagedSummary(
    args,
    fineDependencies: keep != null && (cache.cache?.fineDependencies ?? false),
    errSink: errSink,
    resourceProvider: resourceProvider,
    cache: cache,
  );
  final _SummaryOpened? opened = open.opened;
  if (opened == null) return open.code;
  var kept = false;
  try {
    final int code = await _finishStagedSummary(
      args,
      opened,
      cache: cache,
      onApiSignatures: onApiSignatures,
      dispose: keep == null,
    );
    if (keep != null) kept = code == 0 && keep(opened);
    return code;
  } finally {
    if (keep != null && !kept) {
      await disposeContextCollection(opened.collection);
    }
  }
}

/// What a staged summarize request opened: its analysis collection and what
/// it derived from its arguments.
typedef _SummaryOpened = ({
  AnalysisContextCollectionImpl collection,
  BoundedResourceProvider provider,
  SaltedByteStore? store,
  List<String> normSources,
  Set<String> normDepSources,
  List<String> libUris,
  String sourceRoot,

  /// The URIs of the libraries any link made in this collection loaded.
  Set<String> loaded,
});

/// Checks and opens a staged summarize request; on a refusal, the code.
///
/// With [fineDependencies], a later request of the same collection links
/// again only what an edit reaches.
({_SummaryOpened? opened, int code}) _openStagedSummary(
  AnalyzerArgs args, {
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
  bool fineDependencies = false,
}) {
  final List<String> sources = args.all('source');
  final List<String> uris = args.all('uri');
  if (sources.isEmpty || sources.length != uris.length) {
    return (
      opened: null,
      code: _usageError(
        errSink,
        'summarize needs a --source for each --uri, and at least one of each',
      ),
    );
  }
  final String packagesPath = p.normalize(p.absolute(args.single('packages')));
  final String packagesDir = p.dirname(packagesPath);
  final List<String> normSources = _normSources(sources, packagesDir);
  final libUris = <String>[
    for (var i = 0; i < normSources.length; i++)
      if (!_isPart(normSources[i])) uris[i],
  ];
  final String sdkPath = p.normalize(p.absolute(args.single('sdk')));
  final String sdkSummaryPath = _absNorm(args.single('sdk-summary'));
  final summaryPaths = <String>[
    for (final s in args.all('summary')) p.normalize(p.absolute(s)),
  ];
  final normDepSources = <String>{
    for (final s in args.all('dep-source'))
      _normalizeSummarizeSource(s, packagesDir),
  };
  final String sourceRoot = inferSummarizeRoot(
    normSources,
    uris,
    pathContext: resourceProvider.pathContext,
  );
  final Set<String> normSourceSet = normSources.toSet();
  if (!_checkSummarizeSources(normSources, errSink)) {
    return (opened: null, code: _failed);
  }
  final String libRoot = p.normalize(p.join(sourceRoot, 'lib'));
  final String depsDir = p.normalize(p.join(sourceRoot, '_deps'));
  final depLibRoots = <String>{
    for (final s in normDepSources)
      if (p.isWithin(depsDir, s))
        p.normalize(
          p.join(depsDir, p.split(p.relative(s, from: depsDir)).first, 'lib'),
        ),
  };
  _pruneSummarizeTree(
    sourceRoot: sourceRoot,
    libRoot: libRoot,
    depLibRoots: depLibRoots,
    normSourceSet: normSourceSet,
    normDepSources: normDepSources,
  );
  if (!_checkSummarizeDirectives(sourceRoot, errSink)) {
    return (opened: null, code: _failed);
  }
  final BoundedResourceProvider boundedProvider = _summarizeResourceProvider((
    resourceProvider: resourceProvider,
    sourceRoot: sourceRoot,
    packagesDir: packagesDir,
    packagesPath: packagesPath,
    sdkPath: sdkPath,
    sdkSummaryPath: sdkSummaryPath,
    summaryPaths: summaryPaths,
    normSources: normSources,
    normDepSources: normDepSources,
    libRoot: libRoot,
    depLibRoots: depLibRoots,
  ));
  final AnalysisCache? analysisCache = cache.cache;
  // Linked bundles are read from the store only once the request knows its
  // unused-inputs list does not depend on what linking loads (see
  // `analysis_cache.dart`); parsed units always are.
  final SaltedByteStore? store = analysisCache == null
      ? null
      : SaltedByteStore(
          analysisCache.store,
          requestSalt(
            sdkPath: sdkPath,
            sdkSummaryPath: sdkSummaryPath,
            summaryPaths: summaryPaths,
            packageConfigPath: packagesPath,
            inputDigests: cache.inputDigests,
          ),
          reads: CacheReads.unlinkedOnly,
          requirementEntries: fineDependencies ? {} : null,
        );
  final bool fine = fineDependencies && store != null;
  final collection = AnalysisContextCollectionImpl(
    resourceProvider: boundedProvider,
    includedPaths: [normSources.first],
    sdkPath: sdkPath,
    sdkSummaryPath: sdkSummaryPath,
    packageConfigFile: packagesPath,
    librarySummaryPaths: summaryPaths,
    byteStore: store,
    withFineDependencies: fine,
  );
  _installFileAwareSummaryResolver(collection, boundedProvider.pathContext);
  if (fine) {
    final AnalysisDriver driver = collection.contexts.single.driver;
    _summaryManifestsOf[driver] = (
      bundles: [sdkSummaryPath, ...summaryPaths],
      // Building them loads every library, and the unused-inputs list
      // tells what a link used by what it loaded: so it is done apart.
      manifests: _buildManifestsApart(
        () => AnalysisContextCollectionImpl(
          resourceProvider: boundedProvider,
          includedPaths: [normSources.first],
          sdkPath: sdkPath,
          sdkSummaryPath: sdkSummaryPath,
          packageConfigFile: packagesPath,
          librarySummaryPaths: summaryPaths,
          withFineDependencies: true,
        ),
        [sdkSummaryPath, ...summaryPaths],
      ),
    );
    _giveSummaryManifests(driver);
  }
  cache.timing?.lap('open');
  return (
    opened: (
      collection: collection,
      provider: boundedProvider,
      store: store,
      normSources: normSources,
      normDepSources: normDepSources,
      libUris: libUris,
      sourceRoot: sourceRoot,
      loaded: {},
    ),
    code: 0,
  );
}

/// The manifests of the libraries in the summary bundles at [paths], which
/// [open] gives a collection of its own to build them in.
Map<Uri, LibraryManifestHandle> _buildManifestsApart(
  AnalysisContextCollectionImpl Function() open,
  List<String> paths,
) {
  final AnalysisContextCollectionImpl apart = open();
  try {
    final AnalysisDriver driver = apart.contexts.single.driver;
    _indexClassHierarchy(driver);
    final manifests = BundleManifests(
      uris: _bundleLibraryUris(paths),
      store: null,
    )..attach(driver.libraryContext.elementFactory);
    return manifests.handles;
  } finally {
    unawaited(disposeContextCollection(apart));
  }
}

/// What a summary session's driver with fine-grained dependencies gets its
/// dependencies' manifests from: the bundles it reads and the manifest of
/// each of their libraries.
final Expando<
  ({List<String> bundles, Map<Uri, LibraryManifestHandle> manifests})
>
_summaryManifestsOf = Expando('summary manifests');

/// Gives [driver]'s bundle libraries their manifests, unless its library
/// context has them, without loading any library.
void _giveSummaryManifests(AnalysisDriver driver) {
  _indexClassHierarchy(driver);
  final LinkedElementFactory factory = driver.libraryContext.elementFactory;
  if (factory.libraryManifests.isNotEmpty) return;
  final ({List<String> bundles, Map<Uri, LibraryManifestHandle> manifests})
  from = _summaryManifestsOf[driver]!;
  for (final String path in from.bundles) {
    factory.addBundle(
      BundleReader(
        elementFactory: factory,
        resolutionBytes: PackageBundleReader(File(path).readAsBytesSync())
            .resolutionBytes,
        unitsInformativeBytes: {},
        libraryManifests: from.manifests,
      ),
    );
  }
  for (final LibraryElementImpl library in _loadedLibraries(factory)) {
    library.manifest ??= from.manifests[library.uri];
  }
  factory.libraryManifests.addAll(from.manifests);
}

/// Summarizes what [opened] holds and writes the outputs.
Future<int> _finishStagedSummary(
  AnalyzerArgs args,
  _SummaryOpened opened, {
  required _RequestCache cache,
  void Function(Map<String, Uint8List> byStaged)? onApiSignatures,
  bool dispose = true,
  bool exactUnused = true,
}) async {
  final (
    :collection,
    provider: boundedProvider,
    :store,
    :normSources,
    :normDepSources,
    :libUris,
    sourceRoot: _,
    :loaded,
  ) = opened;
  final String? unusedOut = args.optional('unused-inputs-out');
  final AnalysisCache? analysisCache = cache.cache;
  String? memoKey;
  String? memoUnused;
  Map<String, Uint8List>? apiSignatures;
  if (store != null && analysisCache != null) {
    if (unusedOut == null) {
      store.reads = CacheReads.all;
    } else {
      final AnalysisDriver driver = collection.contexts.single.driver;
      apiSignatures = {
        for (final String path in {...normSources, ...normDepSources})
          path: driver.fsState.getFileForPath(path).apiSignature,
      };
      memoKey = summarizeMemoKey(
        salt: store.salt,
        apiSignatures: apiSignatures,
        libraryUris: libUris,
        summaryArgs: args.all('summary'),
      );
      memoUnused = analysisCache.summarizeMemo.get(memoKey);
      if (memoUnused != null) store.reads = CacheReads.all;
      cache.timing?.lap('apiSignatures');
    }
    cache.timing?.fact('memo', memoUnused != null ? 'hit' : 'miss');
  }
  final Uint8List bytes = await _buildBundle(
    collection,
    libraryUris: libUris,
    digestOut: args.optional('digest-out'),
    unusedOut: unusedOut,
    knownUnused: memoUnused,
    // Only a list read from a link from nothing is the list for these API
    // signatures; one from a session may name fewer unused inputs.
    onUnused: memoKey == null || !exactUnused
        ? null
        : (String unused) => analysisCache!.summarizeMemo.put(memoKey!, unused),
    summaryArgs: args.all('summary'),
    summaryProvider: boundedProvider,
    loaded: loaded,
    links: store?.requirementEntries,
    timing: cache.timing,
    dispose: dispose,
  );
  File(args.single('out')).writeAsBytesSync(bytes);
  if (apiSignatures != null) onApiSignatures?.call(apiSignatures);
  if (store != null) {
    cache.timing
      ?..fact('mode', 'summarize')
      ..fact('hits', store.hits)
      ..fact('misses', store.misses)
      ..fact('puts', store.puts);
  }
  return 0;
}

/// The `--source` paths normalized under [packagesDir].
List<String> _normSources(List<String> sources, String packagesDir) => [
  for (final s in sources) _normalizeSummarizeSource(s, packagesDir),
];

/// One `--source` path normalized under [packagesDir].
String _normalizeSummarizeSource(String raw, String packagesDir) {
  final String abs = p.normalize(p.absolute(raw));
  if (p.equals(packagesDir, abs) || p.isWithin(packagesDir, abs)) {
    return abs;
  }
  return _reanchorThroughSymlink(packagesDir, abs) ?? abs;
}

/// Refuses missing staged sources.
bool _checkSummarizeSources(List<String> normSources, StringSink errSink) {
  for (final src in normSources) {
    if (!FileSystemEntity.isFileSync(src)) {
      errSink.writeln('analyzer_summary: missing source $src');
      return false;
    }
  }
  return true;
}

/// Drops staged files the summary request does not list.
void _pruneSummarizeTree({
  required String sourceRoot,
  required String libRoot,
  required Set<String> depLibRoots,
  required Set<String> normSourceSet,
  required Set<String> normDepSources,
}) {
  if (!p.basename(sourceRoot).endsWith('.summary_root')) return;
  pruneUnlistedUnder(libRoot, normSourceSet);
  for (final depLibRoot in depLibRoots) {
    pruneUnlistedUnder(depLibRoot, normDepSources);
  }
}

/// Refuses staged sources that read outside their declared inputs.
bool _checkSummarizeDirectives(String sourceRoot, StringSink errSink) {
  // No staged source may read the host: a `file:` URI (in any spelling), any
  // other non-`dart:`/`package:` directive URI, a `package:` URI climbing
  // above its package, or a relative URI climbing out of the staged tree
  // would reach an undeclared file when the analyzer resolves it against the
  // real filesystem. Refuse before summarizing, through the one shared
  // staged-source check. Missing staged files stay allowed here: dependency
  // sources arrive through summaries, not the staged tree, so a relative
  // target with no staged file resolves against a declared summary (or fails
  // in the analyzer with `uri_does_not_exist` — both closed).
  final List<String> stagedViolations = findStagedDirectiveViolations(
    [sourceRoot],
    tool: 'analyzer_summary',
    requireTargetsExist: false,
  );
  if (stagedViolations.isNotEmpty) {
    for (final violation in stagedViolations) {
      errSink.writeln(violation);
    }
    return false;
  }
  return true;
}

/// The resource provider bounding the summary request to its staged inputs.
/// The roots one summarize request confines the analyzer to.
typedef _SummarizeRoots = ({
  fs.ResourceProvider resourceProvider,
  String sourceRoot,
  String packagesDir,
  String packagesPath,
  String sdkPath,
  String sdkSummaryPath,
  List<String> summaryPaths,
  List<String> normSources,
  Set<String> normDepSources,
  String libRoot,
  Set<String> depLibRoots,
});

BoundedResourceProvider _summarizeResourceProvider(_SummarizeRoots roots) =>
    BoundedResourceProvider(
      roots.resourceProvider,
      primaryRoot: roots.sourceRoot,
      boundaryRoots: {roots.sourceRoot, roots.packagesDir, roots.sdkPath},
      allowedFiles: {
        roots.packagesPath,
        roots.sdkSummaryPath,
        ...roots.summaryPaths,
        ...roots.normSources,
        ...roots.normDepSources,
      },
      restrictedRoot: roots.libRoot,
      extraRestrictedRoots: roots.depLibRoots,
      allowedUnderRestrictedRoot: {
        ...roots.normSources,
        ...roots.normDepSources,
      },
      blockAnalysisOptions: true,
    );

/// Builds the package bundle, releasing the collection afterwards.
///
/// With [unusedOut], also writes the unused-inputs list (see
/// [unusedSummaryInputs]) for the `--summary` arguments [summaryArgs].
///
/// [knownUnused], when given, is the list an earlier request with the same
/// salt and API signatures computed, written instead of computing it;
/// [onUnused] receives a list this request computed.
Future<Uint8List> _buildBundle(
  AnalysisContextCollectionImpl collection, {
  required List<String> libraryUris,
  String? digestOut,
  String? unusedOut,
  String? knownUnused,
  void Function(String unused)? onUnused,
  List<String> summaryArgs = const [],
  fs.ResourceProvider? summaryProvider,
  Set<String>? loaded,
  Map<String, Uint8List>? links,
  WorkerTiming? timing,
  bool dispose = true,
}) async {
  try {
    final AnalysisDriver driver = collection.contexts.single.driver;
    _indexClassHierarchy(driver);
    final Uint8List bytes = await driver.buildPackageBundle(
      uriList: [for (final u in libraryUris) Uri.parse(u)],
    );
    timing?.lap('link');
    if (digestOut != null) {
      File(digestOut).writeAsStringSync(
        await libraryDigests(driver, libraryUris, links: links),
      );
      timing?.lap('digests');
    }
    if (unusedOut != null) {
      final String unused =
          knownUnused ??
          await unusedSummaryInputs(
            driver,
            libraryUris,
            summaryArgs,
            summaryProvider!,
            loaded: loaded,
          );
      if (knownUnused == null) onUnused?.call(unused);
      File(unusedOut).writeAsStringSync(unused);
      timing?.lap('unused');
    }
    return bytes;
  } finally {
    if (dispose) {
      await disposeContextCollection(collection);
      timing?.lap('dispose');
    }
  }
}

/// The unused-inputs list of one `summarize` request: one line for each of the
/// `--summary` arguments [summaryArgs] none of whose libraries the analyzer
/// loaded while it summarized [libraryUris], so Bazel does not rerun the
/// action when only such a summary changes.
///
/// The summary of a package is made from its own sources and from the
/// declarations of the dependency libraries those sources resolve, and the
/// analyzer reads a library of a dependency summary into an element only when
/// something resolves to it (an import, an export, a supertype, a member
/// type, an inferred type). A summary file none of whose libraries was read
/// cannot have shaped the output. A library that did get read keeps its file
/// in the list of used inputs, even when only one of its declarations was
/// needed.
///
/// [loaded] are the libraries earlier links of the same collection loaded,
/// which count as read, and get those loaded now.
///
/// The list is empty, so every input counts as used, when the request cannot
/// vouch for that: a directive of one of the libraries resolved to nothing
/// (a later summary may supply it), or a `--summary` file holds no library.
Future<String> unusedSummaryInputs(
  AnalysisDriver driver,
  List<String> libraryUris,
  List<String> summaryArgs,
  fs.ResourceProvider provider, {
  Set<String>? loaded,
}) async {
  final Set<String> read = loaded ?? {};
  read.addAll([
    for (final LibraryElementImpl library in _loadedLibraries(
      driver.libraryContext.elementFactory,
    ))
      library.uri.toString(),
  ]);
  for (final uri in libraryUris) {
    final SomeLibraryElementResult result = await driver.getLibraryByUri(uri);
    if (result is! LibraryElementResult) continue;
    if (_hasUnresolvedDirective(result.element)) return '';
  }
  final lines = <String>[];
  for (final arg in summaryArgs) {
    final reader = PackageBundleReader(
      provider.getFile(p.normalize(p.absolute(arg))).readAsBytesSync(),
    );
    if (reader.libraries.isEmpty) return '';
    final bool used = reader.libraries.any(
      (l) =>
          read.contains(l.uriStr) ||
          l.units.any((u) => read.contains(u.uriStr)),
    );
    if (!used) lines.add('$arg\n');
  }
  return lines.join();
}

/// The libraries [factory] has read into elements or linked.
List<LibraryElementImpl> _loadedLibraries(LinkedElementFactory factory) => [
  for (final reference in factory.rootReference.children)
    if (reference.element case final LibraryElementImpl library) library,
];

/// Whether the target of a directive is missing: the analyzer stands in an
/// empty synthetic library for a URI that names no file.
bool _unresolved(LibraryElement? target) =>
    target == null || (target is LibraryElementImpl && target.isSynthetic);

/// Whether an import, export or part of [library] resolved to nothing.
bool _hasUnresolvedDirective(LibraryElement library) {
  for (final LibraryFragment f in library.fragments) {
    for (final LibraryImport i in f.libraryImports) {
      if (_unresolved(i.importedLibrary)) return true;
    }
    for (final LibraryExport e in f.libraryExports) {
      if (_unresolved(e.exportedLibrary)) return true;
    }
    for (final PartInclude i in f.partIncludes) {
      if (i.uri is! DirectiveUriWithUnit) return true;
    }
  }
  return false;
}

/// The public-API digest of each of [libraryUris], one `<uri>\t<sha256>` line
/// each, sorted by URI.
///
/// A library's digest is the SHA-256 of the bundle that holds that library
/// alone, as `buildPackageBundle` writes it: its declarations and their types,
/// without function bodies. It changes when the library's summary does and only
/// then, so a body edit leaves it alone. A URI that resolves to no library is
/// left out, as `buildPackageBundle` leaves it out of the summary.
///
/// [links] are the linked cycles a session with fine-grained dependencies
/// keeps, by the analyzer's key: a library read back from the link it had
/// has the digest it had, whatever its dependencies became.
Future<String> libraryDigests(
  AnalysisDriver driver,
  List<String> libraryUris, {
  Map<String, Uint8List>? links,
}) async {
  final lines = <String>[];
  for (final String uri in libraryUris.toList()..sort()) {
    final SomeLibraryElementResult result = await driver.getLibraryByUri(uri);
    if (result is! LibraryElementResult) continue;
    final element = result.element as LibraryElementImpl;
    final Map<String, String>? known = links == null
        ? null
        : _knownDigests(driver, element, links);
    final String digest = _digestOf[element] ??=
        known?[uri] ??
        () {
          final writer = BundleWriter()..writeLibraryElement(element);
          return sha256.convert(writer.finish().resolutionBytes).toString();
        }();
    known?[uri] = digest;
    lines.add('$uri\t$digest\n');
  }
  return lines.join();
}

/// The digests [libraryDigests] wrote for the libraries of [library]'s cycle
/// as [links] holds it now, by URI; null when it holds none.
Map<String, String>? _knownDigests(
  AnalysisDriver driver,
  LibraryElementImpl library,
  Map<String, Uint8List> links,
) {
  final FileKind? kind = driver.fsState
      .getExistingFromPath(library.firstFragment.source.fullName)
      ?.kind;
  if (kind is! LibraryFileKind) return null;
  final Uint8List? link = links[kind.libraryCycle.linkedKey];
  return link == null ? null : _digestsOfLink[link] ??= {};
}

final Expando<Map<String, String>> _digestsOfLink =
    Expando<Map<String, String>>('digests of link');

/// The digest [libraryDigests] wrote for a library element. A summary
/// session keeps the elements of the libraries an edit does not reach and
/// links the rest anew, so a kept element's digest stands.
final Expando<String> _digestOf = Expando<String>('library digest');

/// Replaces each context's [InSummaryUriResolver] with
/// [_FileAwareInSummaryUriResolver] so `file:` URIs resulting from relative
/// imports into a summarized package's `lib/` directory (such as
/// `import '../lib/foo.dart';` from `test/` or `bin/`) resolve to the
/// summary's `package:` library instead of looking for an unstaged file on
/// disk.
void _installFileAwareSummaryResolver(
  AnalysisContextCollectionImpl collection,
  p.Context pathContext,
) {
  for (final DriverBasedAnalysisContext context in collection.contexts) {
    final SourceFactory sourceFactory = context.driver.sourceFactory;
    if (sourceFactory is SourceFactoryImpl) {
      final UriResolver packageUriResolver =
          context.contextRoot.workspace.packageUriResolver;
      final List<UriResolver> resolvers = sourceFactory.resolvers;
      for (var i = 0; i < resolvers.length; i++) {
        final UriResolver resolver = resolvers[i];
        if (resolver is InSummaryUriResolver) {
          resolvers[i] = _FileAwareInSummaryUriResolver(
            resolver,
            packageUriResolver,
            pathContext,
          );
        }
      }
    }
  }
}

final class _FileAwareInSummaryUriResolver extends UriResolver {
  _FileAwareInSummaryUriResolver(
    this._inSummaryResolver,
    this._packageUriResolver,
    this._pathContext,
  );
  final InSummaryUriResolver _inSummaryResolver;
  final UriResolver _packageUriResolver;
  final p.Context _pathContext;

  @override
  Uri? pathToUri(String path) => _inSummaryResolver.pathToUri(path);

  @override
  Source? resolveAbsolute(Uri uri) {
    final Source? direct = _inSummaryResolver.resolveAbsolute(uri);
    if (direct != null) {
      return direct;
    }
    if (uri.isScheme('file')) {
      final String filePath;
      try {
        filePath = _pathContext.normalize(_pathContext.fromUri(uri));
      } on ArgumentError {
        return null;
      }
      final Uri? packageUri = _packageUriResolver.pathToUri(filePath);
      if (packageUri != null) {
        return _inSummaryResolver.resolveAbsolute(packageUri);
      }
    }
    return null;
  }
}

/// Whether the Dart file at [path] is a `part` of a library, rather than one.
bool _isPart(String path) {
  final CompilationUnit unit = parseString(
    content: File(path).readAsStringSync(),
    path: path,
    throwIfDiagnostics: false,
  ).unit;
  return unit.directives.any((d) => d is PartOfDirective);
}

/// Resolves a `--source` argument against [project], normalizing separators
/// and re-anchoring symlinked ancestor prefixes to [project].
String resolveProjectSource(
  String project,
  String raw, {
  p.Context? pathContext,
}) {
  final p.Context ctx = pathContext ?? p.context;
  final String normProject = ctx.normalize(ctx.absolute(project));
  final String normAbs = ctx.normalize(ctx.absolute(raw));
  if (ctx.equals(normProject, normAbs) || ctx.isWithin(normProject, normAbs)) {
    return normAbs;
  }
  if (!ctx.isAbsolute(raw)) {
    final String joined = ctx.normalize(ctx.join(normProject, raw));
    if (pathContext != null ||
        FileSystemEntity.typeSync(joined, followLinks: false) !=
            FileSystemEntityType.notFound) {
      return joined;
    }
  }
  if (pathContext == null) {
    final String? reanchored = _reanchorThroughSymlink(normProject, normAbs);
    if (reanchored != null) {
      return reanchored;
    }
  }
  return ctx.normalize(ctx.join(normProject, raw));
}

/// Checks a staged project's own files, and writes the stamp if they pass.
Future<int> _analyze(
  AnalyzerArgs args, {
  required StringSink outSink,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
  Set<String>? requestInputPaths,
  void Function(_Opened opened)? keep,
  _Prepared? known,
  List<String>? knownAnalyzed,
  FileContentCache? knownContents,
  BoundedResourceProvider? knownProvider,
}) async {
  final _Prepared? prepared = known ?? _prepareProject(args, errSink: errSink);
  cache.timing?.lap('prepare');
  if (prepared == null) return _failed;
  final String project = prepared.project;
  final String stamp = prepared.stamp;
  final bool fatalInfos = prepared.fatalInfos;
  final List<String> explicitSources = prepared.explicitSources;
  final Set<String>? allowedSrcPaths = prepared.allowedSrcPaths;
  final String sdkPath = p.normalize(p.absolute(args.single('sdk')));
  final String sdkSummaryPath = _absNorm(args.single('sdk-summary'));
  final String packagesPath = p.normalize(p.join(project, _packageConfig));
  final summaryPaths = <String>[
    for (final s in args.all('summary')) p.normalize(p.absolute(s)),
  ];
  final String srcRoot = p.normalize(p.join(project, 'src'));
  final BoundedResourceProvider boundedProvider =
      knownProvider ??
      BoundedResourceProvider(
        resourceProvider,
        primaryRoot: project,
        boundaryRoots: {project, sdkPath},
        allowedFiles: {
          packagesPath,
          sdkSummaryPath,
          ...summaryPaths,
          if (allowedSrcPaths != null) ...allowedSrcPaths,
        },
        restrictedRoot: allowedSrcPaths != null ? srcRoot : null,
        allowedUnderRestrictedRoot: summaryPaths.isEmpty
            ? null
            : allowedSrcPaths,
      );
  // Kept by a session, the contents of the files it read: a relink reads
  // again only what changed.
  final FileContentCache contents =
      knownContents ?? FileContentCache(boundedProvider);
  final bool fine = cache.cache?.fineDependencies ?? false;
  String salt({bool summaryDigests = true}) => _analyzeSalt(
    args,
    project,
    cache.inputDigests,
    fine: fine,
    summaryDigests: summaryDigests,
  );
  final SaltedByteStore? store = cache.cache == null
      ? null
      : SaltedByteStore(
          cache.cache!.store,
          salt(),
          // With fine-grained dependencies, the entries the analyzer checks
          // against the manifests of the summaries' libraries outlive a
          // dependency's edit: those whose requirements the edit does not
          // touch are still used.
          requirementsSalt: fine ? salt(summaryDigests: false) : null,
        );
  final LibraryRequirements? requirements = fine && store != null
      ? LibraryRequirements(store)
      : null;
  store?.sawRequirements = requirements?.sawEntry;
  final AnalysisContextCollectionImpl collection = _openAnalyzeCollection(
    boundedProvider: boundedProvider,
    project: project,
    sdkPath: sdkPath,
    sdkSummaryPath: sdkSummaryPath,
    packagesPath: packagesPath,
    summaryPaths: summaryPaths,
    byteStore: store,
    fileContentCache: contents,
    fineDependencies: store != null && cache.cache!.fineDependencies,
  );
  cache.timing?.lap('open');
  var kept = false;
  try {
    final DriverBasedAnalysisContext context = collection.contexts.single;
    final List<String> analyzed =
        knownAnalyzed ??
        _analyzedPaths(project, context, allowedSrcPaths: allowedSrcPaths);
    if (knownAnalyzed == null &&
        !_checkExpectedSources((
          project: project,
          context: context,
          analyzed: analyzed,
          explicitSources: explicitSources,
          allowedSrcPaths: allowedSrcPaths,
          srcRoot: srcRoot,
        ), errSink: errSink)) {
      return _failed;
    }
    // Load every library's elements before resolving any: on a new context
    // over 20,000 files that took the relink after a dependency's API edit
    // from 6.9-8.2 s to 4.7-6.0 s; linking interleaved with resolution costs
    // more than the two apart. A session's later requests skip it, as all is
    // loaded but what an edit unloaded.
    for (final path in analyzed) {
      if (path.endsWith('.dart')) await context.driver.getUnitElement(path);
    }
    requirements?.keepHashes(context.driver);
    cache.timing?.lap('load');
    final byFile = <String, List<AnalysisFinding>>{};
    final List<AnalysisFinding>? findings = await _collectAnalyzeFindings(
      project: project,
      context: context,
      analyzed: analyzed,
      boundedProvider: boundedProvider,
      errSink: errSink,
      byFile: byFile,
      store: store,
      requirements: requirements,
    );
    cache.timing?.lap('analyze');
    if (store != null) {
      cache.timing
        ?..fact('mode', 'analyze')
        ..fact('files', analyzed.length)
        ..fact('hits', store.hits)
        ..fact('misses', store.misses)
        ..fact('puts', store.puts);
    }
    if (findings == null) return _failed;
    if (keep != null && store != null) {
      keep((
        collection: collection,
        context: context,
        provider: boundedProvider,
        contents: contents,
        store: store,
        requirements: requirements,
        analyzed: analyzed,
        roots: projectStagedRoots(project),
        prepared: prepared,
        byFile: byFile,
      ));
      kept = true;
    }
    return reportAnalyzeFindings(
      stamp: stamp,
      findings: findings,
      fatalInfos: fatalInfos,
      baseline: prepared.baseline,
      outSink: outSink,
    );
  } finally {
    if (!kept) {
      await disposeContextCollection(collection);
      cache.timing?.lap('dispose');
    }
  }
}

/// The salt of an analyze request's store entries (see [requestSalt]); with
/// [summaryDigests] false, of the entries the analyzer checks against the
/// manifests of the summaries' libraries, which outlive a dependency's edit.
String _analyzeSalt(
  AnalyzerArgs args,
  String project,
  Map<String, Uint8List> inputDigests, {
  required bool fine,
  bool summaryDigests = true,
}) =>
    requestSalt(
      sdkPath: p.normalize(p.absolute(args.single('sdk'))),
      sdkSummaryPath: _absNorm(args.single('sdk-summary')),
      summaryPaths: [
        for (final s in args.all('summary')) p.normalize(p.absolute(s)),
      ],
      packageConfigPath: p.normalize(p.join(project, _packageConfig)),
      inputDigests: inputDigests,
      summaryDigests: summaryDigests,
    ) +
    // Entries written with fine-grained dependencies carry the requirements
    // they were checked against; kept apart.
    (fine ? '/fine' : '');

/// What an analyze request opened, for a session to keep.
typedef _Opened = ({
  AnalysisContextCollectionImpl collection,
  DriverBasedAnalysisContext context,
  BoundedResourceProvider provider,
  FileContentCache contents,
  SaltedByteStore store,
  LibraryRequirements? requirements,
  List<String> analyzed,
  List<String> roots,
  _Prepared prepared,
  Map<String, List<AnalysisFinding>> byFile,
});

/// What an analyze session is opened with: a request of the same is
/// answered from it. Compared as is, since hashing a 20,000-file layout
/// manifest costs more than comparing it.
final class _AnalyzeKey {
  _AnalyzeKey(this.cwd, this.args, this.manifest);

  final String cwd;
  final List<String> args;
  final String manifest;

  bool matches(_AnalyzeKey other) =>
      cwd == other.cwd &&
      manifest == other.manifest &&
      _sameStrings(args, other.args);
}

/// An analyze request's laid-out project with its context left open, for
/// the next request of the same target (see `analysis_cache.dart`).
final class _AnalyzeSession implements AnalysisSession {
  _AnalyzeSession({
    required this.key,
    required this.project,
    required this.opened,
    required this.digests,
    required this.staged,
    required this.linked,
    required this.bundleUris,
    required this.libraryDigests,
  });

  /// The arguments (but the stamp), the layout manifest and the working
  /// directory the session was opened with.
  final _AnalyzeKey key;

  /// Where the session laid the project out.
  final String project;
  final _Opened opened;

  /// The digest of every input of the request that opened it, or of the
  /// last request it answered.
  Map<String, Uint8List> digests;

  /// The staged Dart files linked to each input, by normalized input path.
  final Map<String, List<String>> staged;

  /// Every input the laid-out tree links to, by normalized path.
  final Set<String> linked;

  /// The library and part URIs of each `--summary` bundle the context
  /// read, by normalized path (see [_summaryBundleUris]).
  final Map<String, List<String>> bundleUris;

  /// The digests of the bundles' libraries, as the context last read them.
  _LibraryDigests libraryDigests;

  /// The `--summary` bundles that changed since the context was opened,
  /// by normalized path: its driver keeps the ones it read, and every
  /// library context it makes is given these in their place.
  final Map<String, Uint8List> swapped = {};

  /// The library context last given [swapped]; one the driver made since
  /// has the bundles it was opened with.
  LibraryContext? swappedInto;

  /// The guard's findings, by staged file, for the files that have any.
  final Map<String, List<String>> violations = {};

  /// The files an edit since the findings were last collected may have
  /// changed the findings of: until they are, the analyzer is asked again.
  final Set<String> dirty = {};

  @override
  int get files => opened.analyzed.length;

  @override
  Future<void> dispose() async {
    await disposeContextCollection(opened.collection);
    removeLayout(project);
  }

  /// The staged Dart inputs whose digest differs from [now], and whether an
  /// input the tree does not link changed too (a summary: the tree, its
  /// guard findings and its file list still hold, the context does not);
  /// else why the session cannot answer at all.
  ({List<String>? changed, bool relink, String? why}) changedInputs(
    Map<String, Uint8List> now,
    String? baseline,
  ) {
    if (now.length != digests.length) {
      return (changed: null, relink: false, why: 'inputs');
    }
    final changed = <String>[];
    String? relinkBy;
    for (final MapEntry<String, Uint8List> e in now.entries) {
      final Uint8List? was = digests[e.key];
      if (was == null) return (changed: null, relink: false, why: 'inputs');
      if (_sameDigest(was, e.value)) continue;
      if (e.key == baseline) continue;
      if (e.key.endsWith('.dart') && staged.containsKey(e.key)) {
        changed.add(e.key);
      } else if (linked.contains(e.key)) {
        return (
          changed: null,
          relink: false,
          why: 'changed:${p.basename(e.key)}',
        );
      } else {
        relinkBy ??= p.basename(e.key);
      }
    }
    return (
      changed: changed,
      relink: relinkBy != null,
      why: relinkBy == null ? null : 'changed:$relinkBy',
    );
  }
}

bool _sameDigest(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Answers an `analyze` request that lays out its project from a session,
/// opening one when none can answer it. Null when the request cannot use a
/// session (no layout, or an input without a digest): the caller runs it
/// as before.
///
/// The session lays the project out in a directory of its own, so nothing
/// is left in the action's output directory; printed paths are mapped back
/// to the request's project.
Future<int?> _analyzeInSession(
  List<String> args, {
  required AnalysisSessions sessions,
  required StringSink outSink,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
}) async {
  final Map<String, Uint8List> digests = cache.inputDigests;
  if (digests.isEmpty || digests.values.any((d) => d.isEmpty)) return null;
  if (digests.length < sessions.minFiles) return null;
  final int layoutAt = args.indexOf(layoutFlag);
  final int projectAt = args.indexOf('--project');
  if (layoutAt < 0 || layoutAt + 1 >= args.length) return null;
  if (projectAt < 0 || projectAt + 1 >= args.length) return null;
  final String manifestText;
  try {
    manifestText = File(args[layoutAt + 1]).readAsStringSync();
  } on FileSystemException {
    return null;
  }
  final String project = _absNorm(args[projectAt + 1]);
  final String sessionProject = sessions.projectDir(project);
  final sessionArgs = <String>[
    for (var i = 0; i < args.length; i++)
      if (i == projectAt + 1)
        sessionProject
      else if (i != layoutAt && i != layoutAt + 1)
        args[i],
  ];
  final AnalyzerArgs parsed;
  try {
    parsed = AnalyzerArgs.parse(sessionArgs.sublist(1));
  } on AnalyzerUsageException {
    return null;
  }
  final key = _AnalyzeKey(Directory.current.path, [
    for (var i = 0; i < sessionArgs.length; i++)
      if (!(i > 0 && sessionArgs[i - 1] == '--stamp') &&
          sessionArgs[i] != '--stamp' &&
          !sessionArgs[i].startsWith('--stamp='))
        sessionArgs[i],
  ], manifestText);
  final String? baseline = switch (parsed.optional('baseline')) {
    final String path => _absNorm(path),
    null => null,
  };
  // Printed paths name the request's project, not the session's.
  final String from = p.dirname(sessionProject);
  final String to = p.dirname(project);
  final out = StringBuffer();
  final err = StringBuffer();
  try {
    final session = sessions.take(project) as _AnalyzeSession?;
    if (session != null) {
      final ({List<String>? changed, bool relink, String? why}) check =
          session.key.matches(key)
          ? session.changedInputs(digests, baseline)
          : (changed: null, relink: false, why: 'key');
      final List<String>? changed = check.changed;
      if (changed == null) cache.timing?.fact('reopen', check.why!);
      var swapped = false;
      if (changed != null && check.relink) {
        try {
          swapped = _swapSummaries(
            session,
            digests,
            baseline,
            parsed,
            cache.timing,
          );
        } on Object catch (e) {
          // Failed part way, it may have left the driver half changed.
          cache.timing?.fact('reopen', 'swap:${e.runtimeType}');
          await session.dispose();
          return await _openSession(
            parsed,
            key: key,
            manifestText: manifestText,
            sessionProject: sessionProject,
            requestProject: project,
            sessions: sessions,
            outSink: out,
            errSink: err,
            resourceProvider: resourceProvider,
            cache: cache,
          );
        }
      }
      if (swapped) {
        cache.timing?.fact('swap', check.why!);
        final int? code = await _answerFromSession(
          session,
          changed!,
          parsed,
          sessions: sessions,
          requestProject: project,
          digests: digests,
          outSink: out,
          errSink: err,
          timing: cache.timing,
          reloadAll: true,
        );
        if (code != null) return code;
        out.clear();
        err.clear();
        cache.timing?.fact('reopen', 'stale');
        return await _openSession(
          parsed,
          key: key,
          manifestText: manifestText,
          sessionProject: sessionProject,
          requestProject: project,
          sessions: sessions,
          outSink: out,
          errSink: err,
          resourceProvider: resourceProvider,
          cache: cache,
        );
      }
      if (changed != null && check.relink) {
        cache.timing?.fact('relink', check.why!);
        return await _relinkSession(
          session,
          changed,
          parsed,
          sessions: sessions,
          requestProject: project,
          outSink: out,
          errSink: err,
          resourceProvider: resourceProvider,
          cache: cache,
        );
      }
      if (changed != null) {
        final int? code = await _answerFromSession(
          session,
          changed,
          parsed,
          sessions: sessions,
          requestProject: project,
          digests: digests,
          outSink: out,
          errSink: err,
          timing: cache.timing,
        );
        if (code != null) return code;
        out.clear();
        err.clear();
        cache.timing?.fact('reopen', 'stale');
      } else {
        await session.dispose();
      }
    }
    return await _openSession(
      parsed,
      key: key,
      manifestText: manifestText,
      sessionProject: sessionProject,
      requestProject: project,
      sessions: sessions,
      outSink: out,
      errSink: err,
      resourceProvider: resourceProvider,
      cache: cache,
    );
  } finally {
    // Guard findings spell paths with `/` on every platform.
    String requestPaths(String text) => text
        .replaceAll(from, to)
        .replaceAll(from.replaceAll(r'\', '/'), to.replaceAll(r'\', '/'));
    outSink.write(requestPaths(out.toString()));
    errSink.write(requestPaths(err.toString()));
  }
}

/// Lays the project out in [sessionProject], analyzes it as a request with
/// no session would, and keeps it open when that ran to the findings.
Future<int> _openSession(
  AnalyzerArgs parsed, {
  required _AnalyzeKey key,
  required String manifestText,
  required String sessionProject,
  required String requestProject,
  required AnalysisSessions sessions,
  required StringSink outSink,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
}) async {
  removeLayout(sessionProject);
  try {
    layOutProject(LayoutManifest.parse(manifestText), sessionProject);
  } on LayoutException catch (e) {
    removeLayout(sessionProject);
    errSink.writeln(e.message);
    return _failed;
  }
  cache.timing?.lap('layout');
  _Opened? opened;
  final int code;
  try {
    code = await _analyze(
      parsed,
      outSink: outSink,
      errSink: errSink,
      resourceProvider: resourceProvider,
      cache: cache,
      keep: (o) => opened = o,
    );
  } finally {
    if (opened == null) removeLayout(sessionProject);
  }
  final kept = opened;
  if (kept == null) return code;
  final staged = <String, List<String>>{};
  final linked = <String>{};
  for (final String root in kept.roots) {
    final dir = Directory(root);
    if (!dir.existsSync()) continue;
    for (final FileSystemEntity e in dir.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (e is! Link) continue;
      final String target = _absNorm(e.targetSync());
      linked.add(target);
      if (e.path.endsWith('.dart')) (staged[target] ??= []).add(e.path);
    }
  }
  await sessions.put(
    requestProject,
    _AnalyzeSession(
      key: key,
      project: sessionProject,
      opened: kept,
      digests: cache.inputDigests,
      staged: staged,
      linked: linked,
      bundleUris: _summaryBundleUris(parsed, kept.provider),
      libraryDigests: _sessionLibraryDigests(parsed, kept),
    ),
  );
  cache.timing?.fact('session', 'new');
  return code;
}

/// Answers a request whose dependency summaries changed from [session]'s
/// laid-out tree, guard findings and file list, in a new analysis context:
/// the summaries are read when a context opens.
Future<int> _relinkSession(
  _AnalyzeSession session,
  List<String> changed,
  AnalyzerArgs parsed, {
  required AnalysisSessions sessions,
  required String requestProject,
  required StringSink outSink,
  required StringSink errSink,
  required fs.ResourceProvider resourceProvider,
  required _RequestCache cache,
}) async {
  await disposeContextCollection(session.opened.collection);
  _Opened? opened;
  try {
    _recheckGuard(session, changed);
    if (session.violations.isNotEmpty) {
      _writeViolations(session, errSink);
      return _failed;
    }
    final _BaselineRead baseline = _readBaseline(parsed, errSink: errSink);
    if (baseline.failed) return _failed;
    final _Prepared was = session.opened.prepared;
    final FileContentCache contents = session.opened.contents;
    for (final input in changed) {
      session.staged[input]?.map(p.normalize).forEach(contents.invalidate);
    }
    cache.timing?.lap('session');
    final int code = await _analyze(
      parsed,
      outSink: outSink,
      errSink: errSink,
      resourceProvider: resourceProvider,
      cache: cache,
      known: (
        project: was.project,
        stamp: parsed.single('stamp'),
        fatalInfos: parsed.flag('fatal-infos'),
        explicitSources: was.explicitSources,
        allowedSrcPaths: was.allowedSrcPaths,
        baseline: baseline.value,
      ),
      knownAnalyzed: session.opened.analyzed,
      knownContents: contents,
      // A relink's request has the session's arguments, so its bounds: built
      // anew they cost 0.13 s at 20,000 files.
      knownProvider: session.opened.provider,
      keep: (o) => opened = o,
    );
    final kept = opened;
    if (kept != null) {
      await sessions.put(
        requestProject,
        _AnalyzeSession(
          key: session.key,
          project: session.project,
          opened: kept,
          digests: cache.inputDigests,
          staged: session.staged,
          linked: session.linked,
          bundleUris: _summaryBundleUris(parsed, kept.provider),
          libraryDigests: _sessionLibraryDigests(parsed, kept),
        ),
      );
      cache.timing?.fact('session', 'relinked');
    }
    return code;
  } finally {
    if (opened == null) removeLayout(session.project);
  }
}

/// The library and part URIs of each of [args]' `--summary` bundles, by
/// normalized path, as [provider] reads them; a bundle it cannot read is
/// left out, and never swapped.
Map<String, List<String>> _summaryBundleUris(
  AnalyzerArgs args,
  fs.ResourceProvider provider,
) {
  final uris = <String, List<String>>{};
  for (final String s in args.all('summary')) {
    final String path = _absNorm(s);
    try {
      uris[path] = _bundleUris(
        PackageBundleReader(provider.getFile(path).readAsBytesSync()),
      );
    } on Object {
      continue;
    }
  }
  return uris;
}

const String _libraryUri = 'library\t';

List<String> _bundleUris(PackageBundleReader bundle) => [
  for (final library in bundle.libraries) ...[
    '$_libraryUri${library.uriStr}',
    for (final unit in library.units) 'unit\t${unit.uriStr}',
  ],
];

/// Gives [session]'s driver the `--summary` bundles that changed since it
/// last answered in a new library context, keeping its files, their
/// parsed units and library cycles, which no summary changes: true when
/// only those bundles and staged Dart files changed, and each bundle has
/// the library and part URIs the driver knows it by. Else a new context
/// must be opened on the tree, and nothing changed.
bool _swapSummaries(
  _AnalyzeSession session,
  Map<String, Uint8List> now,
  String? baseline,
  AnalyzerArgs parsed,
  WorkerTiming? timing,
) {
  final bundles = <String, Uint8List>{};
  for (final MapEntry<String, Uint8List> e in now.entries) {
    final Uint8List? was = session.digests[e.key];
    if (was == null) return false;
    if (_sameDigest(was, e.value) ||
        e.key == baseline ||
        session.staged.containsKey(e.key)) {
      continue;
    }
    final List<String>? uris = session.bundleUris[e.key];
    if (uris == null) {
      if (session.libraryDigests.files.containsKey(e.key)) continue;
      return false;
    }
    final Uint8List bytes;
    try {
      bytes = session.opened.provider.getFile(e.key).readAsBytesSync();
    } on Object {
      return false;
    }
    final List<String> read = _bundleUris(PackageBundleReader(bytes));
    if (read.length != uris.length) return false;
    for (var i = 0; i < read.length; i++) {
      if (read[i] != uris[i]) return false;
    }
    bundles[e.key] = bytes;
  }
  if (bundles.isEmpty) return false;
  final AnalysisDriver driver = session.opened.context.driver;
  session.swapped.addAll(bundles);
  session.opened.store.resalt(
    _analyzeSalt(
      parsed,
      session.opened.prepared.project,
      now,
      fine: driver.withFineDependencies,
    ),
  );
  driver.clearLibraryContext();
  final LibraryContext context = driver.libraryContext;
  final LinkedElementFactory factory = context.elementFactory;
  // Nothing is loaded yet: the new readers replace the old by URI.
  for (final Uint8List bytes in session.swapped.values) {
    factory.addBundle(
      BundleReader(
        elementFactory: factory,
        resolutionBytes: PackageBundleReader(bytes).resolutionBytes,
        unitsInformativeBytes: {},
        libraryManifests: {},
      ),
    );
  }
  session.swappedInto = context;
  _indexClassHierarchy(driver);
  if (driver.withFineDependencies) {
    timing?.lap('swap');
    final Set<Uri> changed = _changedLibraries(session, bundles.keys, now);
    _ensureBundleManifests(driver, changed: changed);
    timing
      ?..lap('manifests')
      ..fact('changed_libs', changed.length)
      ..fact('built_manifests', bundleManifestsOf[driver]!.lastBuilt);
  }
  return true;
}

/// The libraries of the swapped [bundles] whose own declarations may differ
/// from those [session] last read: all those whose digest (see
/// [libraryDigests]) is another, or not known before or after.
Set<Uri> _changedLibraries(
  _AnalyzeSession session,
  Iterable<String> bundles,
  Map<String, Uint8List> now,
) {
  final _LibraryDigests was = session.libraryDigests;
  final _LibraryDigests digests = _readLibraryDigests(
    was.files.keys,
    known: {
      for (final MapEntry(key: path, value: lines) in was.files.entries)
        if (now[path] != null &&
            _sameDigest(session.digests[path]!, now[path]!))
          path: lines,
    },
  );
  session.libraryDigests = digests;
  return {
    for (final path in bundles)
      for (final String uri in session.bundleUris[path]!)
        if (uri.startsWith(_libraryUri))
          if (uri.substring(_libraryUri.length) case final String library)
            if (digests.of[library] == null ||
                digests.of[library] != was.of[library])
              Uri.parse(library),
  };
}

/// The digest of each library of the dependency summaries that have a
/// digest file, and the same by that file's normalized path.
typedef _LibraryDigests = ({
  Map<String, String> of,
  Map<String, Map<String, String>> files,
});

/// The digests of [args]' `--summary-digest` files, which only fine-grained
/// dependencies read.
_LibraryDigests _sessionLibraryDigests(AnalyzerArgs args, _Opened opened) =>
    _readLibraryDigests([
      if (opened.context.driver.withFineDependencies)
        for (final String path in args.all('summary-digest')) _absNorm(path),
    ]);

/// Reads the digest files at [paths], but those [known] already.
_LibraryDigests _readLibraryDigests(
  Iterable<String> paths, {
  Map<String, Map<String, String>> known = const {},
}) {
  final files = <String, Map<String, String>>{};
  for (final path in paths) {
    files[path] = known[path] ?? _parseLibraryDigests(path);
  }
  return (
    of: {for (final Map<String, String> digests in files.values) ...digests},
    files: files,
  );
}

Map<String, String> _parseLibraryDigests(String path) {
  final digests = <String, String>{};
  final String text;
  try {
    text = File(path).readAsStringSync();
  } on Object {
    // Its libraries have no known digest, so they count as changed.
    return digests;
  }
  for (final String line in const LineSplitter().convert(text)) {
    final int tab = line.indexOf('\t');
    if (tab > 0) digests[line.substring(0, tab)] = line.substring(tab + 1);
  }
  return digests;
}

/// Called in a session's answer before it checks for a library context
/// the driver made during the request; tests make one.
void Function(AnalysisDriver driver)? beforeSwapCheckForTesting;

/// Tells [session]'s guard findings about the staged files of the [changed]
/// inputs.
void _recheckGuard(_AnalyzeSession session, List<String> changed) {
  for (final input in changed) {
    for (final String path in session.staged[input]!) {
      // Spelled as readStagedDartSources spells it for a run without a
      // session: with `/` on Windows too.
      final String spelled = path.replaceAll(r'\', '/');
      final List<String> found = stagedDirectiveViolationsIn(
        {
          spelled: utf8.decode(
            File(path).readAsBytesSync(),
            allowMalformed: true,
          ),
        },
        session.opened.roots,
        tool: 'analyzer_summary',
        requireTargetsExist: false,
      );
      if (found.isEmpty) {
        session.violations.remove(spelled);
      } else {
        session.violations[spelled] = found;
      }
    }
  }
}

/// Prints [session]'s guard findings in path order, as the guard does.
void _writeViolations(_AnalyzeSession session, StringSink errSink) {
  for (final String path in session.violations.keys.toList()..sort()) {
    session.violations[path]!.forEach(errSink.writeln);
  }
}

/// Answers a request from [session], after telling its analyzer that the
/// staged files of the [changed] inputs changed and checking them again.
///
/// With [reloadAll], after [_swapSummaries] gave the driver a new library
/// context: every library is loaded and checked again. Null, having
/// written nothing and dropped the session, when the driver made a library
/// context of its own during the request: it read the bundles the context
/// was opened with, not [_AnalyzeSession.swapped].
Future<int?> _answerFromSession(
  _AnalyzeSession session,
  List<String> changed,
  AnalyzerArgs parsed, {
  required AnalysisSessions sessions,
  required String requestProject,
  required Map<String, Uint8List> digests,
  required StringSink outSink,
  required StringSink errSink,
  required WorkerTiming? timing,
  bool reloadAll = false,
}) async {
  var keep = false;
  try {
    final _Opened o = session.opened;
    final AnalysisDriver driver = o.context.driver;
    final List<String> changedFiles = [
      for (final input in changed) ...session.staged[input]!.map(p.normalize),
    ];
    final Map<String, Uint8List?> apiBefore = {
      for (final path in changedFiles)
        path: driver.fsState.getExistingFromPath(path)?.apiSignature,
    };
    changedFiles.forEach(driver.changeFile);
    _recheckGuard(session, changed);
    final List<String> affected = await driver.applyPendingFileChanges();
    // Applying changes gives the element factory a new session.
    _indexClassHierarchy(driver);
    if (driver.withFineDependencies) _ensureBundleManifests(driver);
    session.digests = digests;
    timing
      ?..lap('session')
      ..fact('session', reloadAll ? 'swapped' : 'hit')
      ..fact('changed', changed.length);
    // An API edit unloads every library that depends on it, and they are all
    // linked again: as on a new context, faster before resolving than during.
    // A body edit relinks nothing, so it loads nothing ahead.
    final bool apiChanged = changedFiles.any((path) {
      final Uint8List? before = apiBefore[path];
      return before == null ||
          !_sameDigest(
            before,
            driver.fsState.getFileForPath(path).apiSignature,
          );
    });
    // The analyzer keys a file's diagnostics by its content and the API
    // signatures of its library cycle and their dependencies: an edit that
    // changed no API signature changes the findings of its own libraries'
    // files only.
    final edited = <LibraryFileKind>{
      for (final path in changedFiles)
        if (driver.fsState.getExistingFromPath(path)
            case final FileState file?) ...[
          ?file.kind.library,
          // One may include it without it being its part, then or now.
          for (final FileState other in file.referencingFiles)
            if (_includedBy(other).contains(file)) ?other.kind.library,
        ],
    };
    session.dirty
      ..addAll(changedFiles)
      ..addAll([
        for (final library in edited)
          for (final file in library.files) file.path,
      ]);
    if (o.requirements case final LibraryRequirements requirements?
        when reloadAll || apiChanged) {
      final Set<String> reached = await requirements.reachedBy(
        driver,
        changed: reloadAll ? bundleManifestsOf[driver]!.lastChanged : const {},
        edited: apiChanged ? edited : const {},
      );
      if (!reloadAll) {
        // Those whose requirements are not known are among them, but an edit
        // of a source reaches only the libraries that depend on it.
        final Set<String> dependents = {
          for (final path in affected)
            for (final FileState file
                in driver.fsState
                        .getExistingFromPath(path)
                        ?.kind
                        .library
                        ?.files ??
                    const <FileState>[])
              file.path,
        };
        reached.retainWhere(dependents.contains);
      }
      session.dirty.addAll(reached);
      timing
        ?..lap('load')
        ..fact('checked', requirements.lastChecked)
        ..fact('loaded', requirements.lastLoaded)
        ..fact('affected', session.dirty.length);
    } else if (reloadAll) {
      for (final String path in o.analyzed) {
        if (path.endsWith('.dart')) await driver.getUnitElement(path);
      }
      session.dirty.addAll(o.analyzed);
      timing?.lap('load');
    } else if (apiChanged) {
      session.dirty.addAll(affected);
      final Set<String> analyzed = o.analyzed.toSet();
      for (final path in affected) {
        if (path.endsWith('.dart') && analyzed.contains(path)) {
          await driver.getUnitElement(path);
        }
      }
      timing
        ?..lap('load')
        ..fact('affected', affected.length);
    }
    keep = true;
    if (session.violations.isNotEmpty) {
      _writeViolations(session, errSink);
      return _failed;
    }
    final _BaselineRead baseline = _readBaseline(parsed, errSink: errSink);
    if (baseline.failed) return _failed;
    o.store
      ..hits = 0
      ..misses = 0
      ..puts = 0;
    // A library no edit reached has the findings it had: the analyzer would
    // read the same ones back under the same keys. So has a part of it.
    var reused = 0;
    final List<AnalysisFinding>? findings = await _collectAnalyzeFindings(
      project: session.project,
      context: o.context,
      analyzed: o.analyzed,
      boundedProvider: o.provider,
      errSink: errSink,
      byFile: o.byFile,
      store: o.store,
      requirements: o.requirements,
      reuse: (String path) {
        if (session.dirty.contains(path) ||
            !path.endsWith('.dart') ||
            !o.byFile.containsKey(path)) {
          return false;
        }
        final LibraryFileKind? library = driver.fsState
            .getExistingFromPath(path)
            ?.kind
            .library;
        if (library == null || session.dirty.contains(library.file.path)) {
          return false;
        }
        reused++;
        return true;
      },
    );
    beforeSwapCheckForTesting?.call(driver);
    if (session.swapped.isNotEmpty &&
        !identical(driver.libraryContext, session.swappedInto)) {
      keep = false;
      return null;
    }
    if (findings != null) session.dirty.clear();
    timing
      ?..lap('analyze')
      ..fact('mode', 'analyze')
      ..fact('files', o.analyzed.length)
      ..fact('reused', reused)
      ..fact('hits', o.store.hits)
      ..fact('misses', o.store.misses)
      ..fact('puts', o.store.puts);
    if (findings == null) {
      keep = false;
      return _failed;
    }
    return reportAnalyzeFindings(
      stamp: parsed.single('stamp'),
      findings: findings,
      fatalInfos: parsed.flag('fatal-infos'),
      baseline: baseline.value,
      outSink: outSink,
    );
  } finally {
    if (keep) {
      await sessions.put(requestProject, session);
    } else {
      await session.dispose();
    }
  }
}

/// The analysis context collection for a staged project, with the
/// file-aware summary resolver installed.
AnalysisContextCollectionImpl _openAnalyzeCollection({
  required BoundedResourceProvider boundedProvider,
  required String project,
  required String sdkPath,
  required String sdkSummaryPath,
  required String packagesPath,
  required List<String> summaryPaths,
  ByteStore? byteStore,
  FileContentCache? fileContentCache,
  bool fineDependencies = false,
}) {
  final collection = AnalysisContextCollectionImpl(
    byteStore: byteStore,
    fileContentCache: fileContentCache,
    resourceProvider: boundedProvider,
    includedPaths: [project],
    sdkPath: sdkPath,
    sdkSummaryPath: sdkSummaryPath,
    packageConfigFile: packagesPath,
    librarySummaryPaths: summaryPaths,
    withFineDependencies: fineDependencies,
  );
  _installFileAwareSummaryResolver(collection, boundedProvider.pathContext);
  for (final DriverBasedAnalysisContext context in collection.contexts) {
    _indexClassHierarchy(context.driver);
  }
  if (fineDependencies) {
    final List<Uri> uris = _bundleLibraryUris([
      sdkSummaryPath,
      ...summaryPaths,
    ]);
    for (final DriverBasedAnalysisContext context in collection.contexts) {
      bundleManifestsOf[context.driver] = BundleManifests(
        uris: uris,
        store: byteStore,
      );
      _ensureBundleManifests(context.driver);
    }
  }
  return collection;
}

List<Uri> _bundleLibraryUris(List<String> paths) => [
  for (final String path in paths)
    for (final library in PackageBundleReader(
      File(path).readAsBytesSync(),
    ).libraries)
      Uri.parse(library.uriStr),
];

/// Gives the libraries [driver] reads from summary bundles (the SDK's and
/// the dependencies') their API manifests, unless its library context has
/// them: one the driver makes anew has none, so every request in a session
/// asks again. [changed] are those whose own declarations may have changed.
void _ensureBundleManifests(
  AnalysisDriver driver, {
  Set<Uri> changed = const {},
}) => bundleManifestsOf[driver]!.attach(
  driver.libraryContext.elementFactory,
  changed: changed,
);

/// Gives [driver]'s element factory a class hierarchy kept by library.
///
/// The linker forgets a library's class hierarchies after linking each
/// cycle (`LibraryBuilder.setDefaultSupertypes`), and the analyzer's
/// [ClassHierarchy] does it by walking every class it holds. With
/// fine-grained dependencies building each cycle's manifest walks the
/// hierarchy of every class it declares, so it holds every class linked so
/// far, and linking 20,000 libraries took 6.9 s of walks.
void _indexClassHierarchy(AnalysisDriver driver) {
  if (!classHierarchyByLibrary) return;
  final AnalysisSessionImpl session =
      driver.libraryContext.elementFactory.analysisSession;
  if (session.classHierarchy is! _IndexedClassHierarchy) {
    session.classHierarchy = _IndexedClassHierarchy();
  }
}

/// Whether drivers get a class hierarchy kept by library; tests turn it off
/// to compare with the analyzer's.
bool classHierarchyByLibrary = true;

/// A [ClassHierarchy] that keeps each library's classes in one of its own,
/// so forgetting a library costs its classes, not every class held.
///
/// Each library's own computes its classes' hierarchies as the analyzer's
/// does, asking this one for those of their supertypes, so every class's
/// hierarchy is computed and kept once, in its library's, as in a single
/// [ClassHierarchy]; forgetting a library forgets exactly its classes'.
final class _IndexedClassHierarchy extends ClassHierarchy {
  final Map<Uri, _LibraryClassHierarchy> _byLibrary = {};

  _LibraryClassHierarchy _of(InterfaceElementImpl element) {
    final Uri uri = element.library.uri;
    return _byLibrary[uri] ??= _LibraryClassHierarchy(this, uri);
  }

  @override
  List<ClassHierarchyError> errors(InterfaceElementImpl element) =>
      _of(element).errors(element);

  @override
  List<InterfaceTypeImpl> implementedInterfaces(InterfaceElementImpl element) =>
      _of(element).implementedInterfaces(element);

  @override
  void remove(InterfaceElementImpl element) {
    final _LibraryClassHierarchy? library = _byLibrary[element.library.uri];
    if (library == null) {
      element.resetCachedAllSupertypes();
    } else {
      library.remove(element);
    }
  }

  @override
  void removeOfLibraries(Set<Uri> uriSet) {
    for (final uri in uriSet) {
      _byLibrary.remove(uri)?.removeOfLibraries({uri});
    }
  }
}

/// The classes of one library of an [_IndexedClassHierarchy].
final class _LibraryClassHierarchy extends ClassHierarchy {
  _LibraryClassHierarchy(this._index, this._uri);

  final _IndexedClassHierarchy _index;
  final Uri _uri;

  // The analyzer's asks here for the hierarchies of its classes' supertypes.
  @override
  List<InterfaceTypeImpl> implementedInterfaces(InterfaceElementImpl element) =>
      element.library.uri == _uri
      ? super.implementedInterfaces(element)
      : _index.implementedInterfaces(element);
}

/// The manifests of the bundle libraries of each driver with fine-grained
/// dependencies.
final Expando<BundleManifests> bundleManifestsOf = Expando<BundleManifests>(
  'bundle manifests',
);

/// What an analyze request checks: the staged project and its settings.
typedef _Prepared = ({
  String project,
  String stamp,
  bool fatalInfos,
  List<String> explicitSources,
  Set<String>? allowedSrcPaths,
  AnalysisBaseline? baseline,
});

/// `p.normalize(p.absolute(path))` with [cwd] as `p.current`, without the
/// cost of either for what Bazel sends: a relative path of plain segments.
/// A worker turns every input path of every request into one, and a
/// 20,000-file package has 20,000 of them.
String absoluteInputPath(String path, String cwd) {
  if (p.style != p.Style.posix ||
      path.isEmpty ||
      path.startsWith('./') ||
      path.startsWith('../') ||
      path == '.' ||
      path == '..' ||
      path.endsWith('/') ||
      path.endsWith('/.') ||
      path.endsWith('/..') ||
      path.contains('//') ||
      path.contains('/./') ||
      path.contains('/../')) {
    final ctx = p.Context(current: cwd);
    return ctx.normalize(ctx.absolute(path));
  }
  if (path.startsWith('/')) return path;
  return cwd == '/' ? '/$path' : '$cwd/$path';
}

/// A path made absolute and normalized.
String _absNorm(String path) => absoluteInputPath(path, _cwd);

/// `p.current`, read once per request: reading it costs a `getcwd` and a
/// URI parse, and a 20,000-file request makes 20,000 paths absolute.
String get _cwd => _requestCwd ??= p.current;
String? _requestCwd;

/// The staged project an analyze request checks, after pruning and guarding.
///
/// Returns null after reporting staged sources that read off-host.
_Prepared? _prepareProject(AnalyzerArgs args, {required StringSink errSink}) {
  final String project = p.normalize(p.absolute(args.single('project')));
  final explicitSources = <String>[
    for (final s in args.all('source')) resolveProjectSource(project, s),
  ];
  final _BaselineRead baseline = _readBaseline(args, errSink: errSink);
  if (baseline.failed) return null;
  final Set<String>? allowedSrcPaths =
      pruneStagedSrcFiles(project) ??
      explicitAllowedSources(args.all('summary'), explicitSources);
  // No staged source may read the host (see `_summarize`): the default
  // summary-mode analysis never ran the directive guard, so a climbing
  // relative import reached undeclared host files wherever the analyzer
  // resolved against the real filesystem. Refuse before analyzing, through
  // the one shared staged-source check. Missing staged files stay allowed:
  // dependency sources arrive through summaries, so a relative target with
  // no staged file resolves against a declared summary (or fails with
  // `uri_does_not_exist` — both closed).
  final List<String> stagedViolations = findStagedDirectiveViolations(
    projectStagedRoots(project),
    tool: 'analyzer_summary',
    requireTargetsExist: false,
  );
  if (stagedViolations.isNotEmpty) {
    stagedViolations.forEach(errSink.writeln);
    return null;
  }
  return (
    project: project,
    stamp: args.single('stamp'),
    fatalInfos: args.flag('fatal-infos'),
    explicitSources: explicitSources,
    allowedSrcPaths: allowedSrcPaths,
    baseline: baseline.value,
  );
}

/// A `--baseline` read: the parsed baseline and whether the read failed.
typedef _BaselineRead = ({AnalysisBaseline? value, bool failed});

/// Reads the optional `--baseline` file, reporting a missing or malformed one.
_BaselineRead _readBaseline(AnalyzerArgs args, {required StringSink errSink}) {
  final String? path = args.optional('baseline');
  if (path == null) return (value: null, failed: false);
  final file = File(path);
  if (!file.existsSync()) {
    errSink.writeln('analyzer_summary: missing baseline file $path');
    return (value: null, failed: true);
  }
  try {
    return (
      value: AnalysisBaseline.parse(file.readAsStringSync(), source: path),
      failed: false,
    );
  } on BaselineException catch (e) {
    errSink.writeln('analyzer_summary: $e');
    return (value: null, failed: true);
  }
}

/// The staged sources one analyze request expects to find analyzed.
typedef _ExpectedSources = ({
  String project,
  DriverBasedAnalysisContext context,
  List<String> analyzed,
  List<String> explicitSources,
  Set<String>? allowedSrcPaths,
  String srcRoot,
});

/// Refuses expected sources that are unlisted, missing, or unanalyzed.
bool _checkExpectedSources(
  _ExpectedSources sources, {
  required StringSink errSink,
}) {
  final Set<String>? allowedSrcPaths = sources.allowedSrcPaths;
  final Set<String> analyzedSet = sources.analyzed.toSet();
  final expectedDartFiles = <String>{
    for (final s in sources.explicitSources)
      if (s.endsWith('.dart')) s,
    if (allowedSrcPaths != null)
      for (final s in allowedSrcPaths)
        if (s.endsWith('.dart')) s,
  };
  for (final String expected in sources.explicitSources) {
    if (allowedSrcPaths != null &&
        p.isWithin(sources.srcRoot, expected) &&
        !allowedSrcPaths.contains(expected)) {
      errSink.writeln(
        'analyzer_summary: source not listed in src_manifest.txt: $expected',
      );
      return false;
    }
  }
  for (final expected in expectedDartFiles) {
    if (!FileSystemEntity.isFileSync(expected)) {
      errSink.writeln(
        'analyzer_summary: expected source does not exist: $expected',
      );
      return false;
    }
    if (!p.isWithin(sources.project, expected) ||
        (sources.context.contextRoot.isAnalyzed(expected) &&
            !analyzedSet.contains(expected))) {
      errSink.writeln(
        'analyzer_summary: expected source was not analyzed: $expected',
      );
      return false;
    }
  }
  if (!sources.analyzed.any((path) => path.endsWith('.dart'))) {
    errSink.writeln(
      'analyzer_summary: no Dart files were analyzed in ${sources.project}',
    );
    return false;
  }
  return true;
}

/// The files [file] includes with a `part`, parts of its library or not.
Iterable<FileState> _includedBy(FileState file) => file.kind.partIncludes
    .whereType<PartIncludeWithFile>()
    .map((include) => include.includedFile);

/// The diagnostics of every analyzed file, most severe first.
///
/// Returns null after reporting a file the driver cannot analyze.
Future<List<AnalysisFinding>?> _collectAnalyzeFindings({
  required String project,
  required DriverBasedAnalysisContext context,
  required List<String> analyzed,
  required BoundedResourceProvider boundedProvider,
  required StringSink errSink,
  Map<String, List<AnalysisFinding>>? byFile,
  bool Function(String path)? reuse,
  SaltedByteStore? store,
  LibraryRequirements? requirements,
}) async {
  final AnalysisDriver driver = context.driver;
  final findings = <AnalysisFinding>[];
  for (final path in analyzed) {
    if (reuse != null && reuse(path)) {
      final List<AnalysisFinding>? kept = byFile?[path];
      if (kept != null) {
        findings.addAll(kept);
        continue;
      }
    }
    final int from = findings.length;
    final AnalysisOptions options = context.getAnalysisOptionsForFile(
      boundedProvider.getFile(path),
    );
    if (p.basename(path) == _optionsBasename) {
      findings.addAll(
        _optionsFindings(project, driver, path, options, boundedProvider),
      );
      byFile?[path] = findings.sublist(from);
      continue;
    }
    if (store != null) {
      final LibraryFileKind? library = driver.fsState
          .getFileForPath(path)
          .kind
          .library;
      store.library = library == null
          ? ''
          : librarySalt([
              for (final file in {
                ...library.files,
                for (final file in library.files) ..._includedBy(file),
              })
                (file.path, file.contentHash),
            ]);
    }
    final SomeErrorsResult result = requirements == null
        ? await driver.getErrors(path)
        : await requirements.diagnosticsOf(
            path,
            driver,
            () => driver.getErrors(path),
          );
    if (result is! ErrorsResult) {
      errSink.writeln(
        'analyzer_summary: cannot analyze $path (${result.runtimeType})',
      );
      return null;
    }
    for (final Diagnostic d in result.diagnostics) {
      findings.add(_finding(project, path, result.lineInfo, options, d));
    }
    byFile?[path] = findings.sublist(from);
  }
  store?.library = '';
  // Printed as `dart analyze` prints them: most severe first, then by file
  // and position.
  findings.sort();
  return findings;
}

/// Prints the findings and writes the stamp, returning the exit code.
int reportAnalyzeFindings({
  required String stamp,
  required List<AnalysisFinding> findings,
  required bool fatalInfos,
  required StringSink outSink,
  AnalysisBaseline? baseline,
}) {
  final List<AnalysisFinding> shown = [
    for (final f in findings)
      if (f.level != null) f,
  ];
  final BaselineReport? report = _baselineReport(shown, baseline);
  if (shown.isNotEmpty) _writeAnalyzeFindings(outSink, shown, report);
  if (_findingsFail(shown, fatalInfos, report)) {
    return _failed;
  }
  File(stamp).writeAsStringSync('analyzed\n');
  return 0;
}

/// The baseline groups of [findings], or null when no baseline is set.
BaselineReport? _baselineReport(
  List<AnalysisFinding> findings,
  AnalysisBaseline? baseline,
) {
  if (baseline == null) return null;
  return BaselineReport.of([
    for (final f in findings)
      BaselineDiagnostic(
        path: f.path,
        code: f.code,
        level: f.level!.name,
        text: f.text,
      ),
  ], baseline);
}

/// Prints [shown], marking baselined groups and naming over-ceiling ones.
void _writeAnalyzeFindings(
  StringSink outSink,
  List<AnalysisFinding> shown,
  BaselineReport? report,
) {
  outSink.writeln();
  for (final f in shown) {
    final BaselineGroup? group = report?.groupFor(f.path, f.code);
    final marker = group != null && group.withinCeiling
        ? ' - ${baselinedMarker(group)}'
        : '';
    outSink.writeln('${f.text}$marker');
  }
  outSink.writeln();
  outSink.writeln(
    shown.length == 1 ? '1 issue found.' : '${shown.length} issues found.',
  );
  if (report != null) {
    for (final BaselineGroup group in report.groups) {
      if (!group.withinCeiling) outSink.writeln(baselineFailureLine(group));
    }
  }
}

/// Whether the shown findings fail, with or without a baseline.
bool _findingsFail(
  List<AnalysisFinding> shown,
  bool fatalInfos,
  BaselineReport? report,
) {
  if (report != null) return !report.passes;
  if (shown.any(
    (f) => f.level == Severity.error || f.level == Severity.warning,
  )) {
    return true;
  }
  return fatalInfos && shown.any((f) => f.level == Severity.info);
}

/// Every Dart file and options file under the project that the analyzer
/// analyzes, sorted. The staged tree's excludes apply, as they do to
/// `dart analyze`.
List<String> _analyzedPaths(
  String project,
  AnalysisContext context, {
  Set<String>? allowedSrcPaths,
}) {
  final String srcDir = p.normalize(p.join(project, 'src'));
  final paths = <String>[];
  for (final FileSystemEntity entity in listTreeSync(
    project,
    followLinks: true,
  )) {
    // Follows links, so a staged file that is a symlink is still a file.
    final String path = p.normalize(entity.absolute.path);
    if (!FileSystemEntity.isFileSync(longPath(path))) continue;
    if (p.split(path).contains('.dart_tool')) continue;
    final String name = p.basename(path);
    if (!name.endsWith('.dart') && name != _optionsBasename) continue;
    if (p.isWithin(srcDir, path)) {
      if (allowedSrcPaths != null && !allowedSrcPaths.contains(path)) {
        continue;
      }
    }
    if (!context.contextRoot.isAnalyzed(path)) continue;
    paths.add(path);
  }
  paths.sort();
  return paths;
}

/// The diagnostics of one options file: the `include:` and lint-name checks
/// the analysis server runs on it, which the driver does not.
List<AnalysisFinding> _optionsFindings(
  String project,
  AnalysisDriver driver,
  String path,
  AnalysisOptions options,
  fs.ResourceProvider resourceProvider,
) {
  final AnalysisOptionsParseResult result = AnalysisOptionsParseSession().parse(
    sourceFactory: driver.sourceFactory,
    contextRoot: resourceProvider.getFolder(project),
    file: resourceProvider.getFile(path),
  );
  final LineInfo lines =
      result.content?.lineInfo ??
      LineInfo.fromContent(File(path).readAsStringSync());
  return [
    for (final d in result.diagnostics)
      _finding(project, path, lines, options, d),
  ];
}

/// One diagnostic as it is printed, at its severity after `analyzer: errors:`.
///
/// The driver reports each diagnostic at its code's own severity and does not
/// apply error processors, so the overrides are applied here. A diagnostic an
/// override sets to `ignore` gets a null level and is not printed. The driver
/// already drops diagnostics suppressed by `// ignore:`.
AnalysisFinding _finding(
  String project,
  String path,
  LineInfo lines,
  AnalysisOptions options,
  Diagnostic d,
) {
  final ErrorProcessor? processor = ErrorProcessor.getProcessor(options, d);
  final Severity? level = processor == null
      ? d.severity
      : switch (processor.severity) {
          DiagnosticSeverity.ERROR => Severity.error,
          DiagnosticSeverity.WARNING => Severity.warning,
          DiagnosticSeverity.INFO => Severity.info,
          _ => null,
        };
  final CharacterLocation location = lines.getLocation(d.offset);
  final String where = _display(project, path);
  final message = StringBuffer(
    _unstage(d.problemMessage.messageText(includeUrl: false), project),
  );
  if (d.correctionMessage case final correction?) {
    message
      ..write(' ')
      ..write(_unstage(correction, project));
  }
  // `dart analyze` right-aligns the severity in the width of `warning`, so
  // `error` and `info` are indented.
  final text =
      '${(level?.name ?? '').padLeft(7)} - $where:${location.lineNumber}:'
      '${location.columnNumber} - $message - ${d.diagnosticCode.lowerCaseName}';
  return AnalysisFinding(
    level: level,
    path: where,
    code: d.diagnosticCode.lowerCaseName,
    line: location.lineNumber,
    column: location.columnNumber,
    text: text,
  );
}

/// The workspace path of a staged file: its path under `src/`, where the
/// workspace's own files sit at their workspace-relative paths.
String _display(String project, String path) {
  final String relative = p.relative(path, from: project).replaceAll(r'\', '/');
  return relative.startsWith('src/') ? relative.substring(4) : relative;
}

/// Rewrites staged paths in a message to the workspace paths they were copied
/// from. Some messages quote an absolute path (an unresolvable `include:` names
/// the options file that holds it), so both forms are rewritten.
String _unstage(String text, String project) {
  final String absolute = p.absolute(project).replaceAll(r'\', '/');
  return text
      .replaceAll(r'\', '/')
      .replaceAll('$absolute/src/', '')
      .replaceAll('$absolute/src', '.')
      .replaceAll(absolute, '.');
}

/// A diagnostic ready to print, ordered most severe first.

/// Parsed command-line arguments: repeatable `--name value` pairs, and bare
/// `--flag`s.

// ---------------------------------------------------------------------------
// Bounded ResourceProvider confining upward ContextLocator directory walks.
// ---------------------------------------------------------------------------

/// Wraps an [fs.ResourceProvider] so `package:analyzer`'s `ContextLocatorImpl`,
/// `BlazeWorkspace.find`, and `PackageConfigWorkspace.find` cannot walk above
/// the action's declared roots (`primaryRoot` and `boundaryRoots`) or probe
/// ambient ancestor workspace/configuration files (`analysis_options.yaml`,
/// `pubspec.yaml`, `BUILD.gn`, `WORKSPACE`, `blaze-out`, `.dart_tool`, etc.).
final class BoundedResourceProvider implements fs.ResourceProvider {
  BoundedResourceProvider(
    this._delegate, {
    required String primaryRoot,
    Set<String> boundaryRoots = const {},
    Set<String> allowedFiles = const {},
    String? restrictedRoot,
    Set<String> extraRestrictedRoots = const {},
    Set<String>? allowedUnderRestrictedRoot,
    this.blockAnalysisOptions = false,
  }) : primaryRoot = _norm(_delegate.pathContext, primaryRoot),
       boundaryRoots = {
         _norm(_delegate.pathContext, primaryRoot),
         for (final r in boundaryRoots) _norm(_delegate.pathContext, r),
       },
       allowedFiles = {
         for (final f in allowedFiles) _norm(_delegate.pathContext, f),
       },
       restrictedRoot = restrictedRoot == null
           ? null
           : _norm(_delegate.pathContext, restrictedRoot),
       restrictedRoots = {
         if (restrictedRoot != null)
           _norm(_delegate.pathContext, restrictedRoot),
         for (final r in extraRestrictedRoots) _norm(_delegate.pathContext, r),
       },
       allowedUnderRestrictedRoot = _computeAllowedRestrictedPaths(
         _delegate.pathContext,
         {
           if (restrictedRoot != null)
             _norm(_delegate.pathContext, restrictedRoot),
           for (final r in extraRestrictedRoots)
             _norm(_delegate.pathContext, r),
         },
         allowedUnderRestrictedRoot,
       );

  static String _norm(p.Context ctx, String path) =>
      ctx.normalize(ctx.absolute(path));

  static Set<String>? _computeAllowedRestrictedPaths(
    p.Context ctx,
    Set<String> restrictedRoots,
    Set<String>? allowedUnderRestrictedRoot,
  ) {
    if (restrictedRoots.isEmpty || allowedUnderRestrictedRoot == null) {
      return null;
    }
    final result = <String>{...restrictedRoots};
    for (final String raw in allowedUnderRestrictedRoot) {
      String cur = _norm(ctx, raw);
      while (true) {
        result.add(cur);
        if (restrictedRoots.contains(cur) ||
            !restrictedRoots.any((r) => ctx.isWithin(r, cur))) {
          break;
        }
        final String parent = ctx.dirname(cur);
        if (parent == cur) break;
        cur = parent;
      }
    }
    return result;
  }

  final fs.ResourceProvider _delegate;
  final String primaryRoot;
  final Set<String> boundaryRoots;
  final Set<String> allowedFiles;
  final String? restrictedRoot;
  final Set<String> restrictedRoots;
  final Set<String>? allowedUnderRestrictedRoot;
  final bool blockAnalysisOptions;

  static const Set<String> _alwaysBlockedWorkspaceBasenames = {
    'BUILD.gn',
    'WORKSPACE',
    'WORKSPACE.bazel',
    'blaze-out',
    'blaze-bin',
    'blaze-genfiles',
    'READONLY',
  };

  static const Set<String> _ancestorProbeBasenames = {
    'analysis_options.yaml',
    '.analysis_options',
    'pubspec.yaml',
    '.packages',
    'package_config.json',
    '.dart_tool',
    'BUILD',
    'BUILD.bazel',
    'MODULE.bazel',
  };

  String _resolveToPrimaryRoot(String rawPath) {
    final p.Context ctx = pathContext;
    final String norm = _norm(ctx, rawPath);
    if (ctx.style != p.context.style ||
        ctx.equals(primaryRoot, norm) ||
        ctx.isWithin(primaryRoot, norm)) {
      return norm;
    }
    return _reanchorThroughSymlink(primaryRoot, norm) ?? norm;
  }

  bool isBoundaryFolder(String normPath) =>
      boundaryRoots.contains(normPath) ||
      pathContext.isWithin(normPath, primaryRoot);

  bool isBlockedPath(String rawPath) {
    final p.Context ctx = pathContext;
    final String normPath = _resolveToPrimaryRoot(rawPath);
    if (_isUnderRestrictedRoot(normPath)) return true;
    if (allowedFiles.contains(normPath)) return false;
    final String base = ctx.basename(normPath);
    if (blockAnalysisOptions && _isBlockedOptionsBasename(base)) return true;
    if (ctx.equals(normPath, primaryRoot) ||
        ctx.isWithin(primaryRoot, normPath)) {
      return false;
    }
    return _isBlockedOutsidePrimary(normPath, base);
  }

  /// Whether [normPath] sits under a restricted root without an allowance.
  bool _isUnderRestrictedRoot(String normPath) {
    final p.Context ctx = pathContext;
    return restrictedRoots.isNotEmpty &&
        allowedUnderRestrictedRoot != null &&
        restrictedRoots.any((r) => ctx.isWithin(r, normPath)) &&
        !allowedUnderRestrictedRoot!.contains(normPath);
  }

  /// Whether [base] names an options file the analysis must not read.
  bool _isBlockedOptionsBasename(String base) =>
      base == _optionsBasename ||
      base == '.analysis_options' ||
      base == 'pubspec.yaml';

  /// Whether a path outside the primary root probes the workspace.
  bool _isBlockedOutsidePrimary(String normPath, String base) {
    final p.Context ctx = pathContext;
    if (_alwaysBlockedWorkspaceBasenames.contains(base)) return true;
    final String parentDir = ctx.dirname(normPath);
    if (ctx.isWithin(parentDir, primaryRoot) ||
        boundaryRoots.contains(parentDir)) {
      return _isBlockedAncestorProbe(base, parentDir);
    }
    if (ctx.basename(parentDir) == '.dart_tool') {
      final String grandParent = ctx.dirname(parentDir);
      return ctx.isWithin(grandParent, primaryRoot) ||
          boundaryRoots.contains(grandParent);
    }
    return false;
  }

  /// Whether [base] probes an ancestor directory for configuration.
  bool _isBlockedAncestorProbe(String base, String parentDir) {
    final p.Context ctx = pathContext;
    if (_ancestorProbeBasenames.contains(base)) return true;
    // Also block `<ancestor>/.dart_tool/package_config.json`.
    if (ctx.basename(parentDir) != '.dart_tool') return false;
    return ctx.isWithin(ctx.dirname(parentDir), primaryRoot) ||
        boundaryRoots.contains(ctx.dirname(parentDir));
  }

  @override
  p.Context get pathContext => _delegate.pathContext;

  @override
  fs.File getFile(String path) =>
      _BoundedFile(this, _delegate.getFile(_resolveToPrimaryRoot(path)));

  @override
  fs.Folder getFolder(String path) =>
      _BoundedFolder(this, _delegate.getFolder(_resolveToPrimaryRoot(path)));

  @override
  fs.Link getLink(String path) =>
      _delegate.getLink(_resolveToPrimaryRoot(path));

  @override
  fs.Resource getResource(String path) {
    final String normPath = _resolveToPrimaryRoot(path);
    if (isBlockedPath(normPath)) {
      return _BoundedFile(this, _delegate.getFile(normPath));
    }
    final fs.Resource res = _delegate.getResource(normPath);
    if (res is fs.Folder) {
      return _BoundedFolder(this, res);
    }
    if (res is fs.File) {
      return _BoundedFile(this, res);
    }
    return res;
  }

  @override
  fs.Folder? getStateLocation(String pluginId) =>
      _delegate.getStateLocation(pluginId);
}

final class _BoundedFolder with BoundedFolderForwards implements fs.Folder {
  const _BoundedFolder(this._provider, this._delegate);

  final BoundedResourceProvider _provider;
  final fs.Folder _delegate;

  @override
  fs.Folder get folderDelegate => _delegate;

  @override
  fs.ResourceProvider get folderProvider => _provider;

  @override
  fs.Folder wrapFolder(fs.Folder folder) => _BoundedFolder(_provider, folder);

  @override
  fs.File wrapFile(fs.File file) => _BoundedFile(_provider, file);

  String get _normPath =>
      BoundedResourceProvider._norm(_provider.pathContext, _delegate.path);

  @override
  bool get isRoot => _provider.isBoundaryFolder(_normPath) || _delegate.isRoot;

  @override
  bool get exists {
    if (_provider.isBlockedPath(_normPath)) return false;
    return _delegate.exists;
  }

  @override
  bool contains(String oPath) => _provider.pathContext.isWithin(
    path,
    _provider.pathContext.normalize(oPath),
  );

  @override
  List<fs.Resource> getChildren() {
    if (_provider.isBlockedPath(_normPath)) return const [];
    return [
      for (final child in _delegate.getChildren())
        if (!_provider.isBlockedPath(child.path))
          if (child is fs.Folder)
            _BoundedFolder(_provider, child)
          else if (child is fs.File)
            _BoundedFile(_provider, child)
          else
            child,
    ];
  }

  @override
  bool isOrContains(String oPath) {
    final String norm = _provider.pathContext.normalize(oPath);
    return path == norm || _provider.pathContext.isWithin(path, norm);
  }
}

final class _BoundedFile with BoundedFileForwards implements fs.File {
  const _BoundedFile(this._provider, this._delegate);

  final BoundedResourceProvider _provider;
  final fs.File _delegate;

  @override
  fs.File get fileDelegate => _delegate;

  @override
  fs.Folder wrapFolder(fs.Folder folder) => _BoundedFolder(_provider, folder);

  @override
  fs.File wrapFile(fs.File file) => _BoundedFile(_provider, file);

  bool get _isBlocked => _provider.isBlockedPath(_delegate.path);

  @override
  bool get exists {
    if (_isBlocked) return false;
    return _delegate.exists;
  }

  @override
  int get lengthSync {
    if (_isBlocked) {
      throw fs.FileSystemException(path, 'File does not exist');
    }
    return _delegate.lengthSync;
  }

  @override
  int get modificationStamp {
    if (_isBlocked) {
      throw fs.FileSystemException(path, 'File does not exist');
    }
    return _delegate.modificationStamp;
  }

  @override
  fs.ResourceProvider get provider => _provider;

  @override
  Uint8List readAsBytesSync() {
    if (_isBlocked) {
      throw fs.FileSystemException(path, 'File does not exist');
    }
    return _delegate.readAsBytesSync();
  }

  @override
  String readAsStringSync() {
    if (_isBlocked) {
      throw fs.FileSystemException(path, 'File does not exist');
    }
    return _delegate.readAsStringSync();
  }

  @override
  fs.Resource resolveSymbolicLinksSync() {
    if (_isBlocked) {
      throw fs.FileSystemException(path, 'File does not exist');
    }
    final fs.Resource resolved = _delegate.resolveSymbolicLinksSync();
    if (resolved is fs.File) return _BoundedFile(_provider, resolved);
    if (resolved is fs.Folder) return _BoundedFolder(_provider, resolved);
    return resolved;
  }
}

// ---------------------------------------------------------------------------
// Per-worker `.sum` byte cache and ResourceProvider wrapper.
// ---------------------------------------------------------------------------

final class _CachedSumEntry {
  _CachedSumEntry({required this.bytes, required this.digest});

  final Uint8List bytes;
  final Uint8List? digest;
}

/// Caches `.sum` bundle bytes (`Uint8List`) across worker requests, keyed by
/// normalized absolute path and validated via `WorkRequest.inputs` digests (or
/// reading fresh bytes from disk when no digest is provided).
///
/// The 256 MB total summary cache budget is scaled across the worker pool
/// (`defaultWorkerInstances = 4` -> 64 MB per worker instance by default), and
/// all stored byte arrays and digests are unpinned from `WorkRequest` buffers.
///
/// Never caches `.dart`, `.yaml`, or `.json` files: those always go directly to
/// `PhysicalResourceProvider.INSTANCE`.
final class SummaryByteCache {
  SummaryByteCache({
    int? maxCacheBytes,
    this.totalBudgetBytes = defaultTotalBudgetBytes,
    int workerInstances = defaultWorkerInstances,
  }) : workerInstances = workerInstances < 1 ? 1 : workerInstances,
       maxCacheBytes =
           maxCacheBytes ??
           (totalBudgetBytes ~/ (workerInstances < 1 ? 1 : workerInstances));

  /// Total summary byte-cache budget across all concurrent worker instances
  /// for the `DartAnalyzerSummary` mnemonic (256 MB).
  static const int defaultTotalBudgetBytes = 256 * 1024 * 1024;

  /// Default Bazel persistent-worker pool size (`--worker_max_instances=4`).
  static const int defaultWorkerInstances = 4;

  /// Per-worker-process summary byte-cache limit (64 MB when 4 worker
  /// instances share the 256 MB total budget).
  static const int defaultMaxCacheBytes =
      defaultTotalBudgetBytes ~/ defaultWorkerInstances;

  final int totalBudgetBytes;
  final int workerInstances;
  final int maxCacheBytes;

  // LinkedHashMap preserves insertion order for simple LRU eviction.
  final Map<String, _CachedSumEntry> _entries = <String, _CachedSumEntry>{};
  final Map<String, Uint8List> _currentInputDigests = <String, Uint8List>{};
  int _totalBytes = 0;

  int get totalBytes => _totalBytes;
  int get entryCount => _entries.length;

  static Uint8List _unpin(Uint8List bytes) =>
      bytes.buffer.lengthInBytes == bytes.lengthInBytes
      ? bytes
      : Uint8List.fromList(bytes);

  void beginRequest(Map<String, Uint8List> requestInputs) {
    _currentInputDigests.clear();
    for (final MapEntry<String, Uint8List> entry in requestInputs.entries) {
      if (entry.key.endsWith('.sum') && entry.value.isNotEmpty) {
        _currentInputDigests[p.normalize(p.absolute(entry.key))] = _unpin(
          entry.value,
        );
      }
    }
  }

  Uint8List readBytes(fs.File delegate) {
    final String path = p.normalize(p.absolute(delegate.path));
    final Uint8List? reqDigest = _currentInputDigests[path];
    final bool hasReqDigest = reqDigest != null && reqDigest.isNotEmpty;
    final _CachedSumEntry? existing = _entries.remove(path);

    if (existing != null) {
      final bool hasExistingDigest =
          existing.digest != null && existing.digest!.isNotEmpty;
      if (hasReqDigest && hasExistingDigest) {
        if (_bytesEqual(reqDigest, existing.digest!)) {
          // Re-insert as most-recently-used.
          _entries[path] = existing;
          return existing.bytes;
        }
      }
      _totalBytes -= existing.bytes.length;
    }

    final Uint8List bytes = _unpin(delegate.readAsBytesSync());
    if (bytes.length <= maxCacheBytes) {
      while (_totalBytes + bytes.length > maxCacheBytes &&
          _entries.isNotEmpty) {
        final String oldestKey = _entries.keys.first;
        final _CachedSumEntry removed = _entries.remove(oldestKey)!;
        _totalBytes -= removed.bytes.length;
      }
      _entries[path] = _CachedSumEntry(
        bytes: bytes,
        digest: hasReqDigest ? _unpin(reqDigest) : null,
      );
      _totalBytes += bytes.length;
    }
    return bytes;
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Wraps [PhysicalResourceProvider.INSTANCE] to intercept `readAsBytesSync()`
/// on `.sum` files only. All `.dart` sources, `analysis_options.yaml`, and
/// `package_config.json` files return the underlying physical `fs.File`
/// directly with zero cross-request caching.
final class SummaryCachingResourceProvider implements fs.ResourceProvider {
  const SummaryCachingResourceProvider(this._delegate, this._cache);

  final fs.ResourceProvider _delegate;
  final SummaryByteCache _cache;

  @override
  p.Context get pathContext => _delegate.pathContext;

  @override
  fs.File getFile(String path) {
    final fs.File file = _delegate.getFile(path);
    if (path.endsWith('.sum')) {
      return _CachedSummaryFile(file, _cache);
    }
    return file;
  }

  @override
  fs.Folder getFolder(String path) => _delegate.getFolder(path);

  @override
  fs.Link getLink(String path) => _delegate.getLink(path);

  @override
  fs.Resource getResource(String path) => _delegate.getResource(path);

  @override
  fs.Folder? getStateLocation(String pluginId) =>
      _delegate.getStateLocation(pluginId);
}

final class _CachedSummaryFile implements fs.File {
  const _CachedSummaryFile(this._delegate, this._cache);

  final fs.File _delegate;
  final SummaryByteCache _cache;

  @override
  Uint8List readAsBytesSync() => _cache.readBytes(_delegate);

  @override
  bool get exists => _delegate.exists;

  @override
  int get lengthSync => _delegate.lengthSync;

  @override
  int get modificationStamp => _delegate.modificationStamp;

  @override
  fs.Folder get parent => _delegate.parent;

  @override
  String get path => _delegate.path;

  @override
  fs.ResourceProvider get provider => _delegate.provider;

  @override
  String get shortName => _delegate.shortName;

  @override
  fs.File copyTo(fs.Folder parentFolder) => _delegate.copyTo(parentFolder);

  @override
  void delete() => _delegate.delete();

  @override
  bool isOrContains(String path) => _delegate.isOrContains(path);

  @override
  String readAsStringSync() => _delegate.readAsStringSync();

  @override
  fs.File renameSync(String newPath) => _delegate.renameSync(newPath);

  @override
  fs.Resource resolveSymbolicLinksSync() =>
      _delegate.resolveSymbolicLinksSync();

  @override
  Uri toUri() => _delegate.toUri();

  @override
  fs.ResourceWatcher watch() => _delegate.watch();

  @override
  void writeAsBytesSync(List<int> bytes) => _delegate.writeAsBytesSync(bytes);

  @override
  void writeAsStringSync(String content) =>
      _delegate.writeAsStringSync(content);

  @override
  bool operator ==(Object other) => other is fs.File && path == other.path;

  @override
  int get hashCode => path.hashCode;
}

// ---------------------------------------------------------------------------
// Bazel worker protocol (`blaze.worker.WorkRequest` / `WorkResponse`)
// ---------------------------------------------------------------------------

/// Decodes the `inputs` map from a raw `WorkRequest` protobuf payload,
/// copying each digest out of [bytes] so the request buffer is not pinned.
Map<String, Uint8List> decodeAnalyzerWorkRequestInputs(Uint8List bytes) =>
    WorkerRequest.read(bytes).inputs;
