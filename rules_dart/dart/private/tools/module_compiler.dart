// Compiles one kernel module on the Dart SDK's own front end. See
// `kernel_module_action` in `dart/private/dart_kernel.bzl`.
//
// This program is built from `pkg/front_end`, `pkg/kernel` and `pkg/vm` at the
// tag of the SDK that runs it (see `dart/private/module_compiler_repo.bzl`), so
// nothing here knows the kernel binary format: reading and writing is
// `package:kernel`'s own `BinaryBuilder` and `BinaryPrinter`.
//
// One request compiles the sources of one `dart_library` (or of one
// executable's entry) against the platform and the outline of each dependency
// module, with one call of the front end's modular entry point, and writes:
//
//  * the module (`--output`, a directory): one kernel per strongly connected
//    component of the module's libraries, with offsets and line starts and
//    without the source text, and an `index.json` that lists each kernel, the
//    keys of the libraries it defines and the keys it imports. `kernel_link`
//    links the kernels an executable reaches. A module of many components
//    (`_defaultBundleMinKernels` or more) writes them in bundles of
//    `_defaultBundleKernels` consecutive components, one file each (`k<n>.bin`), and
//    each entry of the index says which bundle holds its kernel, at what
//    offset and how long: Bazel deletes, and a worker rewrites, every file of
//    the directory on each request, so 18,000 files cost an edit more than
//    the kernel it changed. An entry's module is one kernel, `entry.dill`,
//    which keeps its source text.
//  * the outline (`--output-outline`, a directory): `outline.dill`, the same
//    libraries without executable code (see `module_outline.dart`), which is
//    what a dependant compiles against; the sources this module left out,
//    under `sources/`; and an `index.json` naming both.
//  * the sidecar (`--excluded-output`): each source the module left out, and
//    why.
//  * the library digests (`--output-library-digests`, one file per source):
//    each library's digest changes when its outline does, and only then;
//    beside them, the names each library exports, in shards by a hash of
//    the name (`--name-shards`), and the extensions the module exports.
//  * the unused-inputs list (`--unused-inputs-list`): each dependency module
//    whose outline the front end did not need, and each extra source it did
//    not read. Bazel does not rerun the action when only those change. A
//    dependency whose library digests are inputs (`--input-library-digests`)
//    is named whenever the compile needed it, with the digest of each
//    library it did not use and each name shard none of the names its own
//    code looks up falls in: an edit to the outline of one library reruns
//    only the dependants that use that library, and a name added to a
//    library only those that look a name of its shard up, through a barrel
//    or not.
//
// Which libraries a module leaves out is decided on the front end's result,
// not by scanning directives. A library module leaves out a library of its own
// that imports a `dart:` library the target lacks, one that imports a library
// no dependency module defines, a `part of` file whose library it does not
// compile, and every library that imports one of those; it then compiles once
// more with exactly the libraries it keeps, so the result never depends on the
// first attempt. Any other error in a library it would keep fails the module,
// where the error is. An executable's entry (`--no-drop`) leaves nothing out:
// it compiles from source whatever it reaches that no module defines, so the
// genuine error is reported, and any error fails the action.
//
// The front end reads through a file system that serves only the files the
// request declares, so a compile cannot read a file Bazel does not track.
//
// With `--persistent_worker` this is a Bazel persistent worker. It keeps the
// front end's state between requests: the platform, and each dependency
// outline by the digest Bazel sent. The front end compiles one module at a
// time, so the worker is not multiplexed. The state of the last two targets
// and environments stays loaded, within two memory budgets, each checked
// after a request:
//
//  * over `--evict-others-above-mb=N` megabytes, the worker drops the states
//    of the other targets and environments, never the one in use. The rules
//    pass 2048, so a large app keeps the state it compiles with.
//  * over `--max-rss-mb=N`, which only a user sets, it drops them too, and
//    the state in use when it is the only one left.
//
// For each flag the last one given wins, and 0 sets no budget.
//
// A request whose compile throws (an internal error of the front end, not a
// diagnostic) is compiled once more from a fresh state, so a build never
// fails on a state the worker kept; a retry that succeeds is reported on
// stderr, the worker's log, with the requests that state served before.
//
// With `--worker-timing` (or `RULES_DART_WORKER_TIMING=1`; see
// `lib/worker_timing.dart`) each request also writes one line to stderr: the
// time each phase took, whether the front end's state was kept or started
// over, and why it started over.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:_fe_analyzer_shared/src/messages/diagnostic_message.dart'
    show getMessageUri;
import 'package:_fe_analyzer_shared/src/parser/experimental_features.dart'
    show DefaultExperimentalFeatures;
import 'package:_fe_analyzer_shared/src/parser/listener.dart' show Listener;
import 'package:_fe_analyzer_shared/src/parser/quote.dart' show unescapeString;
import 'package:_fe_analyzer_shared/src/parser/top_level_parser.dart'
    show TopLevelParser;
import 'package:_fe_analyzer_shared/src/scanner/scanner.dart' show scan;
import 'package:_fe_analyzer_shared/src/scanner/token.dart' show Token;
import 'package:build_integration/file_system/multi_root.dart';
import 'package:front_end/src/api_prototype/file_system.dart';
import 'package:front_end/src/api_prototype/incremental_kernel_generator.dart'
    show IncrementalCompilerResult;
import 'package:front_end/src/api_unstable/compiler_state.dart'
    show WorkerInputComponent;
import 'package:front_end/src/api_unstable/bazel_worker.dart' as fe;
import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_to_binary.dart';
import 'package:kernel/class_hierarchy.dart' show ClassHierarchy;
import 'package:kernel/core_types.dart' show CoreTypes;
import 'package:kernel/reference_from_index.dart' show ReferenceFromIndex;
import 'package:kernel/target/changed_structure_notifier.dart'
    show ChangedStructureNotifier;
import 'package:kernel/target/targets.dart';
import 'package:vm/modular/target/flutter.dart';
import 'package:vm/modular/target/vm.dart';
import 'package:vm/native_assets/json_to_kernel_constant.dart';
import 'package:yaml/yaml.dart' show loadYaml;

import 'lib/layering_message.dart';
import 'lib/worker_protocol.dart';
import 'lib/worker_serve.dart';
import 'lib/worker_timing.dart';
import 'library_names.dart';
import 'module_closure.dart';
import 'module_env.dart';
import 'module_lru.dart';
import 'module_outline.dart';
import 'package_config.dart' show materializePackageConfig;

const _tool = 'module_compiler';
const _entryDill = 'entry.dill';

/// A module of at least this many kernels is written in bundles (see the
/// header; `--bundle-min-kernels=N`, 0 writes none): a small one keeps one
/// file per kernel, which `kernel_link` caches one by one.
const _defaultBundleMinKernels = 512;

/// How many consecutive kernels a bundle holds (`--bundle-kernels=N`): an
/// edit that leaves the order of the kernels as it was changes one bundle
/// (about 64 x 4 KB), and a module of 20,000 kernels is some 300 files.
const _defaultBundleKernels = 64;
const _outlineDill = 'outline.dill';

/// One compile, as `kernel_module_action` states it.
/// A library whose import, export or part names a file that is not an input
/// of the compile: why, and that file's key.
typedef _Undeclared = ({String reason, String file});

class Request {
  Request(List<String> args) : arguments = List.unmodifiable(args) {
    String value(int i) => i < args.length
        ? args[i]
        : throw FormatException('${args[i - 1]} needs a value.');
    for (var i = 0; i < args.length; i++) {
      final String arg = args[i];
      switch (arg) {
        case '--target':
          target = value(++i);
        case '--dart-sdk-summary':
          platform = value(++i);
        case '--packages-file':
          packages = value(++i);
        case '--multi-root':
          roots.add(Uri.base.resolveUri(Uri.directory(value(++i))));
        case '--multi-root-scheme':
          scheme = value(++i);
        case '--define-file':
          defineFiles.add(value(++i));
        case '--input-kmod':
          inputModules.add(value(++i));
        case '--write-closure':
          writeClosure = true;
        case '--static-outline':
          staticOutline = true;
        case '--source':
          sources.add(Uri.parse(value(++i)));
        case '--input-source':
          inputSources.add(value(++i));
        case '--source-dir':
          sourceDirs.add((uri: value(++i), dir: value(++i)));
        case '--own-source-file':
          ownSourceFiles.add(value(++i));
        case '--output':
          output = value(++i);
        case '--output-outline':
          outline = value(++i);
        case '--excluded-output':
          excluded = value(++i);
        case '--unused-inputs-list':
          unusedInputs = value(++i);
        case '--output-library-digests':
          libraryDigests = posixPath(value(++i));
        case '--library-digest':
          libraryDigestKeys.add(posixPath(value(++i)));
        case '--name-shards':
          nameShards = int.parse(value(++i));
        case '--input-library-digests':
          inputLibraryDigests[value(++i)] = posixPath(value(++i));
        case '--no-drop':
          entry = true;
        case '--native-assets':
          nativeAssets = value(++i);
        case '--track-widget-creation':
          trackWidgetCreation = true;
        case '--check-imports':
          checkImports = true;
        case '--target-label':
          label = value(++i);
        case '--own-package' || '--direct-package':
          allowedPackages.add(value(++i));
        case '--refused-library':
          refusedLibraries.add(value(++i));
        case '--enable-experiment':
          experiments.add(value(++i));
        case '--poison-state-for-test':
          poisonStateForTest = true;
        case '--rss-mb-for-test':
          rssMbForTest = int.parse(value(++i));
        case '--output-env-record':
          envRecord = value(++i);
        case '--fixup-of':
          final String digests;
          fixupOf = (
            kmod: value(++i),
            outline: value(++i),
            excluded: value(++i),
            unused: value(++i),
            envRecord: value(++i),
            digests: (digests = value(++i)).isEmpty ? null : digests,
          );
        case '--fixup-dep':
          fixupDeps.add((
            outline: value(++i),
            marker: value(++i),
            sharedOutline: value(++i),
          ));
        case '--fixup-dep-digests':
          fixupDepDigests[value(++i)] = value(++i);
        case '--fixup-marker':
          fixupMarker = value(++i);
        default:
          final int eq = arg.indexOf('=');
          if (arg.startsWith('-D') && eq > 2) {
            defines[arg.substring(2, eq)] = arg.substring(eq + 1);
          } else if (arg.startsWith('--enable-experiment=')) {
            experiments.add(arg.substring(eq + 1));
          } else {
            throw FormatException('unknown argument: $arg');
          }
      }
    }
    if (platform == null || packages == null || output == null) {
      throw const FormatException(
        '--dart-sdk-summary, --packages-file and --output are required.',
      );
    }
    if (libraryDigests != null && outline == null) {
      throw const FormatException(
        '--output-library-digests digests the outline: it needs '
        '--output-outline.',
      );
    }
    if (libraryDigests != null && nameShards < 1) {
      throw const FormatException(
        '--output-library-digests writes the exported names in shards: it '
        'needs --name-shards, at least 1.',
      );
    }
    if (roots.isEmpty) roots.add(Uri.base);
    // A source directory (a `dart_library`'s `srcs_dir`) is one input whose
    // files the analysis phase cannot name: each `.dart` file under it is a
    // source of this module, under the URI prefix plus its relative path.
    for (final (:String uri, :String dir) in sourceDirs) {
      if (!uri.endsWith('/')) {
        throw FormatException('--source-dir $uri: the URI prefix ends in /.');
      }
      final root = Directory(dir);
      // A package with no `lib/` has no library to compile.
      if (!root.existsSync()) continue;
      final files = [
        for (final e in root.listSync(recursive: true))
          if (e is File && e.path.endsWith('.dart')) e.path,
      ]..sort();
      for (final String path in files) {
        final String rel = path
            .substring(root.path.length + 1)
            .replaceAll(Platform.pathSeparator, '/');
        sources.add(Uri.parse('$uri${Uri(path: rel)}'));
        inputSources.add(path);
        ownSourceFiles.add(path);
      }
    }
    if ((fixupOf == null) != (fixupMarker == null) ||
        (fixupOf == null &&
            (fixupDeps.isNotEmpty || fixupDepDigests.isNotEmpty))) {
      throw const FormatException(
        '--fixup-of and --fixup-marker go together, and --fixup-dep with '
        'them.',
      );
    }
    if (fixupOf != null && (entry || envRecord != null)) {
      throw const FormatException(
        'a fix-up is of a library module that records no environment.',
      );
    }
    if (nativeAssets != null && !entry) {
      throw const FormatException(
        '--native-assets is an entry option: it needs --no-drop.',
      );
    }
    // A defines file states `-DKEY=VALUE` lines that come before every `-D`
    // of the request, so a `-D` of the same key wins. A value is everything
    // after the first `=`, commas included.
    final fromFiles = <String, String>{};
    for (final String path in defineFiles) {
      for (final String line in File(path).readAsLinesSync()) {
        final int eq = line.indexOf('=');
        if (line.isEmpty) continue;
        if (!line.startsWith('-D') || eq < 3) {
          throw FormatException(
            "$path: expected a '-DKEY=VALUE' line, got '$line'.",
          );
        }
        fromFiles[line.substring(2, eq)] = line.substring(eq + 1);
      }
    }
    defines = {...fromFiles, ...defines};
  }

  /// The request's arguments, its package records written out.
  final List<String> arguments;

  String target = 'vm';
  String? platform;
  String? packages;
  String scheme = 'org-dartlang-root';
  final List<Uri> roots = [];
  final List<String> defineFiles = [];
  Map<String, String> defines = {};
  final List<String> experiments = [];
  bool trackWidgetCreation = false;

  /// The outline directory of each dependency module.
  final List<String> inputModules = [];

  /// Whether the outline carries the modules it reaches, so a dependant
  /// declares only the outlines of its direct dependencies (see
  /// `module_closure.dart`).
  bool writeClosure = false;

  /// Whether the outline is one no outline carries: every dependant declares
  /// it (see `module_closure.dart`). Its index says `static`.
  bool staticOutline = false;

  /// The URI each source compiles under. An entry's entry point comes first.
  final List<Uri> sources = [];

  /// Source directories: a URI prefix and the directory its files sit in.
  final List<({String uri, String dir})> sourceDirs = [];

  /// Every source file the compile may read, and those that are its own.
  final List<String> inputSources = [];
  final Set<String> ownSourceFiles = {};
  String? output;
  String? outline;
  String? excluded;
  String? unusedInputs;

  /// The directory the module writes its library digests under
  /// (`--output-library-digests`): one file per key of
  /// [libraryDigestKeys], at `<directory>/<key>`, and the list of them all,
  /// `<directory>/.libraries`, the directory with `/` between its segments
  /// ([posixPath]). A library's digest changes when its outline
  /// does, and only then, so a dependant that needs only some of the
  /// module's libraries reruns only when one of those changes.
  String? libraryDigests;

  /// The key of each source file of the module (`--library-digest`), with
  /// `/` between its segments ([posixPath]).
  final List<String> libraryDigestKeys = [];

  /// How many shards the module writes its exported names in
  /// (`--name-shards`), at `<directory>/.names/<i>`: each name a library of
  /// the module exports, with what it names, in the shard of the name's
  /// hash (`nameShard`). A dependant reruns for a name added to or removed
  /// from a library it does not use only when the name's shard holds a
  /// name its own code looks up.
  int nameShards = 0;

  /// The dependency modules whose library digests are inputs of the compile
  /// (`--input-library-digests <outline directory> <digest directory>`):
  /// the unused-inputs list then names the outline directory and the digest
  /// of each library of it the compile did not need, in place of the whole
  /// module only when it needed none of them.
  final Map<String, String> inputLibraryDigests = {};

  /// The native-assets mapping an entry embeds, as `frontend_server
  /// --native-assets` embeds it in a whole program.
  String? nativeAssets;

  /// An executable's entry module: nothing is left out, any error fails.
  bool entry = false;
  bool checkImports = false;
  String label = '';
  final Set<String> allowedPackages = {};

  /// The `dart:` libraries `//dart:refused_dart_libraries` refuses.
  final Set<String> refusedLibraries = {};

  /// Where the compile writes what it read of the environment
  /// (`--output-env-record`, see `module_env.dart`).
  String? envRecord;

  /// A flavour's fix-up of a module compiled without the flavour's
  /// environment (`--fixup-of <kmod> <outline> <excluded> <unused-inputs list>
  /// <env record> <library digests or ''>`): the request is the module's
  /// compile in the flavour, which runs only when the flavour changes what
  /// the module compiles to; otherwise the shared outputs are copied. The
  /// marker (`--fixup-marker`) says which happened.
  FixupOf? fixupOf;
  String? fixupMarker;

  /// Each dependency module of a fix-up (`--fixup-dep <outline> <marker>
  /// <shared outline>`).
  final List<FixupDep> fixupDeps = [];

  /// The shared library digests of each dependency module of a fix-up
  /// whose digests are inputs, by its outline (`--fixup-dep-digests
  /// <outline> <shared library digests>`).
  final Map<String, String> fixupDepDigests = {};

  /// Tests only: the front-end state this request leaves behind throws on
  /// its next use, as a state that went wrong would.
  bool poisonStateForTest = false;

  /// Tests only: the memory the worker holds after this request, in
  /// megabytes, as `--max-rss-mb` sees it, in place of what it measures.
  int? rssMbForTest;

  /// What the front end's state is kept by: it starts over when the target
  /// or the environment changes.
  String get stateKey => [
    target,
    trackWidgetCreation,
    experiments,
    for (final String name in defines.keys.toList()..sort())
      '$name=${defines[name]}',
  ].join('\n');
}

/// The VM target's lowering reads `dart.vm.product` for every module, though
/// the key changes the lowering of one construct only: an `await for` (in
/// product mode the loop skips `_asyncStarMoveNextHelper`, a debugging aid).
/// A module's compile therefore records the key as read only when one of its
/// libraries holds an `await for`, so a module without one is the same bytes
/// whatever `dart.vm.product` is (see `module_env.dart`).
///
/// The key is read nowhere else in the VM target's modular transformations,
/// and any other read of the environment is recorded as ever.
mixin _ProductRecording on VmTarget {
  static const _key = 'dart.vm.product';

  @override
  void performModularTransformationsOnLibraries(
    Component component,
    CoreTypes coreTypes,
    ClassHierarchy hierarchy,
    List<Library> libraries,
    Map<String, String>? environmentDefines,
    DiagnosticReporter diagnosticReporter,
    ReferenceFromIndex? referenceFromIndex, {
    void Function(String msg)? logger,
    ChangedStructureNotifier? changedStructureNotifier,
  }) {
    final RecordingDefines? defines = switch (environmentDefines) {
      final RecordingDefines recording => recording,
      _ => null,
    };
    if (defines != null) {
      if (libraries.any(_hasAwaitFor)) defines.record(_key);
      defines.exempt.add(_key);
    }
    try {
      super.performModularTransformationsOnLibraries(
        component,
        coreTypes,
        hierarchy,
        libraries,
        environmentDefines,
        diagnosticReporter,
        referenceFromIndex,
        logger: logger,
        changedStructureNotifier: changedStructureNotifier,
      );
    } finally {
      defines?.exempt.remove(_key);
    }
  }
}

class _RecordingVmTarget extends VmTarget with _ProductRecording {
  _RecordingVmTarget(super.flags);
}

class _RecordingFlutterTarget extends FlutterTarget with _ProductRecording {
  _RecordingFlutterTarget(super.flags);
}

bool _hasAwaitFor(Library library) {
  final finder = _AwaitForFinder();
  library.accept(finder);
  return finder.found;
}

class _AwaitForFinder extends RecursiveVisitor {
  bool found = false;

  @override
  void visitForInStatement(ForInStatement node) {
    if (node.isAsync) found = true;
    if (!found) super.visitForInStatement(node);
  }
}

Uri _fileUri(String path) => Uri.base.resolveUri(Uri.file(path));

/// Serves only the files a request declares, and records which it read.
class _DeclaredFileSystem implements FileSystem {
  _DeclaredFileSystem(this.declared);

  final Set<Uri> declared;
  final Set<Uri> read = {};

  /// Files that exist in memory only (the kernels of a seed).
  final Map<Uri, Uint8List> memory = {};

  @override
  FileSystemEntity entityForUri(Uri uri) {
    if (memory[uri] case final Uint8List bytes) {
      return _MemoryEntity(uri, bytes);
    }
    if (!declared.contains(uri)) return MissingFileSystemEntity(uri);
    read.add(uri);
    return fe.StandardFileSystem.instance.entityForUri(uri);
  }
}

class _MemoryEntity implements FileSystemEntity {
  _MemoryEntity(this.uri, this.bytes);

  @override
  final Uri uri;
  final Uint8List bytes;

  @override
  Future<bool> exists() async => true;

  @override
  Future<bool> existsAsyncIfPossible() async => true;

  @override
  Future<Uint8List> readAsBytes() async => bytes;

  @override
  Future<Uint8List> readAsBytesAsyncIfPossible() async => bytes;

  @override
  Future<String> readAsString() async => utf8.decode(bytes);
}

/// A library the module leaves out, with every source file it is made of.
typedef _LeftOut = ({String reason, List<Uri> files, List<Uri> sources});

class Compiler {
  Compiler({
    this.persistent = false,
    this.maxRssMb,
    this.evictOthersAboveMb,
    this.timing = false,
    this.depEditSeed = false,
    this.verifyDepEdit = false,
    this.depEditRule = 'used',
    this.depEditClosurePercent = 50,
    this.keepModuleMinSources = defaultKeepModuleMinSources,
    int moduleBudgetMb = defaultModuleBudgetMb,
    int moduleKbPerSource = defaultModuleKbPerSource,
    this.bundleMinKernels = _defaultBundleMinKernels,
    this.bundleKernels = _defaultBundleKernels,
  }) : _moduleBytesPerSource = moduleKbPerSource << 10,
       _modules = ModuleLru<_ModuleState>(moduleBudgetMb << 20);

  /// What the kept modules of a worker may cost together, in megabytes
  /// (`--module-budget-mb=N`, or `RULES_DART_MODULE_BUDGET_MB`; 0 keeps one
  /// module). The module in use is always kept, however much it costs.
  ///
  /// A module is kept for the edits that come after it, and one the worker
  /// had to drop starts over: 13 to 16 s of compile and 12 to 38 s of writing
  /// for a 20,000-file package. The estimate of a module is below
  /// ([defaultModuleKbPerSource]); an app with packages of thousands of files
  /// sets a higher budget and a lower per-source cost for the worker that
  /// compiles them (see the README).
  static const defaultModuleBudgetMb = 768;

  /// What a kept module costs at least, per source, in kilobytes
  /// (`--module-kb-per-source=N`): what a fresh compile adds to the process
  /// counts when it is more. A 300-file Flutter module held 100 to 150 MB
  /// (330 to 500 KB per source, mostly the outlines it loads), which is why
  /// the default is high; the generated 61,000-file app measured 39 KB per
  /// source for a 20,000-file package and 27 KB for a 9,000-file one, so a
  /// worker for such packages sets about 40.
  static const defaultModuleKbPerSource = 360;
  final int _moduleBytesPerSource;

  /// How many kernels make a module bundle its kernels (0 never does), and
  /// how many consecutive kernels a bundle holds.
  final int bundleMinKernels;
  final int bundleKernels;

  /// The fewest sources a library module has for the worker to keep it
  /// (`--keep-module-min-sources=N`; 0 keeps none). See [_ModuleState].
  final int keepModuleMinSources;
  static const defaultKeepModuleMinSources = 256;

  /// Whether requests come from Bazel with a digest for each input.
  final bool persistent;
  final int? maxRssMb;

  /// Over this many megabytes after a request, the states of other targets
  /// and environments are dropped, never the one in use.
  final int? evictOthersAboveMb;

  /// Whether each request writes its timing line to stderr.
  final bool timing;

  /// Whether a kept module whose only change is a dependency outline (and
  /// perhaps some of its own sources) compiles from a seed of its last
  /// kernels, in a front-end state of its own, instead of starting over:
  /// only the libraries a dependency edit can reach, and what imports them,
  /// are compiled again (`--dep-edit-seed`, off by default; see
  /// `ai-docs/performance/dep-edit-seed.md`). Whatever the seed cannot decide
  /// (see [_seedModule]) falls back to the compile that starts over, with the
  /// reason in the timing line.
  final bool depEditSeed;

  /// Whether a request compiled from a seed is also compiled from scratch,
  /// by a worker of its own, and fails when any output differs
  /// (`--verify-dep-edit`).
  final bool verifyDepEdit;

  /// The outputs of the request in hand, when it was compiled from a seed, and
  /// what the seed did, for [verifyDepEdit] to report.
  String? _seedReport;

  /// Which libraries the seed invalidates: `used` (the default: one that
  /// refers to a declaration that changed or went away, or has an identifier
  /// that names a declaration that changed, went away or was added, or
  /// exports a library whose exported names changed), `used-no-negative` (the
  /// same without the names that were added: a known hole, to show the
  /// series finds it) or `direct` (one that names or imports a library whose
  /// outline changed: another, it misses a constant folded through a
  /// barrel).
  final String depEditRule;

  /// The share of a module's libraries, in percent, that the importer closure
  /// of the invalidated ones may reach before the seed gives up.
  final int depEditClosurePercent;

  /// The timing of the request being compiled, when [timing] is on.
  WorkerTiming? _timing;

  /// How many requests this compiler has served.
  int _requests = 0;

  /// The front end's state, by target and environment, least recently used
  /// first. The front end starts over when either changes, and a build
  /// alternates between a few (a test's modules and a binary's, an app's
  /// flavors, which share one worker pool), so the last two stay loaded.
  /// Each holds an outline of every library it has compiled against, so the
  /// worker keeps the second only while it is within [evictOthersAboveMb]
  /// and [maxRssMb] (see [compile]).
  final Map<String, fe.InitializedCompilerState> _states = {};
  static const _maxStates = 2;

  /// The state key of the request being compiled, and its memory for tests.
  String? _stateKey;
  int? _rssMbForTest;

  /// The `--output` of each request a kept state served, oldest first, so a
  /// retry can say what the state had compiled before it went wrong.
  final Map<String, List<String>> _served = {};
  static const _maxServed = 200;

  /// The keys of the states a test poisoned (`--poison-state-for-test`).
  final Set<String> _poisoned = {};

  /// Why the state of each key was dropped, for the timing line of the next
  /// request that starts it over.
  final Map<String, String> _dropped = {};
  static const _maxDropped = 16;

  /// The modules the worker keeps, by their `--output`, least recently
  /// used first, within the module budget. See [_ModuleState].
  final ModuleLru<_ModuleState> _modules;

  /// The module of the request being compiled, when the worker keeps it.
  String? _moduleInUse;

  /// What the compiles of the request being compiled read of the
  /// environment (see `module_env.dart`).
  EnvReads _envReads = EnvReads();

  /// Why a kept module was dropped, for the timing line of its next request.
  final Map<String, String> _droppedModules = {};

  /// The modules that left a library out, by `--output`, with the key they
  /// did it under: they are compiled on the shared state while it holds.
  final Map<String, String> _unkeepable = {};

  void _drop(String key, String reason) {
    _states.remove(key);
    _served.remove(key);
    _poisoned.remove(key);
    _dropped.remove(key);
    _dropped[key] = reason;
    if (_dropped.length > _maxDropped) _dropped.remove(_dropped.keys.first);
  }

  /// The file a `package:` URI names under the request's package config. A
  /// `part` directive may spell its file that way.
  Uri Function(Uri) _fileOf = (Uri uri) => uri;

  /// Compiles the module [rawArgs] describe. Returns the exit code, with the
  /// diagnostics in [log] when it is not 0.
  ///
  /// A compile that throws anything but a [FormatException] (a request the
  /// tool refuses) is an internal error, not a diagnostic of the program: the
  /// state it used is dropped and the request is compiled once more from a
  /// fresh state. Only when that throws too does the request fail, with both
  /// traces.
  ///
  /// After each request in which the process holds more than
  /// [evictOthersAboveMb], the states of other targets and environments are
  /// dropped, and the one in use stays. Over [maxRssMb] they are dropped
  /// too, and the request's own when it is the only one kept: a worker over
  /// that budget with one state starts over. With [timing] the request's
  /// timing line goes to stderr.
  Future<int> compile(
    List<String> rawArgs,
    Map<String, Uint8List> digests,
    StringBuffer log,
  ) async {
    final WorkerTiming? timing = _timing = this.timing
        ? WorkerTiming(_tool)
        : null;
    _stateKey = _rssMbForTest = _moduleInUse = null;
    var code = 1;
    try {
      return code = await _compileOnce(rawArgs, digests, log);
    } finally {
      _requests++;
      final int? hard = maxRssMb;
      final int? soft = evictOthersAboveMb;
      final int? forTest = _rssMbForTest;
      final int rss = forTest != null
          ? forTest << 20
          : hard != null || soft != null || timing != null
          ? ProcessInfo.currentRss
          : 0;
      final ({String flag, int megabytes, bool inUse})? over =
          hard != null && rss > hard << 20
          ? (flag: '--max-rss-mb', megabytes: hard, inUse: true)
          : soft != null && rss > soft << 20
          ? (flag: '--evict-others-above-mb', megabytes: soft, inUse: false)
          : null;
      if (over != null) {
        final reason =
            'max-rss: the worker held ${rss >> 20} MB after a request, over '
            '${over.flag}=${over.megabytes}';
        // A request on a kept module uses no shared state. The soft budget
        // leaves kept modules: it is about targets and environments, and a
        // kept module is worth its memory only while it outlives the
        // requests for other modules between two of its own.
        final String? module = _moduleInUse;
        final String? inUse = module == null ? _stateKey : null;
        final List<String> others = [
          for (final String key in _states.keys)
            if (key != inUse) key,
        ];
        final List<String> otherModules = [
          if (over.inUse)
            for (final String key in _modules.keys)
              if (key != module) key,
        ];
        final bool alone = others.isEmpty && otherModules.isEmpty;
        for (final String key in others) {
          _drop(key, reason);
        }
        for (final String key in otherModules) {
          _dropModule(key, reason);
        }
        if (alone && over.inUse) {
          if (module != null) _dropModule(module, reason);
          if (inUse != null) _drop(inUse, reason);
        }
        if (!alone || over.inUse) {
          timing?.fact(
            'dropped',
            _states.isEmpty && _modules.isEmpty ? 'all' : 'others',
          );
        }
      }
      if (timing != null) {
        timing
          ..fact('exit', code)
          ..fact('rss', '${rss >> 20}MB');
        stderr.writeln(timing.line());
        _timing = null;
      }
    }
  }

  /// Drops the state the request being compiled used: its kept module's, or
  /// the shared state of [key].
  void _dropUsed(String key, String reason) {
    if (_moduleInUse case final String module) {
      _dropModule(module, reason);
    } else {
      _drop(key, reason);
    }
  }

  /// [compile], less the bookkeeping every request ends with: the memory
  /// budget and the timing line.
  Future<int> _compileOnce(
    List<String> rawArgs,
    Map<String, Uint8List> digests,
    StringBuffer log,
  ) async {
    try {
      final List<String>? args = materializePackageConfig(rawArgs, log);
      if (args == null) return 64;
      final request = Request(args);
      _timing?.subject = request.label.isNotEmpty
          ? request.label
          : '${request.output}';
      final String key = _stateKey = request.stateKey;
      _rssMbForTest = request.rssMbForTest;
      final List<String> served = [...?_served[key]];
      final first = StringBuffer();
      final Object error;
      final StackTrace stack;
      try {
        final int code = await _attempt(request, digests, first);
        log.write(first);
        if (request.poisonStateForTest) _poisoned.add(key);
        return code;
      } on FormatException {
        rethrow;
      } catch (e, s) {
        (error, stack) = (e, s);
      }
      final String firstLine = '$error'.split('\n').first;
      _dropUsed(
        key,
        'retry: an internal front-end error, compiled again from a fresh '
        'state ($firstLine)',
      );
      _timing?.lap('failed');
      final second = StringBuffer();
      try {
        final watch = Stopwatch()..start();
        final int code = await _attempt(request, digests, second);
        log.write(second);
        stderr.writeln(
          '$_tool: an internal error of the front end; the same request '
          'compiled from a fresh state in ${watch.elapsedMilliseconds} ms '
          '(exit $code). To reproduce it, replay in one worker the requests '
          'that state served, oldest first, then this one.\n'
          '  request: ${request.output}\n'
          '${[for (final String output in served) '  served before: $output\n'].join()}'
          '  error: $error\n$stack',
        );
        // One line on the action's own output, so whoever builds sees it.
        final notice =
            '$_tool: recovered from an internal front-end error in '
            '${request.output} by compiling it again from a fresh state; '
            '${persistent ? 'the details are in the DartKernel worker log '
                      '(bazel-workers/ in the output base)' : 'the details are above'}. '
            'Please report it.';
        if (persistent) {
          log.writeln(notice);
        } else {
          stderr.writeln(notice);
        }
        return code;
      } on FormatException {
        rethrow;
      } catch (e, s) {
        _dropUsed(
          key,
          'failed: the previous request threw from a fresh state too '
          '($firstLine)',
        );
        log.writeln(
          '$_tool: $error\n$stack\n'
          '$_tool: the same request from a fresh state failed too: $e\n$s',
        );
        return 1;
      }
    } on FormatException catch (e) {
      log.writeln('$_tool: ${e.message}');
      return 64;
    }
  }

  /// One compile of [request], its diagnostics and the front end's prints in
  /// [log].
  ///
  /// A fix-up (`--fixup-of`) copies the shared module when the flavour
  /// compiles it to the same bytes, and compiles it otherwise.
  Future<int> _attempt(
    Request request,
    Map<String, Uint8List> digests,
    StringBuffer log,
  ) async {
    if (request.fixupOf case final FixupOf of) {
      final String? reason = fixupReason(
        of,
        request.fixupDeps,
        request.fixupDepDigests,
        request.defines,
        request.inputModules,
        request.inputLibraryDigests,
      );
      _timing?.fact('fixup', reason == null ? fixupCopied : fixupCompiled);
      if (reason == null) {
        copyShared(
          of,
          kmod: request.output!,
          outline: request.outline,
          excluded: request.excluded,
          digests: request.libraryDigests,
        );
        // Every input decided the copy.
        _writeUnused(request, const []);
        File(request.fixupMarker!).writeAsStringSync('$fixupCopied\n');
        return 0;
      }
      _timing?.reason(reason);
    }
    _envReads = EnvReads();
    // The front end prints when it resets its state. In a worker, stdout
    // is the protocol's channel, so a print goes to the log instead.
    final int code = await runZoned(
      () => _compile(request, digests, log),
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, String line) => log.writeln(line),
      ),
    );
    if (code == 0 && verifyDepEdit && _seedReport != null) {
      final String? difference = await _verifySeeded(request, digests);
      if (difference != null) {
        log.writeln(difference);
        return 1;
      }
    }
    if (code == 0) {
      if (request.envRecord case final String path) _envReads.write(path);
      if (request.fixupMarker case final String path) {
        final bool same = sameAsShared(
          request.fixupOf!,
          kmod: request.output!,
          outline: request.outline,
          excluded: request.excluded,
          digests: request.libraryDigests,
        );
        File(path).writeAsStringSync('${same ? fixupSame : fixupCompiled}\n');
      }
    }
    return code;
  }

  /// Compiles [request], which was compiled from a seed, once more from
  /// scratch in a worker that keeps nothing, into a directory beside its
  /// output, and compares every file of both. Null when they are the same;
  /// else what differs, the seed and the dependency libraries that changed.
  Future<String?> _verifySeeded(
    Request request,
    Map<String, Uint8List> digests,
  ) async {
    final String scratch = '${request.output}.verify';
    if (Directory(scratch).existsSync()) {
      Directory(scratch).deleteSync(recursive: true);
    }
    const outputs = {
      '--output',
      '--output-outline',
      '--excluded-output',
      '--unused-inputs-list',
      '--output-library-digests',
    };
    final args = <String>[];
    final pairs = <(String, String)>[];
    for (final (int i, String arg) in request.arguments.indexed) {
      if (i > 0 && outputs.contains(request.arguments[i - 1])) {
        final String copy = '$scratch/${pairs.length}';
        pairs.add((arg, copy));
        args.add(copy);
      } else {
        args.add(arg);
      }
    }
    final log = StringBuffer();
    final int code = await Compiler(
      timing: false,
      keepModuleMinSources: keepModuleMinSources,
    )._attempt(Request(args), digests, log);
    if (code != 0) {
      return '$_tool: --verify-dep-edit: the compile from scratch of '
          '${request.output} failed (exit $code) where the seeded one '
          'succeeded.\n$log  $_seedReport';
    }
    final differ = <String>[];
    for (final (String original, String copy) in pairs) {
      final Map<String, Uint8List> was = _filesBelow(original);
      final Map<String, Uint8List> now = _filesBelow(copy);
      for (final String name in {...was.keys, ...now.keys}.toList()..sort()) {
        final Uint8List? a = was[name];
        final Uint8List? b = now[name];
        if (a == null || b == null || !_sameObjects(a, b)) {
          differ.add(
            '$original${name.isEmpty ? '' : '/$name'} '
            '(${a == null ? 'missing' : '${a.length} bytes'} seeded, '
            '${b == null ? 'missing' : '${b.length} bytes'} from scratch)',
          );
        }
      }
    }
    if (differ.isEmpty) {
      Directory(scratch).deleteSync(recursive: true);
      return null;
    }
    return '$_tool: --verify-dep-edit: the compile of ${request.output} from '
        'a seed differs from a compile from scratch (kept in $scratch):\n'
        '  ${differ.join('\n  ')}\n  $_seedReport\n'
        '  the request: ${request.arguments.join(' ')}';
  }

  /// The files at [path], by their path below it (a file by itself is `''`).
  Map<String, Uint8List> _filesBelow(String path) {
    if (File(path).existsSync()) return {'': File(path).readAsBytesSync()};
    final directory = Directory(path);
    if (!directory.existsSync()) return const {};
    return {
      for (final File file
          in directory.listSync(recursive: true).whereType<File>())
        posixPath(file.path.substring(path.length + 1)): file.readAsBytesSync(),
    };
  }

  List<int> _digest(String path, Map<String, Uint8List> digests) =>
      digests[path] ??
      (persistent ? sha256Of(File(path).readAsBytesSync()) : const [0]);

  Future<int> _compile(
    Request r,
    Map<String, Uint8List> digests,
    StringBuffer log, {
    _Mode mode = _Mode.auto,
  }) async {
    final Uri platform = _fileUri(r.platform!);
    final declared = <Uri>{
      platform,
      _fileUri(r.packages!),
      for (final String path in r.inputSources) _fileUri(path),
    };
    final inputDigests = <Uri, List<int>>{
      platform: _digest(r.platform!, digests),
    };
    // Each dependency module: its outline, and the sources it left out, which
    // an entry compiles from source when it reaches them.
    final outlineOf = <String, Uri>{};
    final stagedOf = <String, List<Uri>>{};
    final stagedRoots = <Uri>[];
    // Each source a dependency module left out, by its key: the module's
    // directory and the reason it gave.
    final depLeftOut = <String, ({String dir, String reason})>{};
    // Each dependency module's index, as read: a kept module is kept by it.
    final indexes = <String>[];
    // The declared directories, and the modules their outlines carry.
    final InputModules depModules = expandInputModules(r.inputModules);
    final parsedIndexes = <String, Map<String, dynamic>>{};
    for (final String dir in depModules.dirs) {
      final String text = File('$dir/index.json').readAsStringSync();
      indexes.add(text);
      final index = parsedIndexes[dir] =
          jsonDecode(text) as Map<String, dynamic>;
      if (index['outline'] case final String name) {
        final Uri uri = outlineOf[dir] = _fileUri('$dir/$name');
        declared.add(uri);
        // A carried module is named by its digest: no file to hash.
        final String? id = depModules.ids[dir];
        inputDigests[uri] = id != null
            ? _unhex(id)
            : _digest('$dir/$name', digests);
      }
      final List<String> staged = (index['excluded'] as List).cast<String>();
      final reasons = (index['reasons'] as Map<String, dynamic>?) ?? const {};
      for (final String key in staged) {
        depLeftOut[key] = (
          dir: dir,
          reason: reasons[key] as String? ?? 'left out for the target',
        );
      }
      if (r.entry && staged.isNotEmpty) {
        stagedRoots.add(Uri.base.resolveUri(Uri.directory('$dir/sources')));
        stagedOf[dir] = [
          for (final String key in staged) _fileUri('$dir/sources/$key'),
        ];
        declared.addAll(stagedOf[dir]!);
      }
    }
    // The output must not depend on the order the build names the inputs in.
    final List<Uri> outlines = outlineOf.values.toList()
      ..sort((a, b) => '$a'.compareTo('$b'));
    final files = _DeclaredFileSystem(declared);
    // A staged source comes first, as the copy its own module compiled from.
    final fileSystem = MultiRootFileSystem(r.scheme, [
      ...stagedRoots,
      ...r.roots,
    ], files);
    final flags = TargetFlags(trackCreationLocations: r.trackWidgetCreation);
    Target newTarget() => switch (r.target) {
      'vm' => _RecordingVmTarget(flags),
      'flutter' => _RecordingFlutterTarget(flags),
      _ => throw FormatException('unknown target: ${r.target}'),
    };
    final String stateKey = r.stateKey;
    final WorkerTiming? timing = _timing;

    // A module the worker keeps (see [_ModuleState]): the request is compiled
    // on the state of its last compile when everything but the module's own
    // sources is as it was, and only the sources that changed are compiled
    // again. Otherwise it starts over from a state of its own.
    String? moduleId = mode != _Mode.shared && _keepsModule(r)
        ? r.output!
        : null;
    String? moduleKey;
    String? ownKey;
    _ModuleState? seedFrom;
    final seedChanged = <Uri>{};
    Map<String, String>? sourceDigests;
    _ModuleState? module;
    var moduleBytes = 0;
    var rssBefore = 0;
    final changed = <Uri>{};
    var changedSources = 0;
    if (moduleId != null) {
      final List<int> packagesDigest = _digest(r.packages!, digests);
      moduleKey = _moduleKey(r, inputDigests, indexes, packagesDigest);
      ownKey = _ownKey(r, inputDigests[platform]!, packagesDigest);
      // A module that leaves a library out compiles twice, which a kept
      // state does not do: it is compiled as every other module is.
      if (_unkeepable[moduleId] == moduleKey) moduleId = null;
    }
    _moduleInUse = moduleId;
    if (moduleId != null) {
      sourceDigests = {
        for (final String path in r.inputSources)
          _posix(path): _hex(_digest(path, digests)),
      };
      final LruEntry<_ModuleState>? taken = _modules.take(moduleId);
      final _ModuleState? previous = taken?.value;
      moduleBytes = taken?.bytes ?? 0;
      rssBefore = ProcessInfo.currentRss;
      String? why = _droppedModules.remove(moduleId);
      if (previous != null && previous.key != moduleKey) {
        why =
            "module-inputs: an input other than the module's own sources "
            'changed (a dependency, the SDK, an option or the list of '
            'sources)';
        moduleBytes = 0;
        if (depEditSeed && previous.ownKey != ownKey) {
          timing?.fact('seedskip', 'own-key: the module itself changed');
        } else if (depEditSeed) {
          seedFrom = previous;
          for (final MapEntry(key: String path, value: String digest)
              in sourceDigests.entries) {
            if (previous.sources[path] == digest) continue;
            final Uri file = _fileUri(path);
            seedChanged.add(file);
            for (final Uri root in r.roots) {
              if ('$file'.startsWith('$root')) {
                seedChanged.add(
                  Uri.parse(
                    '${r.scheme}:///${'$file'.substring('$root'.length)}',
                  ),
                );
              }
            }
          }
        }
      } else if (previous != null) {
        module = previous;
        for (final MapEntry(key: String path, value: String digest)
            in sourceDigests.entries) {
          if (previous.sources[path] == digest) continue;
          changedSources++;
          final Uri file = _fileUri(path);
          changed.add(file);
          for (final Uri root in r.roots) {
            final String prefix = '$root';
            if ('$file'.startsWith(prefix)) {
              changed.add(
                Uri.parse('${r.scheme}:///${'$file'.substring(prefix.length)}'),
              );
            }
          }
        }
      }
      if (timing != null) {
        timing.fact('state', module != null ? 'module-kept' : 'module-fresh');
        if (module == null) {
          timing.reason(
            why ??
                'module-new: the first request for this module (the worker '
                    'keeps up to ${_modules.budgetBytes >> 20} MB of modules)',
          );
        }
      }
    }
    timing?.lap('read');
    if (moduleId == null) {
      if (_states.containsKey(stateKey)) {
        if (_poisoned.contains(stateKey)) {
          throw StateError('the front-end state was poisoned by a test');
        }
        timing?.fact('state', 'kept');
      } else {
        _served.remove(stateKey);
        _poisoned.remove(stateKey);
        final String? dropped = _dropped.remove(stateKey);
        if (timing != null) {
          timing
            ..fact('state', 'fresh')
            ..reason(
              dropped ??
                  (_requests == 0
                      ? 'cold-start: the first request of this worker'
                      : 'new: the first request for this target and '
                            'environment (the worker keeps $_maxStates)'),
            );
        }
      }
      (_served[stateKey] ??= []).add(r.output!);
      if (_served[stateKey]!.length > _maxServed) {
        _served[stateKey]!.removeAt(0);
      }
    }
    timing?.fact('outlines', outlines.length);
    _seedReport = null;
    if (seedFrom != null) {
      module = await _seedModule(
        r,
        seedFrom,
        platform,
        outlines,
        inputDigests,
        files,
        fileSystem,
        newTarget,
        seedChanged,
        moduleKey!,
        ownKey!,
        sourceDigests!,
      );
      timing?.lap('seed');
    }
    final sourceSet = r.sources.toSet();
    final leftOut = <Uri, _LeftOut>{};
    // The libraries a seed holds come from kernels, which know nothing of
    // their parts: a part is no entry point of them, the library is.
    var entryPoints = r.entry
        ? r.sources
        : module != null && module.seeded
        ? ([for (final Library library in module.libraries) library.importUri]
            ..sort((a, b) => '$a'.compareTo('$b')))
        : (r.sources.toList()..sort((a, b) => '$a'.compareTo('$b')));

    while (true) {
      final out = StringBuffer();
      final errors = <fe.CfeDiagnosticMessage>[];
      final fe.InitializedCompilerState? kept = moduleId != null
          ? module?.state
          : _states.remove(stateKey);
      // What the front end had loaded of each input, to count what it loads.
      final List<Object?>? before = timing == null
          ? null
          : [for (final Uri dill in outlines) kept?.workerInputCache?[dill]];
      final fe.InitializedCompilerState state;
      if (module != null) {
        state = _reuseModule(
          module.state,
          _fileUri(r.packages!),
          fileSystem,
          newTarget(),
          outlines,
        );
        changed.forEach(state.incrementalCompiler!.invalidate);
        timing?.fact('changed', changedSources);
      } else {
        state = await fe.initializeIncrementalCompiler(
          // A kept module starts over from a state of its own.
          moduleId != null ? null : kept,
          {'target=${r.target}', 'track=${r.trackWidgetCreation}'},
          platform,
          _fileUri(r.packages!),
          null,
          outlines,
          inputDigests,
          newTarget(),
          fileSystem,
          r.experiments,
          false,
          // The front end keeps the map of the state it reuses, which holds
          // equal defines: [_recorder] finds the one it reads.
          RecordingDefines(r.defines),
          trackNeededDillLibraries: true,
        );
      }
      if (moduleId == null) {
        _states[stateKey] = state;
        while (_states.length > _maxStates) {
          _drop(
            _states.keys.first,
            'evicted: requests for $_maxStates other targets or environments '
            'came since (the worker keeps $_maxStates)',
          );
          timing?.count('evicted');
        }
      }
      if (timing != null) {
        timing.count('passes');
        if (moduleId == null &&
            kept != null &&
            !identical(kept.incrementalCompiler, state.incrementalCompiler)) {
          timing.reason(
            'reset: the front end started over (the platform or an '
            'option changed)',
          );
        }
        timing.count(
          'loaded',
          [
            for (final (int i, Uri dill) in outlines.indexed)
              if (!identical(before![i], state.workerInputCache?[dill])) dill,
          ].length,
        );
        timing.lap('init');
      }
      _keepOneOutlinePerLibrary(state, [platform, ...outlines]);
      state.options.onDiagnostic = (fe.CfeDiagnosticMessage message) {
        fe.printDiagnosticMessage(message, out.writeln);
        if (message.severity == fe.CfeSeverity.error) errors.add(message);
      };
      final compiler = state.incrementalCompiler!;
      final IncrementalCompilerResult result;
      // The libraries the front end reuses read the environment in the
      // compiles that built them, which the kept module recorded.
      if (module != null) _envReads.add(module.env);
      final RecordingDefines? recorder = _recorder(state);
      if (recorder == null) _envReads.all = true;
      recorder
        ?..read.clear()
        ..all = false
        ..armed = true;
      try {
        result = await compiler.computeDelta(
          entryPoints: entryPoints,
          fullComponent: true,
          trackNeededDillLibraries: true,
        );
      } finally {
        state.options.onDiagnostic = null;
        if (recorder != null) {
          recorder.armed = false;
          _envReads.addRecorded(recorder);
        }
      }
      timing?.lap('compile');
      final Component component = result.component;
      final Map<Uri, Uri> fromDill = state.libraryToInputDill!;
      final translator = await state.processedOpts.getUriTranslator();
      _fileOf = (Uri uri) => uri.isScheme('package')
          ? translator.translate(uri, false) ?? uri
          : uri;

      // The libraries this compile built from source, and which are the
      // module's own: its declared sources that no dependency defines.
      final List<Library> compiled = [
        for (final Library library in component.libraries)
          if (!library.importUri.isScheme('dart') &&
              !fromDill.containsKey(library.importUri))
            library,
      ];
      bool isOwn(Library library) =>
          r.entry || sourceSet.contains(library.importUri);
      final List<Library> own = compiled.where(isOwn).toList();
      final ownSet = own.toSet();
      final Set<Library> reused = Set.identity();
      if (module != null) {
        // The front end reuses a library of the last compile, the very
        // node, only when none of its sources changed; one that did is a
        // state gone wrong, and the request starts over.
        for (final Library library in own) {
          if (!module.libraries.contains(library)) continue;
          reused.add(library);
          if (_filesOf(library).any(changed.contains)) {
            _dropModule(
              moduleId!,
              'reused-wrong: the front end reused a library whose source '
              'changed; compiled again from a fresh state',
            );
            return await _compile(r, digests, log);
          }
        }
        _carryMetadata(component, module.metadata, module.libraries, reused);
        timing?.fact('reused', reused.length);
      }

      final List<String> misspelled = await _misspelled(
        [
          for (final Uri dill in outlines)
            state.workerInputCache![dill]!.component,
        ],
        compiled,
        fromDill,
        fileSystem,
      );
      if (misspelled.isNotEmpty) {
        misspelled.forEach(log.writeln);
        return 1;
      }
      final Map<Library, _Undeclared> undeclared = await _undeclared(
        r,
        own,
        fromDill,
        fileSystem,
        (Uri uri) => translator.translate(uri, false),
        depLeftOut,
      );
      // An entry may not leave anything out: an undeclared file fails it. A
      // library module leaves the library out, naming the import (another
      // target of a package split across targets may declare the file).
      if (r.entry && undeclared.isNotEmpty) {
        _reportUndeclared(r, undeclared, depLeftOut).forEach(log.writeln);
        return 1;
      }
      if (r.checkImports && leftOut.isEmpty) {
        final List<String> violations = await _layering(r, own, fileSystem);
        if (violations.isNotEmpty) {
          violations.forEach(log.writeln);
          return 1;
        }
      }
      timing?.lap('check');
      if (r.entry) {
        if (errors.isNotEmpty) {
          log.write(out);
          _explainLeftOut(r, errors, depLeftOut).forEach(log.writeln);
          return 1;
        }
      } else {
        final kept = <fe.CfeDiagnosticMessage>[];
        final Map<Library, String>? bad = _unfit(
          r,
          compiled,
          ownSet,
          errors,
          depLeftOut,
          {for (final e in undeclared.entries) e.key: e.value.reason},
          kept,
        );
        if (bad == null) {
          log.write(out);
          return 1;
        }
        // An error of a library the module would keep is the module's own
        // mistake: it fails here, where it is, rather than in every module
        // and executable that reaches the library.
        if (kept.isNotEmpty) {
          for (final fe.CfeDiagnosticMessage error in kept) {
            fe.printDiagnosticMessage(error, log.writeln);
          }
          return 1;
        }
        if (bad.isNotEmpty && moduleId != null) {
          _unkeepable[moduleId] = moduleKey!;
          while (_unkeepable.length > _maxDropped) {
            _unkeepable.remove(_unkeepable.keys.first);
          }
          return await _compile(r, digests, log, mode: _Mode.shared);
        }
        if (bad.isNotEmpty) {
          for (final MapEntry<Library, String> entry in bad.entries) {
            final Library library = entry.key;
            leftOut[library.importUri] = (
              reason: entry.value,
              files: _filesOf(library),
              sources: [
                library.importUri,
                for (final LibraryPart part in library.parts)
                  library.importUri.resolve(part.partUri),
              ],
            );
          }
          // Once more with exactly the libraries that are kept.
          entryPoints = [
            for (final Library library in own)
              if (!bad.containsKey(library)) library.importUri,
          ]..sort((a, b) => '$a'.compareTo('$b'));
          if (entryPoints.isNotEmpty) continue;
          // Nothing is kept: the module is empty.
          await _write(r, component, [], leftOut, fileSystem);
          _writeUnused(r, const []);
          timing?.lap('write');
          return 0;
        }
      }

      // An entry point a dependency module defines (an app's `lib/main.dart`
      // that its library lists) is not compiled again: the program's `main`
      // is that library's, under the library's own URI, and the link reaches
      // its module through the entry's imports.
      Library? linkedMain;
      Procedure? linkedMainProcedure;
      if (r.entry &&
          r.sources.isNotEmpty &&
          !own.any((l) => l.importUri == r.sources.first)) {
        linkedMain = _dependencyLibrary(r.sources.first, component, [
          for (final Uri dill in outlines)
            state.workerInputCache![dill]!.component,
        ]);
        if (linkedMain == null) {
          log.writeln(
            '$_tool: the entry point ${r.sources.first} is neither a source '
            'of this compile nor a library of a dependency module.',
          );
          return 1;
        }
        linkedMainProcedure = _mainOf(linkedMain);
        if (linkedMainProcedure == null) {
          log.writeln(
            '$_tool: the entry point ${linkedMain.importUri} declares no '
            'top-level `main`.',
          );
          return 1;
        }
      }

      final neededLibraries = <Library>{
        ...result.neededDillLibraries!,
        // The module that defines the entry point is needed whatever the
        // front end read of it: the program's `main` is there.
        if (linkedMain != null) linkedMain,
      };
      final needed = <Uri?>{
        for (final Library library in neededLibraries)
          fromDill[library.importUri],
        // The front end records what the libraries it compiled again used,
        // not what those it reused do: those are what the module's earlier
        // compiles recorded, against the same dependency outlines.
        ...?module?.needed,
      };
      // A constant of the module's own holds the values its class's const
      // constructor gave it, down its whole chain of super classes and
      // mixins: field initializers, initializer lists, defaults. The front
      // end marks a dependency needed when a constant reads one of its
      // static constants, not when it runs one of its constructors, so an
      // edit to a super class's const constructor in a module no other use
      // reaches would leave this module's constants stale. Read before the
      // write, which strips the libraries to their outline: a constant in a
      // body or in a non-const initializer is gone after it.
      //
      // The same walk collects what the module's own code names, bodies
      // included. With the names the module's own code looks up in scope
      // (`lookedUpNames`), it decides which library of a dependency whose
      // digests are inputs the module used (see [_usedOfDigests]); the
      // front end's own record is no guide there, as it holds every library
      // a barrel the module imports exports.
      final Map<String, _Listed> listed = {
        for (final MapEntry(key: String dir, value: String root)
            in r.inputLibraryDigests.entries)
          if (r.inputModules.contains(dir)) dir: _libraryList(root),
      };
      var named = const <Library>{};
      var constantClasses = const <Library>{};
      // What the walk and the scan below find in a library, for a kept
      // module: a library its next compile reuses finds the same.
      final Map<Library, _LibraryUses>? usesOf = moduleId != null
          ? Map.identity()
          : null;
      _LibraryUses? usesIn(Library library) => usesOf == null
          ? null
          : (usesOf[library] ??=
                (reused.contains(library) ? module?.uses[library] : null) ??
                _LibraryUses());
      if (leftOut.isEmpty &&
          (listed.isNotEmpty ||
              depModules.dirs.any((dir) => !needed.contains(outlineOf[dir])))) {
        final _ConstantClasses uses = usesOf == null
            ? _constantClasses(own)
            : _ConstantClasses.union([
                for (final Library library in own)
                  // Only the dependencies' libraries are kept: they are
                  // what is looked up, and they stay the same nodes while
                  // the module is kept, as its own need not.
                  usesIn(library)!.classes ??= _ConstantClasses.union(
                    [
                      _constantClasses([library]),
                    ],
                    (dependency) => fromDill.containsKey(dependency.importUri),
                  ),
              ]);
        for (final Library library in uses.libraries) {
          needed.add(fromDill[library.importUri]);
          neededLibraries.add(library);
        }
        named = uses.named;
        constantClasses = uses.libraries;
      }
      Set<String>? lookedUp;
      final exportsFrom = <String>{};
      if (leftOut.isEmpty && listed.isNotEmpty) {
        final dirOf = <Uri, String>{
          for (final MapEntry(key: String dir, value: Uri dill)
              in outlineOf.entries)
            dill: dir,
        };
        final names = <String>{};
        var complete = true;
        for (final Library library in own) {
          final _LibraryUses? uses = usesIn(library);
          final Set<String>? found = uses != null && uses.scanned
              ? uses.names
              : lookedUpNames(
                  library,
                  _filesOf(library),
                  (file) => switch (component.uriToSource[file]?.source) {
                    final Uint8List text when text.isNotEmpty => text,
                    _ => null,
                  },
                );
          uses
            ?..scanned = true
            ..names = found;
          if (found == null) {
            complete = false;
            break;
          }
          names.addAll(found);
          // A library that re-exports a dependency's library exports each
          // name it gains: the whole of that module's names counts.
          for (final LibraryDependency dependency in library.dependencies) {
            if (!dependency.isExport) continue;
            final Uri target = dependency.targetLibrary.importUri;
            if (dirOf[fromDill[target]] case final String dir) {
              exportsFrom.add(dir);
            }
          }
        }
        // A source with no text (none should be) leaves every dependency's
        // outline governing.
        if (complete) lookedUp = names;
      }

      final dirOfDill = <Uri, String>{
        for (final MapEntry(key: String dir, value: Uri dill)
            in outlineOf.entries)
          dill: dir,
      };
      final _ClosureRequest? closure = r.writeClosure && r.outline != null
          ? _ClosureRequest(
              depModules,
              {
                for (final MapEntry(key: Uri library, value: Uri dill)
                    in fromDill.entries)
                  if (dirOfDill[dill] case final String dir) '$library': dir,
              },
              {
                for (final String dir in depModules.dirs)
                  dir: indexRefs(parsedIndexes[dir]),
              },
              {
                for (final String dir in depModules.dirs)
                  if (isStaticIndex(parsedIndexes[dir])) dir,
              },
            )
          : null;
      _Written? written;
      await compiler.context.runInContext((_) async {
        _makeStable(component, compiled);
        if (!r.entry) component.setMainMethodAndMode(null, true);
        if (linkedMainProcedure != null) {
          component.setMainMethodAndMode(linkedMainProcedure.reference, true);
        }
        written = await _write(
          r,
          component,
          own,
          leftOut,
          fileSystem,
          linkedImports: [if (linkedMain != null) _key(linkedMain.fileUri, r)],
          previous: module?.written,
          reused: reused,
          keep: moduleId != null,
          closure: closure,
        );
      });
      // What was left out was decided on everything the first attempt read,
      // which the kept compile no longer shows: every input then counts as
      // used.
      if (leftOut.isNotEmpty) {
        _writeUnused(r, const []);
        timing?.lap('write');
        return 0;
      }
      final Map<String, _Used> used = switch (lookedUp) {
        final Set<String> names => _usedOfDigests(
          r,
          {...named, ...constantClasses, if (linkedMain != null) linkedMain},
          names,
          exportsFrom,
          listed,
          fromDill,
          outlineOf,
          state,
        ),
        null => const {},
      };
      // A declared directory also stands for the modules it carries and the
      // compile read: it is used when one of them is, and then what its own
      // library digests say of its own libraries is not the whole of it.
      bool carriesNeeded(String dir) => depModules
          .carriedBy(dir)
          .any((d) => d != dir && needed.contains(outlineOf[d]));
      _writeUnused(r, [
        for (final String dir in r.inputModules)
          ..._unusedOfModule(
            dir,
            r.inputLibraryDigests[dir],
            listed[dir],
            needed: needed.contains(outlineOf[dir]) || carriesNeeded(dir),
            readStaged: (stagedOf[dir] ?? const []).any(files.read.contains),
            used: carriesNeeded(dir) ? null : used[dir],
          ),
        if (r.entry)
          for (final String path in r.inputSources.toSet())
            if (!r.ownSourceFiles.contains(path) &&
                !files.read.contains(_fileUri(path)))
              path,
      ]);
      if (moduleId != null) {
        // What a module costs: what its compile added to the process when
        // it started over, at least what its sources are worth (see
        // [defaultModuleKbPerSource]); a kept module costs what it did.
        final int cost = moduleBytes > 0
            ? moduleBytes
            : max(
                ProcessInfo.currentRss - rssBefore,
                sourceDigests!.length * _moduleBytesPerSource,
              );
        final dropped = _modules.put(
          moduleId,
          _ModuleState(
            moduleKey!,
            state,
            sourceDigests!,
            Set.identity()..addAll(own),
            needed,
            Map.of(component.metadata),
            written,
            usesOf ?? const {},
            EnvReads()..add(_envReads),
            ownKey: ownKey ?? '',
            seeded: module?.seeded ?? false,
            inputs: {
              for (final Uri dill in outlines) dill: inputDigests[dill]!,
            },
          ),
          cost,
        );
        for (final String id in dropped) {
          _dropModule(
            id,
            'module-evicted: other kept modules came since and the worker '
            'keeps up to ${_modules.budgetBytes >> 20} MB of modules',
          );
          timing?.count('evicted');
        }
        timing?.fact(
          'modules',
          '${_modules.length}/${_modules.totalBytes >> 20}MB',
        );
      }
      timing?.lap('write');
      return 0;
    }
  }

  /// The module [from] was, compiled for [r] from a seed: its last kernels,
  /// loaded as modules beside the new dependency outlines in a front-end
  /// state of their own, with the libraries a dependency edit can reach (see
  /// [_probeAffected]) invalidated, so the front end compiles those and what
  /// imports them from source and leaves the rest as the kernels hold them.
  /// The caller finishes the request on that state as on a kept module's: the
  /// libraries of the kernels are the ones it reuses, and write the bytes they
  /// were written with.
  ///
  /// Null when the seed cannot decide, and the request starts over; the
  /// timing line says why (`seedskip`, `seedfail`).
  Future<_ModuleState?> _seedModule(
    Request r,
    _ModuleState from,
    Uri platform,
    List<Uri> outlines,
    Map<Uri, List<int>> inputDigests,
    _DeclaredFileSystem files,
    FileSystem fileSystem,
    Target Function() newTarget,
    Set<Uri> changedFiles,
    String moduleKey,
    String ownKey,
    Map<String, String> sourceDigests,
  ) async {
    final WorkerTiming? timing = _timing;
    final started = Stopwatch()..start();
    final _Written? last = from.written;
    if (last == null ||
        last.groups.isEmpty ||
        last.groups.values.any((_Kept kept) => kept.bytes == null) ||
        last.groups.values.fold(0, (n, kept) => n + kept.libraries.length) !=
            from.libraries.length) {
      timing?.fact('seedskip', 'no-kernels: the last compile kept none');
      return null;
    }
    if (from.uses.length != from.libraries.length ||
        from.uses.values.any((_LibraryUses uses) => !uses.scanned)) {
      timing?.fact('seedskip', 'no-used-sets: a library was never scanned');
      return null;
    }
    final seeds = <Uri>[];
    final digests = {...inputDigests};
    // Only an outline whose digest changed can hold a library that did.
    final List<Uri> edited = [
      for (final Uri dill in outlines)
        if (!_sameObjects(from.inputs[dill], inputDigests[dill])) dill,
    ];
    final Map<Uri, Library> oldDeps = {
      for (final Uri dill in edited)
        if (from.state.workerInputCache![dill] case final input?)
          for (final Library library in input.component.libraries)
            library.importUri: library,
    };
    final Map<Uri, String> oldHash = {
      for (final MapEntry(key: Uri uri, value: Library library)
          in oldDeps.entries)
        uri: _outlineHash(library),
    };
    try {
      // The decision first, on the new outlines alone: what the seeds cost to
      // load (a kernel each, digested and read) is not spent on a module the
      // closure sends back to start over.
      final fe.InitializedCompilerState decision = await fe
          .initializeIncrementalCompiler(
            null,
            {'target=${r.target}', 'track=${r.trackWidgetCreation}'},
            platform,
            _fileUri(r.packages!),
            null,
            outlines,
            inputDigests,
            newTarget(),
            fileSystem,
            r.experiments,
            false,
            RecordingDefines(r.defines),
            trackNeededDillLibraries: true,
          );
      final cache = decision.workerInputCache!;
      final changed = <Uri>{};
      // The libraries of [changed], and those whose classes only moved in
      // their source: what is copied out of them (a mixin's members, with
      // their offsets) is different too.
      final copied = <Uri>{};
      final newUris = <Uri>{};
      for (final Uri dill in edited) {
        for (final Library library in cache[dill]!.component.libraries) {
          newUris.add(library.importUri);
          if (oldHash[library.importUri] != _outlineHash(library)) {
            changed.add(library.importUri);
          }
          final Library? before = oldDeps[library.importUri];
          if (before == null || offsetsOf(before) != offsetsOf(library)) {
            copied.add(library.importUri);
          }
        }
      }
      changed.addAll(oldDeps.keys.where((Uri uri) => !newUris.contains(uri)));
      copied.addAll(changed);
      final Set<Uri> affected = await _probeAffected(
        from,
        oldDeps,
        cache,
        outlines,
        changed,
        copied,
        changedFiles,
        fileSystem,
      );
      // A library that keeps its offsets (it declares a class that can be
      // mixed in) is written from the compile that made it.
      for (final Library library in from.libraries) {
        if (library.classes.any(canBeMixedIn)) affected.add(library.importUri);
      }
      // A named mixin application (`class A = B with M;`) of a changed
      // dependency's mixin is written with the canonical names the compile
      // that made it had loaded, which a state started from a seed has not
      // (the kernels differ in that table alone): start over.
      for (final Library library in from.libraries) {
        for (final Class declared in library.classes) {
          final Class? mixin = declared.isAnonymousMixin
              ? null
              : _appliedMixin(declared);
          if (mixin != null &&
              copied.contains(mixin.enclosingLibrary.importUri)) {
            timing?.fact(
              'seedskip',
              'mixin-application: ${declared.name} of ${library.importUri}',
            );
            return null;
          }
        }
      }
      final Set<Uri> closure = _importerClosure(from.libraries, affected);
      timing
        ?..fact('seedclosure', '${closure.length}/${from.libraries.length}')
        ..fact('seedaffected', affected.length)
        ..fact('seedchanged', changed.length);
      if (closure.length * 100 >
          depEditClosurePercent * from.libraries.length) {
        // What imports an affected library compiles again: past that share
        // of the module, starting over costs about what the seed does.
        timing?.fact('seedskip', 'closure: over $depEditClosurePercent%');
        return null;
      }
      timing?.fact('seeddecide', '${started.elapsedMilliseconds}ms');
      for (final (int i, _Kept kept) in last.groups.values.indexed) {
        final seed = Uri.parse('file:///rdf-seed/$i.dill');
        seeds.add(seed);
        files.memory[seed] = kept.bytes!;
        files.declared.add(seed);
        digests[seed] = sha256Of(kept.bytes!);
      }
      final fe.InitializedCompilerState state = await fe
          .initializeIncrementalCompiler(
            null,
            {'target=${r.target}', 'track=${r.trackWidgetCreation}'},
            platform,
            _fileUri(r.packages!),
            null,
            [...outlines, ...seeds],
            digests,
            newTarget(),
            fileSystem,
            r.experiments,
            false,
            RecordingDefines(r.defines),
            trackNeededDillLibraries: true,
          );
      _keepOneOutlinePerLibrary(state, [platform, ...outlines, ...seeds]);
      final compiler = state.incrementalCompiler!;
      final List<Uri> entries = [
        // The libraries, not the sources: a part file is not an entry.
        for (final Library library in from.libraries) library.importUri,
      ]..sort((a, b) => '$a'.compareTo('$b'));
      // The front end decides what to reuse before it loads the modules it
      // is given, so the first compile only loads the seed, and the second
      // one invalidates (as a hot reload does).
      await compiler.computeDelta(
        entryPoints: entries,
        fullComponent: true,
        trackNeededDillLibraries: true,
      );
      timing?.fact('seedload', '${started.elapsedMilliseconds}ms');
      affected.forEach(compiler.invalidate);
      final errors = <fe.CfeDiagnosticMessage>[];
      state.options.onDiagnostic = (fe.CfeDiagnosticMessage message) {
        if (message.severity == fe.CfeSeverity.error) errors.add(message);
      };
      final IncrementalCompilerResult result;
      try {
        result = await compiler.computeDelta(
          entryPoints: entries,
          fullComponent: true,
          trackNeededDillLibraries: true,
        );
      } finally {
        state.options.onDiagnostic = null;
      }
      final Component component = result.component;
      final Set<Uri> ownUris = {
        for (final Library library in from.libraries) library.importUri,
      };
      final List<Library> own = [
        for (final Library library in component.libraries)
          if (ownUris.contains(library.importUri)) library,
      ];
      if (errors.isNotEmpty || own.length != ownUris.length) {
        // The request compiles from scratch and reports what is wrong, as it
        // would without the seed.
        timing?.fact(
          'seedskip',
          'errors: the seed compile ${errors.isNotEmpty ? 'failed' : 'lost a library'}',
        );
        return null;
      }
      final Set<Library> seedNodes = Set.identity()
        ..addAll([
          for (final Uri seed in seeds)
            ...state.workerInputCache![seed]!.component.libraries,
        ]);
      final Set<Library> unaffected = Set.identity()
        ..addAll(own.where(seedNodes.contains));
      timing
        ?..fact('seedlibs', '${own.length}/${ownUris.length}')
        ..fact('seedrecompiled', own.length - unaffected.length);
      // What the last compile wrote and found of each library the seed
      // keeps, by its new node.
      final _Written written = _Written(component);
      final position = <Library, int>{
        for (final (int i, Library library) in component.libraries.indexed)
          library: i,
      };
      final uses = Map<Library, _LibraryUses>.identity();
      final byUri = {
        for (final Library library in own) library.importUri: library,
      };
      for (final Library old in from.libraries) {
        final Library? now = byUri[old.importUri];
        if (now == null || !unaffected.contains(now)) continue;
        final _LibraryUses before = from.uses[old]!;
        // Its constant classes name nodes of the old outlines: found again.
        uses[now] = _LibraryUses()
          ..scanned = true
          ..names = before.names;
        if (last.digests[old] case final _Kept kept?) {
          written.digests[now] = _Kept(
            [now],
            const [],
            digest: kept.digest,
            whole: kept.whole,
          );
        }
      }
      for (final _Kept kept in last.groups.values) {
        final List<Library> now = [
          for (final Library library in kept.libraries)
            byUri[library.importUri]!,
        ];
        if (!now.every(unaffected.contains)) continue;
        // Keyed by the first library by file, as [_write] looks a group up:
        // the order of the component is not the order of the seed's.
        now.sort(_byFile);
        written.groups[now.first] = _Kept(
          now,
          const [],
          bytes: kept.bytes,
          anyOrder: true,
        );
      }
      final Set<Uri?> needed = {
        for (final Uri? dill in from.needed)
          if (dill != null && outlines.contains(dill)) dill,
        for (final Library library in result.neededDillLibraries!)
          if (state.libraryToInputDill![library.importUri] case final Uri dill
              when outlines.contains(dill))
            dill,
      };
      _seedReport =
          'seed: ${affected.length} affected of ${own.length} libraries '
          '(${[...affected.map((Uri u) => u.pathSegments.last)].take(8).join(', ')}), '
          'dependency libraries changed: '
          '${[...changed.map((Uri u) => '$u')].take(8).join(', ')}';
      timing?.fact('seed', depEditRule);
      return _ModuleState(
        moduleKey,
        state,
        sourceDigests,
        Set.identity()..addAll(own),
        needed,
        Map.of(component.metadata),
        written,
        uses,
        EnvReads()..add(from.env),
        ownKey: ownKey,
        seeded: true,
        inputs: {for (final Uri dill in outlines) dill: inputDigests[dill]!},
      );
    } on Object catch (error) {
      timing?.fact('seedskip', 'failed: ${error.runtimeType}');
      return null;
    } finally {
      timing?.fact('seedms', '${started.elapsedMilliseconds}ms');
      for (final Uri seed in seeds) {
        files.memory.remove(seed);
        files.declared.remove(seed);
      }
    }
  }

  /// The libraries of [from] a request invalidates under [depEditRule], of
  /// the dependency libraries in [changed] (by import URI, with their older
  /// outlines in [oldDeps] and the ones [outlines] load in [cache]) and the
  /// sources in [changedFiles].
  Future<Set<Uri>> _probeAffected(
    _ModuleState from,
    Map<Uri, Library> oldDeps,
    Map<Uri, WorkerInputComponent> cache,
    List<Uri> outlines,
    Set<Uri> changed,
    Set<Uri> copied,
    Set<Uri> changedFiles,
    FileSystem fileSystem,
  ) async {
    final affected = <Uri>{
      for (final Library library in from.libraries)
        if (_filesOf(library).any(changedFiles.contains)) library.importUri,
    };
    if (depEditRule == 'direct') {
      for (final Library library in from.libraries) {
        final named = _NamedLibraries()..collect(library);
        if (named.libraries.any((l) => changed.contains(l.importUri)) ||
            library.dependencies.any(
              (d) => changed.contains(d.targetLibrary.importUri),
            )) {
          affected.add(library.importUri);
        }
      }
      return affected;
    }
    if (depEditRule != 'used' && depEditRule != 'used-no-negative') {
      throw ArgumentError('unknown --dep-edit-rule=$depEditRule');
    }
    final newDeps = <Uri, Library>{
      for (final Uri dill in outlines)
        for (final Library library in cache[dill]!.component.libraries)
          library.importUri: library,
    };
    final changedDecls = <String>{};
    final gone = <String>{}; // names of declarations that changed or went
    final added = <String>{};
    final renamed = <Uri>{}; // libraries whose exported names changed
    final interfaces = InterfaceChanges();
    for (final Uri uri in changed) {
      final Library? before = oldDeps[uri];
      final Library? after = newDeps[uri];
      interfaces.compare(uri, before, after);
      final Map<String, String> was = before == null
          ? {}
          : declarationTexts(before);
      final Map<String, String> now = after == null
          ? {}
          : declarationTexts(after);
      for (final String key in {...was.keys, ...now.keys}) {
        if (was[key] == now[key]) continue;
        changedDecls.add('$uri|$key');
        final String name = key.substring(key.lastIndexOf(' ') + 1);
        (was.containsKey(key) ? gone : added).add(name);
        if (key.startsWith('extension ') && !key.startsWith('extension type')) {
          for (final Library? library in [before, after]) {
            for (final Extension extension
                in library?.extensions ?? <Extension>[]) {
              if ('extension ${extension.name}' != key) continue;
              for (final ExtensionMemberDescriptor member
                  in extension.memberDescriptors) {
                (was.containsKey(key) ? gone : added).add(member.name.text);
              }
            }
          }
        }
      }
      final oldNames = <String>{
        for (final ExportedName e
            in before == null ? [] : exportedNames(before))
          '${e.name} ${e.kind} ${e.declaring}',
      };
      final newNames = <String>{
        for (final ExportedName e in after == null ? [] : exportedNames(after))
          '${e.name} ${e.kind} ${e.declaring}',
      };
      for (final String entry in oldNames.difference(newNames)) {
        gone.add(entry.split(' ').first);
      }
      for (final String entry in newNames.difference(oldNames)) {
        added.add(entry.split(' ').first);
      }
      if (oldNames.length != newNames.length ||
          !oldNames.containsAll(newNames)) {
        renamed.add(uri);
      }
    }
    if (interfaces.any) {
      interfaces.follow([...newDeps.values, ...oldDeps.values]);
      changedDecls.addAll(interfaces.reached);
    }
    final Set<String> names = depEditRule == 'used'
        ? {...gone, ...added, ...interfaces.memberNames}
        : gone;
    _timing
      ?..fact('seeddecls', changedDecls.length)
      ..fact('seednames', '+${added.length}-${gone.length}');
    // The names of a library reach another through an import, and through
    // the exports of the libraries between them: only a library with an
    // import or an export of one of [seen] can find a name that is new or
    // gone, so only those are read for the names they look up.
    final Set<Uri> seen = {...changed};
    final exporters = <Uri, List<Uri>>{};
    final importers = <Uri, List<Uri>>{};
    for (final Library library in [
      ...from.libraries,
      ...newDeps.values,
      ...oldDeps.values,
    ]) {
      for (final LibraryDependency dependency in library.dependencies) {
        (importers[dependency.targetLibrary.importUri] ??= []).add(
          library.importUri,
        );
        if (dependency.isExport) {
          (exporters[dependency.targetLibrary.importUri] ??= []).add(
            library.importUri,
          );
        }
      }
    }
    final List<Uri> queue = [...seen];
    while (queue.isNotEmpty) {
      for (final Uri exporter in exporters[queue.removeLast()] ?? <Uri>[]) {
        if (seen.add(exporter)) queue.add(exporter);
      }
    }
    // A type reaches a library through the signatures of what it imports, so
    // a changed interface can be met by any library that imports its library,
    // again and again. A changed header (a supertype, a bound) or a member
    // that is used without its name changes what a library infers from a type
    // it never names: those libraries are all compiled again.
    final Set<Uri> typeSeen = _importersOf(interfaces.libraries, importers);
    final Set<Uri> wide = interfaces.implicitChanged
        ? typeSeen
        : _importersOf({
            for (final String key in interfaces.headersReached)
              Uri.parse(key.substring(0, key.indexOf('|'))),
          }, importers);
    _timing?.fact('seedtypes', '${typeSeen.length}/${wide.length}');
    final refsWatch = Stopwatch();
    final scanWatch = Stopwatch();
    for (final Library library in from.libraries) {
      if (affected.contains(library.importUri)) continue;
      if (wide.contains(library.importUri) || _copiesFrom(library, copied)) {
        affected.add(library.importUri);
        continue;
      }
      // What a library exports of another's names changes with them.
      if (library.dependencies.any(
        (d) => d.isExport && renamed.contains(d.targetLibrary.importUri),
      )) {
        affected.add(library.importUri);
        continue;
      }
      refsWatch.start();
      final refs = _ReferencedDecls()..collect(library);
      final bool refers = refs.keys.any(changedDecls.contains);
      refsWatch.stop();
      if (refers) {
        affected.add(library.importUri);
        continue;
      }
      if (!typeSeen.contains(library.importUri) &&
          !library.dependencies.any(
            (d) => seen.contains(d.targetLibrary.importUri),
          )) {
        continue;
      }
      scanWatch.start();
      final sources = <Uri, Uint8List>{
        for (final Uri file in _filesOf(library))
          file: await fileSystem.entityForUri(file).readAsBytes(),
      };
      final Set<String>? identifiers = identifiersOf(
        _filesOf(library),
        (file) => sources[file],
      );
      scanWatch.stop();
      if (identifiers == null || identifiers.any(names.contains)) {
        affected.add(library.importUri);
      }
    }
    _timing
      ?..fact('seedrefs', '${refsWatch.elapsedMilliseconds}ms')
      ..fact('seedscan', '${scanWatch.elapsedMilliseconds}ms');
    return affected;
  }

  /// The mixin [declared] applies, if it does.
  Class? _appliedMixin(Class declared) =>
      declared.mixedInClass ??
      (declared.isEliminatedMixin && declared.implementedTypes.isNotEmpty
          ? declared.implementedTypes.last.classNode
          : null);

  /// Whether a class of [library] holds a copy of something a library of
  /// [changed] declares, with its file offsets, whatever else changed: a mixin
  /// applied in its chain of superclasses (the front end copies the mixin's
  /// members into the application class), or a superclass of that chain that
  /// declares a constructor with a default value (a forwarding constructor
  /// or a super parameter copies it). Such a library names nothing that
  /// changed, so only its kernel says so.
  bool _copiesFrom(Library library, Set<Uri> changed) {
    for (final Class declared in library.classes) {
      for (Class? at = declared; at != null; at = at.superclass) {
        final Class? mixin = _appliedMixin(at);
        if (mixin != null &&
            changed.contains(mixin.enclosingLibrary.importUri)) {
          return true;
        }
        final Class? parent = at.superclass;
        if (parent != null &&
            changed.contains(parent.enclosingLibrary.importUri) &&
            parent.constructors.any(
              (Constructor constructor) =>
                  [
                    ...constructor.function.positionalParameters,
                    ...constructor.function.namedParameters,
                  ].any(
                    (FunctionParameter parameter) =>
                        parameter.initializer != null,
                  ),
            )) {
          return true;
        }
      }
    }
    return false;
  }

  /// [seeds] and every library that imports or exports one of them, again and
  /// again, by the map [importers] of a library to those that do.
  Set<Uri> _importersOf(Set<Uri> seeds, Map<Uri, List<Uri>> importers) {
    final reached = {...seeds};
    final List<Uri> queue = [...seeds];
    while (queue.isNotEmpty) {
      for (final Uri importer in importers[queue.removeLast()] ?? <Uri>[]) {
        if (reached.add(importer)) queue.add(importer);
      }
    }
    return reached;
  }

  /// [affected] and every library of [own] that imports or exports one of
  /// them, again and again: what the front end compiles again.
  Set<Uri> _importerClosure(Iterable<Library> own, Set<Uri> affected) {
    final importers = <Uri, List<Uri>>{};
    for (final Library library in own) {
      for (final LibraryDependency dependency in library.dependencies) {
        (importers[dependency.targetLibrary.importUri] ??= []).add(
          library.importUri,
        );
      }
    }
    final closure = {...affected};
    final List<Uri> queue = [...affected];
    while (queue.isNotEmpty) {
      for (final Uri importer in importers[queue.removeLast()] ?? <Uri>[]) {
        if (closure.add(importer)) queue.add(importer);
      }
    }
    return closure;
  }

  /// The digest of [library]'s outline by itself: its kernel without
  /// offsets or sources.
  String _outlineHash(Library library) {
    final Component? component = library.parent as Component?;
    if (component == null) return '';
    final Uint8List bytes = _serializeGroup(component, [library], whole: false);
    library.parent = component;
    return _hex(sha256Of(bytes));
  }

  /// [state], a kept module's, set up for the module's next request, whose
  /// platform, options and dependency outlines are the same (the module's
  /// key says so): as `initializeIncrementalCompiler` in the SDK's
  /// `modular_incremental_compilation.dart` reuses a state, without what
  /// makes it compile every source again. That function invalidates every
  /// source the state compiled, and hands the front end its dependency
  /// outlines to load once more, which invalidates every library it
  /// compiled before too (`_invalidateNotKeptUserBuilders`). The outlines
  /// are those it loaded, so it keeps them; the caller invalidates the
  /// sources that changed.
  fe.InitializedCompilerState _reuseModule(
    fe.InitializedCompilerState state,
    Uri packages,
    FileSystem fileSystem,
    Target target,
    List<Uri> outlines,
  ) {
    final Map<Uri, WorkerInputComponent> cache = state.workerInputCache!;
    for (final WorkerInputComponent input in cache.values) {
      input.component.adoptChildren();
    }
    state.options
      ..packagesFileUri = packages
      ..fileSystem = fileSystem;
    state.processedOpts.clearFileSystemCache();
    state.options.target!.updateModularCompatibilityAs(target);
    final fromDill = <Uri, Uri>{};
    for (final Uri dill in outlines) {
      final WorkerInputComponent input =
          cache[dill] ??
          (throw StateError('the kept module lost the outline $dill'));
      for (final Library library in input.component.libraries) {
        fromDill[library.importUri] = dill;
      }
    }
    return fe.InitializedCompilerState(
      state.options,
      state.processedOpts,
      workerInputCache: cache,
      workerInputCacheLibs: state.workerInputCacheLibs,
      incrementalCompiler: state.incrementalCompiler,
      tags: state.tags,
      libraryToInputDill: fromDill,
    );
  }

  /// The environment [state]'s front end reads, when it records what it
  /// reads (see `module_env.dart`).
  RecordingDefines? _recorder(fe.InitializedCompilerState state) =>
      switch (state.processedOpts.environmentDefines) {
        final RecordingDefines defines => defines,
        _ => null,
      };

  /// Whether the worker keeps [r]'s module for its next request: a library
  /// module of at least [keepModuleMinSources] sources, in a worker.
  bool _keepsModule(Request r) =>
      persistent &&
      keepModuleMinSources > 0 &&
      !r.entry &&
      !r.poisonStateForTest &&
      r.sources.length >= keepModuleMinSources;

  /// Drops the kept module [id], if the worker keeps it, and records why
  /// for the timing line of its next request.
  void _dropModule(String id, String reason) {
    _modules.remove(id);
    _droppedModules.remove(id);
    _droppedModules[id] = reason;
    if (_droppedModules.length > _maxDropped) {
      _droppedModules.remove(_droppedModules.keys.first);
    }
  }

  /// The imports that reach a dependency's source by another URI than the
  /// one its module defines it under: the front end would compile a second
  /// copy of the library from source, where every other consumer links the
  /// module's. Each is refused, naming the importer, the URI as written and
  /// the URI to use.
  Future<List<String>> _misspelled(
    List<Component> dependencies,
    List<Library> compiled,
    Map<Uri, Uri> fromDill,
    FileSystem fileSystem,
  ) async {
    // Only an import of a library compiled from source can be one.
    final fromSource = compiled.toSet();
    if (!compiled.any(
      (l) => l.dependencies.any((d) => fromSource.contains(d.targetLibrary)),
    )) {
      return const [];
    }
    final defined = <Uri, Uri>{
      for (final Component dependency in dependencies)
        for (final Library library in dependency.libraries)
          library.fileUri: library.importUri,
    };
    final lines = <String>[];
    for (final Library library in compiled) {
      for (final LibraryDependency dependency in library.dependencies) {
        final Library target = dependency.targetLibrary;
        final Uri? name = defined[target.fileUri];
        if (name == null || fromDill.containsKey(target.importUri)) continue;
        final String written =
            await _written(fileSystem, library, dependency) ??
            '${target.importUri}';
        lines.add(
          "$_tool: cannot compile ${library.importUri}: import '$written' "
          "reaches a source its dependencies define under '$name'; import "
          'that instead.',
        );
      }
    }
    return lines;
  }

  /// The URI of [dependency] as [library]'s source spells it, or null when
  /// the source does not show it at the directive's offset.
  Future<String?> _written(
    FileSystem fileSystem,
    Library library,
    LibraryDependency dependency,
  ) async {
    final FileSystemEntity entity = fileSystem.entityForUri(library.fileUri);
    if (dependency.fileOffset < 0 || !await entity.exists()) return null;
    final String text = await entity.readAsString();
    if (dependency.fileOffset >= text.length) return null;
    return RegExp(r"""(?:import|export)\s+r?(['"])(.*?)\1""")
        .matchAsPrefix(text, dependency.fileOffset)
        ?.group(2);
  }

  /// Writes the unused-inputs list: Bazel does not rerun the action when
  /// only files it names change.
  void _writeUnused(Request r, List<String> lines) {
    if (r.unusedInputs case final String path) {
      File(path).writeAsStringSync(lines.map((l) => '$l\n').join());
    }
  }

  /// What the unused-inputs list names of the dependency module [dir]:
  ///
  ///  * the module, and each of its library digests and name shards, when
  ///    the compile [needed] none of its libraries and read none of its
  ///    staged sources;
  ///  * when its library digests are inputs and the compile needed some of
  ///    its libraries, the module, the digest of every library [used] does
  ///    not name, and every name shard it does not name: Bazel then reruns
  ///    the compile only when the outline of a library it used changes, a
  ///    name it looks up is added or removed, an extension the module
  ///    exports changes (`.extensions`), or the module gains or loses a
  ///    source (`.libraries`);
  ///  * the library digests and name shards only, when [used] is not known,
  ///    or names a library with no digest of its own, or the compile read a
  ///    staged source: the module itself then stands for all of them;
  ///  * nothing, when it has no library digests and the compile needed it.
  ///
  /// [root] is where the module's digests are, and [listed] its
  /// `.libraries`, when they are inputs.
  List<String> _unusedOfModule(
    String dir,
    String? root,
    _Listed? listed, {
    required bool needed,
    required bool readStaged,
    required _Used? used,
  }) {
    final Iterable<String> keys = listed?.kinds.keys ?? const [];
    final int shards = listed?.shards ?? 0;
    List<String> digests(bool Function(String key) unused) => [
      for (final String key in keys)
        if (unused(key)) '$root/$key',
    ];
    List<String> names(bool Function(int shard) unused) => [
      for (var i = 0; i < shards; i++)
        if (unused(i)) '$root/$_namesDir/$i',
    ];
    if (!needed && !readStaged) {
      return [
        dir,
        ...digests((_) => true),
        if (root != null) ...[
          '$root/.libraries',
          ...names((_) => true),
          '$root/$_extensionsFile',
        ],
      ];
    }
    if (root == null) return const [];
    final Set<String>? usedKeys = readStaged ? null : used?.keys;
    if (usedKeys == null ||
        shards == 0 ||
        !usedKeys.every(listed!.kinds.containsKey)) {
      return [
        ...digests((_) => true),
        '$root/.libraries',
        ...names((_) => true),
        '$root/$_extensionsFile',
      ];
    }
    final Set<int>? usedShards = used!.shards;
    return [
      dir,
      ...digests((key) => !usedKeys.contains(key)),
      if (usedShards != null) ...names((i) => !usedShards.contains(i)),
    ];
  }

  /// What a module's `.libraries` lists: the number of its name shards,
  /// and each source file's key with what the file is (a library, a part,
  /// left out, or none).
  _Listed _libraryList(String root) {
    var shards = 0;
    final kinds = <String, String>{};
    for (final String line in File('$root/.libraries').readAsLinesSync()) {
      final int tab = line.indexOf('\t');
      if (tab <= 0) continue;
      final String key = line.substring(0, tab);
      if (key == _shardsLine) {
        shards = int.tryParse(line.substring(tab + 1)) ?? 0;
      } else {
        kinds[key] = line.substring(tab + 1);
      }
    }
    return (kinds: kinds, shards: shards);
  }

  /// For each dependency module whose library digests are inputs, the key of
  /// each of its libraries the module used, and the shard of each name it
  /// looks up (null when it re-exports one of the module's libraries, and
  /// so every name counts); the keys are null when that is not known.
  ///
  /// A library is used when the module's own code names it ([uses], bodies
  /// included, with the libraries of its constants' classes), when it
  /// declares a name the module looks up ([lookedUp]: a constant the module
  /// read from it is folded into the module's own, and names nothing), or
  /// when the outline of a used library names it: a library the module used
  /// names in its outline what a dependant learns of other libraries
  /// through it (a type, a super class, a redirection, a constant), and a
  /// module, compiled as one, kept each of those up to date. What a library
  /// re-exports is not used through it: an importer that uses a declaration
  /// a barrel re-exports names the declaration itself, and the names the
  /// barrel exports are in the name shards.
  Map<String, _Used> _usedOfDigests(
    Request r,
    Set<Library> uses,
    Set<String> lookedUp,
    Set<String> exportsFrom,
    Map<String, _Listed> listed,
    Map<Uri, Uri> fromDill,
    Map<String, Uri> outlineOf,
    fe.InitializedCompilerState state,
  ) {
    final dirOf = <Uri, String>{
      for (final MapEntry(key: String dir, value: Uri dill)
          in outlineOf.entries)
        dill: dir,
    };
    Library? libraryOf(Uri uri) {
      final Uri? dill = fromDill[uri];
      if (dill == null) return null;
      final Component? component = state.workerInputCache?[dill]?.component;
      if (component == null) return null;
      return (_byImportUri[component] ??= {
        for (final Library library in component.libraries)
          library.importUri: library,
      })[uri];
    }

    final resolved = <Library>{...uses};
    for (final String dir in listed.keys) {
      final Component? component =
          state.workerInputCache?[outlineOf[dir]]?.component;
      if (component == null) continue;
      final Map<String, List<Library>> byName = _declaredByName[component] ??=
          _declaredIn(component);
      for (final String name in lookedUp) {
        resolved.addAll(byName[name] ?? const []);
      }
    }
    final Set<Library>? reached = _outlineClosure(resolved, libraryOf);
    final out = <String, _Used>{
      for (final MapEntry(key: String dir, value: _Listed list)
          in listed.entries)
        if (outlineOf.containsKey(dir))
          dir: (
            keys: reached == null ? null : <String>{},
            shards: exportsFrom.contains(dir) || list.shards == 0
                ? null
                : {
                    for (final String name in lookedUp)
                      nameShard(name, list.shards),
                  },
          ),
    };
    if (reached == null) return out;
    for (final Library library in {...resolved, ...reached}) {
      final String? dir = dirOf[fromDill[library.importUri]];
      if (dir == null) continue;
      // The key the module that compiled the library gave it, under its
      // own multi-root scheme.
      final Uri file = library.fileUri;
      out[dir]?.keys?.add(
        file.isScheme('file') ? '$file' : file.path.replaceFirst('/', ''),
      );
    }
    return out;
  }

  /// Each name a library of [component] declares at its top level, with
  /// the libraries that declare it.
  Map<String, List<Library>> _declaredIn(Component component) {
    final out = <String, List<Library>>{};
    for (final Library library in component.libraries) {
      for (final String name in declaredNames(library)) {
        (out[name] ??= []).add(library);
      }
    }
    return out;
  }

  /// [_declaredIn] of each loaded outline, made once.
  final Expando<Map<String, List<Library>>> _declaredByName = Expando();

  /// The dependency libraries of [uses], and every library their outlines
  /// name, through the outlines of those in turn ([libraryOf] finds a
  /// library by its URI in the outlines of this compile). Null when an
  /// outline names a node no input defines.
  Set<Library>? _outlineClosure(
    Set<Library> uses,
    Library? Function(Uri) libraryOf,
  ) {
    final reached = <Library>{};
    final pending = <Library>[];
    void reach(Library? library) {
      if (library != null && reached.add(library)) pending.add(library);
    }

    for (final Library library in uses) {
      reach(libraryOf(library.importUri));
    }
    while (pending.isNotEmpty) {
      final Library library = pending.removeLast();
      final Set<Uri>? names = _outlineNames[library] ??= _namedBy(library);
      if (names == null) return null;
      for (final Uri uri in names) {
        reach(libraryOf(uri));
      }
    }
    return reached;
  }

  /// The URIs of the libraries each loaded outline library names. An outline
  /// the front end keeps between requests is walked once; the URIs, not the
  /// libraries, stay, as a newer outline of a library it names replaces
  /// that library.
  final Expando<Set<Uri>> _outlineNames = Expando();

  /// Each loaded outline's libraries, by import URI.
  final Expando<Map<Uri, Library>> _byImportUri = Expando();

  /// The URIs of the libraries [library] names: what its declarations refer
  /// to. Null when a reference is bound to no node.
  Set<Uri>? _namedBy(Library library) {
    final visitor = _NamedLibraries();
    try {
      visitor.collect(library);
    } on Object {
      return null;
    }
    return {
      for (final Library named in visitor.libraries)
        if (named != library && !named.importUri.isScheme('dart'))
          named.importUri,
    };
  }

  /// The library of the class of each instance constant in [own], and of
  /// every class in that class's chain of super classes and mixins; and the
  /// libraries [own] names.
  _ConstantClasses _constantClasses(List<Library> own) {
    final visitor = _ConstantClasses();
    for (final Library library in own) {
      library.accept(visitor);
    }
    return visitor;
  }

  /// The libraries of a library module that cannot stay, each with the
  /// reason, or null when an error belongs to none of them.
  ///
  /// A library cannot stay when the target cannot compile it, whatever its
  /// code: it imports a `dart:` library the target lacks (`dart:html` or
  /// `dart:ui` on the VM), or a file the request does not declare, or a
  /// library its dependency module left out, or it is a `part of` file whose
  /// library is not in the module; and so does every library that imports
  /// one that cannot stay. Each other error is in a library the module
  /// keeps, and is added to [kept]: the module fails on it.
  Map<Library, String>? _unfit(
    Request r,
    List<Library> compiled,
    Set<Library> own,
    List<fe.CfeDiagnosticMessage> errors,
    Map<String, ({String dir, String reason})> depLeftOut,
    Map<Library, String> undeclared,
    List<fe.CfeDiagnosticMessage> kept,
  ) {
    final owner = <Uri, Library>{
      for (final Library library in compiled)
        for (final Uri file in _filesOf(library)) file: library,
    };
    final fromSource = compiled.toSet();
    final bad = <Library, String>{...undeclared};
    for (final Library library in own) {
      for (final LibraryDependency dependency in library.dependencies) {
        final Library target = dependency.targetLibrary;
        if (fromSource.contains(target) && !own.contains(target)) {
          final ({String dir, String reason})? upstream =
              depLeftOut[_key(target.fileUri, r)];
          bad[library] ??= upstream != null
              ? 'imports ${target.importUri}, which its module left out '
                    '(${upstream.reason})'
              : 'imports ${target.importUri}, which no dependency module '
                    'defines';
        }
      }
    }
    for (final fe.CfeDiagnosticMessage error in errors) {
      final Library? library = owner[getMessageUri(error)];
      if (library == null && undeclared.isNotEmpty) continue;
      if (library == null) return null;
      // An error in a library that is not this module's is left to the
      // rule above: whatever imports that library is left out.
      if (own.contains(library) && _leftOutCodes.contains(error.codeName)) {
        bad[library] ??=
            'compile error: ${error.plainTextFormatted.first.split('\n').first}';
      }
    }
    for (var grew = true; grew;) {
      grew = false;
      for (final Library library in own) {
        if (bad.containsKey(library)) continue;
        for (final LibraryDependency dependency in library.dependencies) {
          if (bad.containsKey(dependency.targetLibrary)) {
            bad[library] =
                'imports ${dependency.targetLibrary.importUri}, which is left out';
            grew = true;
            break;
          }
        }
      }
    }
    for (final fe.CfeDiagnosticMessage error in errors) {
      final Library? library = owner[getMessageUri(error)];
      if (library != null &&
          own.contains(library) &&
          !bad.containsKey(library)) {
        kept.add(error);
      }
    }
    return bad;
  }

  /// The codes of the front end's errors that leave a library out rather
  /// than fail the module: an import of a `dart:` library the target does
  /// not have, and a `part of` file whose library this module does not
  /// compile (a library of another target of the package adopts it).
  static const _leftOutCodes = {
    'UnavailableDartLibrary',
    'DeprecatedJsInteropLibraryImport',
    'PartOrphan',
  };

  /// The strict-layering violations of [own]: a `package:` import whose
  /// package is neither the target's own nor a direct dependency's, and an
  /// import or export of a refused `dart:` library.
  ///
  /// The front end resolves a conditional import to the one URI the target
  /// takes, so the others are read from the directives of the module's own
  /// sources: a branch the target does not take may not name an undeclared
  /// package either.
  Future<List<String>> _layering(
    Request r,
    List<Library> own,
    FileSystem fileSystem,
  ) async {
    final lines = <String>{};
    final List<Library> sorted = own.toList()
      ..sort((a, b) => '${a.fileUri}'.compareTo('${b.fileUri}'));
    void check(Library library, String uri, {String kind = 'import'}) {
      if (r.refusedLibraries.contains(uri)) {
        lines.add(refusedLine(r.label, _key(library.fileUri, r), kind, uri));
        return;
      }
      final String? name = packageOfUri(uri);
      if (name == null || r.allowedPackages.contains(name)) return;
      lines.add(violationLine(r.label, _key(library.fileUri, r), uri, name));
    }

    for (final Library library in sorted) {
      for (final LibraryDependency dependency in library.dependencies) {
        check(
          library,
          '${dependency.targetLibrary.importUri}',
          kind: dependency.isExport ? 'export' : 'import',
        );
      }
      final FileSystemEntity entity = fileSystem.entityForUri(library.fileUri);
      if (!await entity.exists()) continue;
      for (final String uri in _conditionalUris(await entity.readAsBytes())) {
        check(library, '${library.importUri.resolve(uri)}');
      }
    }
    return lines.toList();
  }

  /// The imports and exports of [library] (and of its parts) that name a
  /// file the request does not declare, each refused with the URI as written.
  /// A library may still be left out for importing a `dart:` library the
  /// target lacks, for an error of its own, or for importing a library its
  /// dependency module left out; a file that is simply not an input is a
  /// mistake in the build, and leaving the library out would hide it until
  /// something reaches it. An import of a package the package config does not
  /// name is left to the layering check.
  Future<Map<Library, _Undeclared>> _undeclared(
    Request r,
    List<Library> own,
    Map<Uri, Uri> fromDill,
    FileSystem fileSystem,
    Uri? Function(Uri) translate,
    Map<String, ({String dir, String reason})> depLeftOut,
  ) async {
    final exists = <Uri, bool>{};
    Future<bool> present(Uri file) async =>
        exists[file] ??= await fileSystem.entityForUri(file).exists();
    final found = <Library, _Undeclared>{};
    final List<Library> sorted = own.toList()
      ..sort((a, b) => '${a.fileUri}'.compareTo('${b.fileUri}'));
    for (final Library library in sorted) {
      if (!r.entry && !await present(library.fileUri)) {
        final String file = _key(library.fileUri, r);
        found[library] = (
          reason: 'its file $file is not an input of this compile.',
          file: file,
        );
        continue;
      }
      for (final LibraryDependency dependency in library.dependencies) {
        final Library target = dependency.targetLibrary;
        final Uri uri = target.importUri;
        if (uri.isScheme('dart') || fromDill.containsKey(uri)) continue;
        if (uri.isScheme('package') && translate(uri) == null) continue;
        if (depLeftOut.containsKey(_key(target.fileUri, r))) continue;
        if (await present(target.fileUri)) continue;
        if (found.containsKey(library)) continue;
        final String written =
            await _written(fileSystem, library, dependency) ?? '$uri';
        final String file = _key(target.fileUri, r);
        found[library] = (
          reason:
              "${dependency.isExport ? 'export' : 'import'} "
              "'$written' names $file, which is not an input of this "
              'compile. Add it to the srcs of the target that owns it, and '
              'that target to deps.',
          file: file,
        );
      }
      for (final LibraryPart part in library.parts) {
        final Uri file = _fileOf(library.fileUri.resolve(part.partUri));
        if (await present(file) || found.containsKey(library)) continue;
        final String key = _key(file, r);
        found[library] = (
          reason:
              "part '${part.partUri}' names $key, which is not an input of "
              'this compile. Add it to the srcs of the target that owns the '
              'library.',
          file: key,
        );
      }
    }
    return found;
  }

  /// The lines an entry fails with when its program reaches a file that is
  /// not an input: one per missing file, naming the first library (by URI)
  /// that reaches it and how, and how many others do. Every library that
  /// imports a missing file is unfit, so one line per library would repeat
  /// one cause many times over.
  List<String> _reportUndeclared(
    Request r,
    Map<Library, _Undeclared> undeclared,
    Map<String, ({String dir, String reason})> depLeftOut,
  ) {
    final byFile = <String, List<Library>>{};
    for (final MapEntry<Library, _Undeclared> e in undeclared.entries) {
      (byFile[e.value.file] ??= []).add(e.key);
    }
    final lines = <String>[];
    for (final String file in byFile.keys.toList()..sort()) {
      final List<Library> libraries = byFile[file]!
        ..sort((a, b) => '${a.importUri}'.compareTo('${b.importUri}'));
      final Library first = libraries.first;
      final ({String dir, String reason})? upstream =
          depLeftOut[_key(first.fileUri, r)];
      final int others = libraries.length - 1;
      lines.add(
        '$_tool: cannot compile ${first.importUri}: '
        '${undeclared[first]!.reason}'
        '${upstream == null ? '' : ' The module of ${upstream.dir} left it '
                  'out; this program reaches it.'}'
        '${others == 0 ? '' : ' $others more '
                  '${others == 1 ? 'library reaches' : 'libraries reach'} '
                  '$file the same way.'}',
      );
    }
    lines.add(
      '$_tool: a directory with a BUILD file of its own is a package of its '
      'own: a glob in a BUILD file above it does not list its files.',
    );
    return lines;
  }

  /// Why an entry that failed reached a source a dependency module left out:
  /// the entry compiled it from source, and its error is the front end's own,
  /// so each line names the module and the reason it gave.
  List<String> _explainLeftOut(
    Request r,
    List<fe.CfeDiagnosticMessage> errors,
    Map<String, ({String dir, String reason})> depLeftOut,
  ) {
    final lines = <String>{};
    for (final fe.CfeDiagnosticMessage error in errors) {
      final Uri? uri = getMessageUri(error);
      if (uri == null) continue;
      final String key = _key(uri, r);
      final ({String dir, String reason})? upstream = depLeftOut[key];
      if (upstream == null) continue;
      lines.add(
        '$_tool: $key is not in the module of ${upstream.dir}, which left it '
        'out: ${upstream.reason}. This program reaches it, so it compiled it '
        'from source.',
      );
    }
    return lines.toList()..sort();
  }

  /// The file of [library] and of each of its parts.
  List<Uri> _filesOf(Library library) => [
    library.fileUri,
    for (final LibraryPart part in library.parts)
      _fileOf(library.fileUri.resolve(part.partUri)),
  ];

  /// The library [uri] names in the compile's result or in a dependency
  /// outline, or null.
  Library? _dependencyLibrary(
    Uri uri,
    Component component,
    List<Component> dependencies,
  ) {
    for (final Component c in [component, ...dependencies]) {
      for (final Library library in c.libraries) {
        if (library.importUri == uri) return library;
      }
    }
    return null;
  }

  /// The top-level `main` of [library], as the front end finds it for an
  /// entry point it compiles: declared there, or exported by it.
  Procedure? _mainOf(Library library) {
    for (final Procedure procedure in library.procedures) {
      if (procedure.name.text == 'main' && procedure.isStatic) {
        return procedure;
      }
    }
    for (final Reference reference in library.additionalExports) {
      final TreeNode? node = reference.node;
      if (node is Procedure && node.name.text == 'main') return node;
    }
    return null;
  }

  /// Writes the module's outputs from [component], whose [own] libraries
  /// the module defines.
  ///
  /// A kept module (see [_ModuleState]) passes [previous], what its last
  /// write wrote, and [reused], the libraries this compile took over from
  /// the last one: a kernel of only reused libraries whose every input is as
  /// it was then (see [_Kept]) is written from the bytes the last write
  /// made, and a library's digest likewise, rather than serialized again;
  /// so is the outline when no library's digest, export or kind changed.
  /// With [keep], what this write wrote is returned, for the next.
  Future<_Written?> _write(
    Request r,
    Component component,
    List<Library> own,
    Map<Uri, _LeftOut> leftOut,
    FileSystem fileSystem, {
    List<String> linkedImports = const [],
    _Written? previous,
    Set<Library> reused = const {},
    bool keep = false,
    _ClosureRequest? closure,
  }) async {
    own.sort(_byFile);
    final List<Uri> ownFiles = own.expand(_filesOf).toList();
    final String output = r.output!;
    Directory(output).createSync(recursive: true);
    final _Written? written = keep ? _Written(component) : null;
    // Every kernel holds the metadata the component holds for itself, and
    // a module's kernels and outline its problems too.
    final _Written? before =
        previous != null &&
            _sameObjects(
              previous.metadata,
              (written ?? _Written(component)).metadata,
            )
        ? previous
        : null;
    final _Written? same =
        before != null &&
            _sameObjects(before.problems, component.problemsAsJson)
        ? before
        : null;
    // The kernels and the outline the last write wrote, read once here and
    // never through a `bool` that promotes `before`: the AOT compiler hoisted
    // such a read (`sameProblems ? before.groups[...] : null`) out of the
    // loop below and above its test, so a module with no last write loaded a
    // field of `null`, a stray word, into a stack slot the GC visits as an
    // object; the x64 VM's scavenger crashed on it.
    final Map<Library, _Kept> keptGroups = same?.groups ?? const {};
    final _Outline? keptOutline = same?.outline;
    List<String> importsOf(Set<Library> group) => {
      for (final Library library in group)
        for (final LibraryDependency dependency in library.dependencies)
          if (!dependency.targetLibrary.importUri.isScheme('dart') &&
              !group.contains(dependency.targetLibrary))
            _key(dependency.targetLibrary.fileUri, r),
    }.toList()..sort();
    final List<Map<String, Object>> kernels;
    var bundled = false;
    if (r.entry) {
      // The entry keeps its source text. A native-assets mapping follows it
      // as a component of its own, as `frontend_server` writes it for a JIT
      // program: the VM loads the concatenation as one program.
      final bytes = BytesBuilder(copy: false)
        ..add(_serialize(component, own.toSet().contains));
      if (r.nativeAssets case final String path) {
        bytes.add(_nativeAssetsKernel(path));
      }
      File('$output/$_entryDill').writeAsBytesSync(bytes.takeBytes());
      kernels = [
        {
          'dill': _entryDill,
          'defines': const <String>[],
          'imports': {...importsOf(own.toSet()), ...linkedImports}.toList()
            ..sort(),
        },
      ];
    } else {
      final List<List<Library>> groups = _stronglyConnected(own);
      kernels = [
        for (final (int i, List<Library> group) in groups.indexed)
          {
            'dill': '$i.dill',
            'defines': [
              for (final Library library in group)
                for (final Uri file in _filesOf(library)) _key(file, r),
            ]..sort(),
            'imports': importsOf(group.toSet()),
          },
      ];
      // Each group is written from a component of only its libraries, with
      // the own files' text swapped out once for the module: a filter over
      // the whole component walks every library of the closure for each
      // group, which made a module of many groups quadratic in its size.
      final position = <Library, int>{
        for (final (int i, Library library) in component.libraries.indexed)
          library: i,
      };
      final files = <String, Object>{};
      final bytesOf = <Uint8List>[];
      var serialized = 0;
      _withTextless(component, ownFiles, () {
        try {
          for (final (int i, List<Library> group) in groups.indexed) {
            final List<Library> sorted = group.toList()
              ..sort((a, b) => position[a]!.compareTo(position[b]!));
            _Kept? kept = keptGroups[group.first];
            if (kept == null ||
                !kept.fits(sorted, reused, component.uriToSource)) {
              final List<_SourceEntry>? seen = written == null ? null : [];
              kept = _Kept(
                sorted,
                seen,
                bytes: _serializeGroup(component, sorted, seen: seen),
              );
              serialized++;
            }
            // A copy of a seed fits in any order for this write only: the
            // next write needs the order the bytes were written in.
            if (kept.anyOrder) kept = kept.ordered();
            written?.groups[group.first] = kept;
            bytesOf.add(kept.bytes!);
          }
        } finally {
          for (final Library library in own) {
            library.parent = component;
          }
        }
      });
      if (written != null) {
        _timing?.fact('kernels', '$serialized/${groups.length}');
      }
      bundled = bundleMinKernels > 0 && groups.length >= bundleMinKernels;
      if (bundled) {
        _bundleKernels(kernels, bytesOf, output, files, bundleKernels);
        _timing?.fact('bundles', files.length);
      } else {
        for (final (int i, Uint8List bytes) in bytesOf.indexed) {
          files['$output/$i.dill'] = bytes;
        }
      }
      await _writeFiles(files);
    }
    const json = JsonEncoder.withIndent('  ');
    File('$output/index.json').writeAsStringSync(
      '${json.convert({'version': bundled ? 2 : 1, 'sccs': kernels})}\n',
    );

    // The sidecar: a count for the build log, then each source left out.
    if (r.excluded != null) {
      final lines = StringBuffer();
      if (!r.entry) {
        final int listed = own.length + leftOut.length;
        lines.writeln(
          '# ${own.length} of $listed libraries compile; the others are left '
          'out for the target.',
        );
        final prefix = '${r.scheme}:///';
        for (final _LeftOut library in leftOut.values) {
          for (final (int i, Uri source) in library.sources.indexed) {
            lines.writeln('$source\t${library.reason}');
            if (!'$source'.startsWith(prefix)) {
              lines.writeln(
                '$prefix${_key(library.files[i], r)}\t${library.reason}',
              );
            }
          }
        }
      }
      File(r.excluded!).writeAsStringSync('$lines');
    }

    final String? outline = r.outline;
    if (outline == null) return written;
    Directory(outline).createSync(recursive: true);
    final staged = <String>[];
    final reasons = <String, String>{};
    for (final _LeftOut library in leftOut.values) {
      for (final Uri file in library.files) {
        final FileSystemEntity entity = fileSystem.entityForUri(file);
        if (!await entity.exists()) continue;
        final String key = _key(file, r);
        File('$outline/sources/$key')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(await entity.readAsBytes());
        staged.add(key);
        reasons[key] = library.reason;
      }
    }
    // A library that declares a class that can be mixed in keeps its offsets
    // and line starts, so a copy of the mixin's members reports the right
    // positions; the others carry neither, so an edit that only moves code
    // leaves them byte-identical.
    final Set<Library> whole = {
      for (final Library library in own)
        if (library.classes.any(canBeMixedIn)) library,
    };
    // The libraries are stripped in place while the outline and the digests
    // are written, and put back after: a module the worker keeps compiles its
    // next request on them (see [_ModuleState]). All are stripped before any
    // is serialized, as the digests and the outline expect.
    final List<void Function()> restore = own.map(stripToOutline).toList();
    // A closed outline names only the modules its declarations reach, so the
    // imports it keeps would name libraries no module carries: the front end
    // binds the target of every import of a library it loads. A dependant
    // reads declarations, never what its dependency imports.
    final Set<String>? named = closure == null ? null : _namedOutside(own);
    final List<String>? carriedDirs = closure == null
        ? null
        : _reachedDirs(closure, own, named);
    if (closure != null) {
      final Set<Library> ownSet = own.toSet();
      final carriedSet = {...carriedDirs!, ...closure.staticDirs};
      restore.addAll(
        own.map(
          (Library l) =>
              _withoutImports(l, ownSet, closure.moduleOf, carriedSet),
        ),
      );
    }
    Map<String, Object?> carried = const {};

    try {
      final Map<Library, String>? digests = r.libraryDigests == null
          ? null
          : _digestsOf(
              component,
              own,
              whole,
              ownFiles,
              before: before,
              reused: reused,
              written: written,
              timing: _timing,
            );
      // The outline, as the last write wrote it when each library's digest,
      // kind and exports are as they were, in the same order.
      final Set<Library> ownSet = own.toSet();
      final List<Library> order = [
        for (final Library library in component.libraries)
          if (ownSet.contains(library)) library,
      ];
      final _Outline? last = keptOutline;
      Uint8List? bytes;
      if (digests != null && last != null && last.fits(order, digests, whole)) {
        bytes = last.bytes;
      } else if (own.isNotEmpty) {
        final Set<Library> plain = ownSet.difference(whole);
        final builder = BytesBuilder(copy: false);
        if (plain.isNotEmpty) {
          builder.add(_serialize(component, plain.contains, sources: false));
        }
        if (whole.isNotEmpty) {
          builder.add(
            _serialize(component, whole.contains, textless: ownFiles),
          );
        }
        bytes = builder.takeBytes();
      }
      if (written != null) {
        _timing?.fact(
          'outline',
          identical(bytes, last?.bytes) ? 'kept' : 'written',
        );
        if (digests != null && bytes != null) {
          written.outline = _Outline(order, digests, whole, bytes);
        }
      }
      if (bytes != null) {
        File('$outline/$_outlineDill').writeAsBytesSync(bytes);
      }
      if (closure != null) {
        carried = _writeClosure(closure, bytes, outline, named, carriedDirs!);
      }
      if (digests != null) {
        await _writeLibraryDigests(r, own, digests, leftOut);
      }
    } finally {
      for (final void Function() undo in restore) {
        undo();
      }
    }
    File('$outline/index.json').writeAsStringSync(
      '${json.convert({
        'version': 2,
        'outline': own.isEmpty ? null : _outlineDill,
        'excluded': staged..sort(),
        'reasons': {for (final String key in staged) key: reasons[key]},
        if (r.staticOutline) 'static': true,
        ...carried,
      })}\n',
    );
    return written;
  }
}

/// The digest of each of [own]'s libraries (see [_writeLibraryDigests]):
/// the SHA-256 of its outline written by itself, without the declarations
/// it re-exports, [whole] ones with offsets and line starts, as the outline
/// writes them. Each library is already stripped to its outline.
///
/// A library of the module's last write ([before]) that this compile
/// [reused] keeps the digest it had when nothing its kernel holds changed
/// (see [_Kept]); [written] records each for the next write.
Map<Library, String> _digestsOf(
  Component component,
  List<Library> own,
  Set<Library> whole,
  List<Uri> ownFiles, {
  required _Written? before,
  required Set<Library> reused,
  required _Written? written,
  required WorkerTiming? timing,
}) {
  final digests = Map<Library, String>.identity();
  var serialized = 0;
  _withTextless(component, ownFiles, () {
    for (final Library library in own) {
      final bool isWhole = whole.contains(library);
      _Kept? kept = before?.digests[library];
      if (kept == null ||
          kept.whole != isWhole ||
          !kept.fits([library], reused, component.uriToSource)) {
        final List<Reference> exports = List.of(library.additionalExports);
        library.additionalExports.clear();
        final List<_SourceEntry>? seen = written == null ? null : [];
        final Uint8List bytes;
        try {
          bytes = _serializeGroup(
            component,
            [library],
            whole: isWhole,
            seen: seen,
          );
        } finally {
          library.additionalExports.addAll(exports);
        }
        kept = _Kept(
          [library],
          seen,
          digest: _hex(sha256Of(bytes)),
          whole: isWhole,
        );
        serialized++;
      }
      written?.digests[library] = kept;
      digests[library] = kept.digest!;
    }
  });
  if (written != null) timing?.fact('digests', '$serialized/${own.length}');
  return digests;
}

/// Writes the module's library digests (see [Request.libraryDigests]): the
/// [digests] of its [own] libraries, and what each file [leftOut] is.
///
/// The digest of a library (see [_digestsOf]) changes when its outline
/// does: a signature, a constant, a const constructor, a directive. A part
/// file, a file the module leaves out and a file that is neither have a
/// line of text instead, and `.libraries` names each file with what it is,
/// after a first line with the number of name shards.
///
/// What each library exports by name is in the name shards instead
/// (`.names/<i>`, see [Request.nameShards]): a name added to a barrel's
/// library changes the shard of that name, not the barrel's digest. Each
/// extension the module exports is in `.extensions`, which every dependant
/// reads: an extension applies to code that does not name it.
Future<void> _writeLibraryDigests(
  Request r,
  List<Library> own,
  Map<Library, String> digests,
  Map<Uri, _LeftOut> leftOut,
) async {
  final String root = r.libraryDigests!;
  final content = <String, String>{};
  final kind = <String, String>{};
  for (final Library library in own) {
    final String key = _key(library.fileUri, r);
    content[key] = '${digests[library]}\n';
    kind[key] = 'library';
    for (final LibraryPart part in library.parts) {
      final String partKey = _key(library.fileUri.resolve(part.partUri), r);
      content[partKey] = 'part of $key\n';
      kind[partKey] = 'part';
    }
  }
  for (final _LeftOut library in leftOut.values) {
    for (final Uri file in library.files) {
      final String key = _key(file, r);
      content[key] = 'left out: ${library.reason}\n';
      kind[key] = 'left out';
    }
  }
  final keys = r.libraryDigestKeys.toSet().toList()..sort();
  final files = <String, Object>{
    for (final String key in keys) '$root/$key': content[key] ?? 'none\n',
    '$root/.libraries':
        '$_shardsLine\t${r.nameShards}\n'
        '${keys.map((key) => '$key\t${kind[key] ?? 'none'}\n').join()}',
  };
  final shards = List.generate(r.nameShards, (_) => <String>{});
  final extensions = <String>{};
  for (final Library library in own) {
    final String exporter = _key(library.fileUri, r);
    for (final ExportedName entry in exportedNames(library)) {
      shards[nameShard(entry.name, r.nameShards)].add(
        '${entry.name}\t${entry.kind}\t${entry.declaring}\t$exporter',
      );
    }
    extensions.addAll(exportedExtensions(library));
  }
  for (var i = 0; i < r.nameShards; i++) {
    files['$root/$_namesDir/$i'] = _lines(shards[i]);
  }
  files['$root/$_extensionsFile'] = _lines(extensions);
  await _writeFiles(files);
}

/// Puts the kernels [bytesOf] (one per entry of [kernels], in order) into
/// bundles of [size] consecutive kernels, `[output]/k<n>.bin` in
/// [files], and says in each entry of [kernels] where its kernel is: the
/// `bundle` file, the `offset` in it and the `length`. The entry's `dill`
/// stays the name the kernel would have as a file of its own, which is what
/// `kernel_link` and its base keys call it.
void _bundleKernels(
  List<Map<String, Object>> kernels,
  List<Uint8List> bytesOf,
  String output,
  Map<String, Object> files,
  int size,
) {
  final int step = max(size, 1);
  for (var first = 0; first < kernels.length; first += step) {
    final String name = 'k${first ~/ step}.bin';
    final int end = min(first + step, kernels.length);
    final bundle = BytesBuilder(copy: false);
    for (var i = first; i < end; i++) {
      kernels[i]
        ..['bundle'] = name
        ..['offset'] = bundle.length
        ..['length'] = bytesOf[i].length;
      bundle.add(bytesOf[i]);
    }
    files['$output/$name'] = bundle.takeBytes();
  }
}

/// Writes each of [files], a path to its text or its bytes, each directory
/// created once: a module writes one file per source, one per name shard,
/// and one kernel per group. The files are written one after another,
/// synchronously: creating a file is most of what writing a small one costs,
/// and synchronous writes do not wait on the event loop as `dart:io`'s
/// asynchronous ones do.
Future<void> _writeFiles(Map<String, Object> files) async {
  for (final String dir in {
    for (final String path in files.keys) File(path).parent.path,
  }) {
    Directory(dir).createSync(recursive: true);
  }
  for (final MapEntry(key: String path, value: Object content)
      in files.entries) {
    switch (content) {
      case final String text:
        File(path).writeAsStringSync(text);
      case final List<int> bytes:
        File(path).writeAsBytesSync(bytes);
    }
  }
}

/// The first line of `.libraries`: the number of name shards.
const _shardsLine = '.shards';

/// Where a module's name shards are, below its digests.
const _namesDir = '.names';

/// The extensions a module exports, below its digests.
const _extensionsFile = '.extensions';

String _lines(Set<String> lines) =>
    (lines.toList()..sort()).map((line) => '$line\n').join();

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

List<int> _unhex(String hex) => [
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
];

/// Collects, over the trees it visits, the library of the class of each
/// instance constant, nested ones included, and of every class in that
/// class's chain of super classes and mixins ([libraries]); and, as
/// [_NamedLibraries] does, the library of every node they refer to
/// ([named]).
class _ConstantClasses extends RecursiveVisitor {
  _ConstantClasses();

  /// What each of [parts] found, together; only the libraries [keep] keeps
  /// when it is given.
  _ConstantClasses.union(
    List<_ConstantClasses> parts, [
    bool Function(Library)? keep,
  ]) {
    for (final _ConstantClasses part in parts) {
      libraries.addAll(
        keep == null ? part.libraries : part.libraries.where(keep),
      );
      named.addAll(keep == null ? part.named : part.named.where(keep));
    }
  }

  final Set<Library> libraries = {};
  final Set<Library> named = {};
  final Set<Constant> _seen = Set.identity();

  @override
  void defaultMemberReference(Member node) => named.add(node.enclosingLibrary);

  @override
  void visitClassReference(Class node) => named.add(node.enclosingLibrary);

  @override
  void visitTypedefReference(Typedef node) => named.add(node.enclosingLibrary);

  @override
  void visitExtensionReference(Extension node) =>
      named.add(node.enclosingLibrary);

  @override
  void visitExtensionTypeDeclarationReference(ExtensionTypeDeclaration node) =>
      named.add(node.enclosingLibrary);

  @override
  void defaultConstantReference(Constant constant) {
    if (!_seen.add(constant)) return;
    if (constant is InstanceConstant) {
      for (Class? c = constant.classNode; c != null; c = c.superclass) {
        libraries.add(c.enclosingLibrary);
        if (c.mixedInClass case final Class mixin) {
          libraries.add(mixin.enclosingLibrary);
        }
        // The VM target's outline has the mixin application turned into a
        // class of its own, with the mixin last among its interfaces.
        if (c.isEliminatedMixin && c.implementedTypes.isNotEmpty) {
          libraries.add(c.implementedTypes.last.classNode.enclosingLibrary);
        }
      }
    }
    constant.visitChildren(this);
  }
}

/// Collects the library of every node the trees it visits refer to, the
/// classes and members of constants included. What a library re-exports it
/// does not refer to: the names it exports are in the name shards.
class _NamedLibraries extends RecursiveVisitor {
  final Set<Library> libraries = {};
  final Set<Constant> _seen = Set.identity();

  void collect(Library library) => library.visitChildren(this);

  @override
  void defaultMemberReference(Member node) =>
      libraries.add(node.enclosingLibrary);

  @override
  void visitClassReference(Class node) => libraries.add(node.enclosingLibrary);

  @override
  void visitTypedefReference(Typedef node) =>
      libraries.add(node.enclosingLibrary);

  @override
  void visitExtensionReference(Extension node) =>
      libraries.add(node.enclosingLibrary);

  @override
  void visitExtensionTypeDeclarationReference(ExtensionTypeDeclaration node) =>
      libraries.add(node.enclosingLibrary);

  @override
  void defaultConstantReference(Constant constant) {
    if (_seen.add(constant)) constant.visitChildren(this);
  }
}

/// Collects, by `<library import URI>|<declaration key>`, every top-level
/// declaration the trees it visits refer to (see [declarationKey]), the
/// classes of constants and their super classes included.
class _ReferencedDecls extends RecursiveVisitor {
  final Set<String> keys = {};
  final Set<Constant> _seen = Set.identity();

  void collect(Library library) => library.visitChildren(this);

  void _add(TreeNode node, Library library) {
    if (declarationKey(node) case final String key) {
      keys.add('${library.importUri}|$key');
    }
  }

  @override
  void defaultMemberReference(Member node) => _add(node, node.enclosingLibrary);

  @override
  void visitClassReference(Class node) => _add(node, node.enclosingLibrary);

  @override
  void visitTypedefReference(Typedef node) => _add(node, node.enclosingLibrary);

  @override
  void visitExtensionReference(Extension node) =>
      _add(node, node.enclosingLibrary);

  @override
  void visitExtensionTypeDeclarationReference(ExtensionTypeDeclaration node) =>
      _add(node, node.enclosingLibrary);

  @override
  void defaultConstantReference(Constant constant) {
    if (!_seen.add(constant)) return;
    if (constant is InstanceConstant) {
      for (Class? c = constant.classNode; c != null; c = c.superclass) {
        _add(c, c.enclosingLibrary);
        if (c.mixedInClass case final Class mixin) {
          _add(mixin, mixin.enclosingLibrary);
        }
        if (c.isEliminatedMixin && c.implementedTypes.isNotEmpty) {
          final Class mixin = c.implementedTypes.last.classNode;
          _add(mixin, mixin.enclosingLibrary);
        }
      }
    }
    constant.visitChildren(this);
  }
}

/// Keeps the front end's cache of loaded outlines at one outline per library.
///
/// Every outline the front end loads binds the shared references of its
/// libraries (one per class, member and library, by canonical name) to its
/// own nodes. An older outline of the same library that stays cached then has
/// nodes its own references no longer reach: a later request that reuses it
/// builds its dependency's classes from those nodes, while every reference,
/// such as a dependant's `extends`, reaches the newer outline's. That request
/// sees two copies of one class, and the front end fails on it (a
/// `super(...)` whose constructor belongs to neither copy's hierarchy: "Null
/// check operator used on a null value" in `visitInternalSuperInitializer`;
/// "No class info for ..." in the class hierarchy).
///
/// The front end means to evict the older outline when it loads one that
/// defines the same library, by the owner it records for each library
/// (`InitializedCompilerState.workerInputCacheLibs`). But when it evicts one,
/// it records no owner for the library it loaded
/// (`initializeIncrementalCompiler` in the SDK's
/// `pkg/front_end/lib/src/api_unstable/modular_incremental_compilation.dart`,
/// the same at 3.13.5 and on `main` in November 2026), so the next outline of
/// that library, loaded from a third URI, evicts nothing. A worker sees one
/// library under several URIs whenever a build has one module in two
/// configurations with the same target and environment (`bazel-out/k8-dbg`
/// and `bazel-out/k8-dbg-ST-<hash>`; a tool's module and the target's), and
/// Bazel hands such requests to one worker in any order.
///
/// So after every initialization: each cached outline that is not an input
/// of this request and defines a library an input defines is dropped (the
/// inputs own the references now), and the owner of every cached library is
/// recorded again from what stays.
void _keepOneOutlinePerLibrary(
  fe.InitializedCompilerState state,
  List<Uri> inputs,
) {
  final cache = state.workerInputCache!;
  final Set<Uri> current = inputs.toSet();
  final defined = <Uri>{
    for (final Uri uri in current)
      if (cache[uri] case final input?)
        for (final Library library in input.component.libraries)
          library.importUri,
  };
  cache.removeWhere(
    (Uri uri, input) =>
        !current.contains(uri) &&
        input.component.libraries.any(
          (Library library) => defined.contains(library.importUri),
        ),
  );
  state.workerInputCacheLibs!
    ..clear()
    ..addAll({
      for (final MapEntry(key: Uri uri, value: input) in cache.entries)
        for (final Library library in input.component.libraries)
          library.importUri: uri,
    });
}

/// The path of a multi-root [file] below its root: the key a module index
/// names a library by.
/// [path] with `/` between its segments, as Bazel writes an exec path on
/// every host: a library digest's key, and each path of one in `.libraries`
/// and in the unused-inputs list, is compared with a key made from a
/// library's URI (see [_key]) and with the path Bazel declared, never with
/// a host path.
String posixPath(String path) => path.replaceAll(r'\', '/');

String _key(Uri file, Request r) =>
    file.isScheme(r.scheme) ? file.path.substring(1) : '$file';

/// Orders libraries by file, and by import URI when two share one.
int _byFile(Library a, Library b) {
  final int byFile = '${a.fileUri}'.compareTo('${b.fileUri}');
  return byFile != 0 ? byFile : '${a.importUri}'.compareTo('${b.importUri}');
}

/// The strongly connected components of [own]'s import graph, each sorted,
/// every component after the components it reaches (Tarjan's algorithm).
/// [own] is sorted, and so are the successors, so the same libraries always
/// give the same components in the same order.
List<List<Library>> _stronglyConnected(List<Library> own) {
  final members = own.toSet();
  final index = <Library, int>{};
  final low = <Library, int>{};
  final stack = <Library>[];
  final onStack = <Library>{};
  final out = <List<Library>>[];
  const byFile = _byFile;
  void visit(Library v) {
    index[v] = low[v] = index.length;
    stack.add(v);
    onStack.add(v);
    final List<Library> successors = {
      for (final LibraryDependency dependency in v.dependencies)
        if (members.contains(dependency.targetLibrary))
          dependency.targetLibrary,
    }.toList()..sort(byFile);
    for (final Library w in successors) {
      if (!index.containsKey(w)) {
        visit(w);
        if (low[w]! < low[v]!) low[v] = low[w]!;
      } else if (onStack.contains(w) && index[w]! < low[v]!) {
        low[v] = index[w]!;
      }
    }
    if (low[v] == index[v]) {
      final component = <Library>[];
      Library w;
      do {
        w = stack.removeLast();
        onStack.remove(w);
        component.add(w);
      } while (w != v);
      out.add(component..sort(byFile));
    }
  }

  for (final Library library in own) {
    if (!index.containsKey(library)) visit(library);
  }
  return out;
}

/// The URIs of the conditional imports and exports in [source]: the default
/// and each configuration's, as written. Parsed by the SDK's own parser,
/// which skips every declaration body.
List<String> _conditionalUris(Uint8List source) {
  final listener = _ConditionalUris();
  try {
    TopLevelParser(
      listener,
      experimentalFeatures: const DefaultExperimentalFeatures(),
    ).parseUnit(scan(source).tokens);
  } catch (_) {
    // A source the parser cannot read fails its compile on its own.
    return const [];
  }
  return listener.uris;
}

class _ConditionalUris extends Listener {
  final List<String> uris = [];
  bool _inDirective = false;
  bool _inCondition = false;
  final List<String> _strings = [];
  final List<String> _conditional = [];

  @override
  void beginImport(Token importKeyword) => _begin();

  @override
  void beginExport(Token token) => _begin();

  void _begin() {
    _inDirective = true;
    _default = null;
    _strings.clear();
    _conditional.clear();
  }

  @override
  void beginConditionalUri(Token ifKeyword) {
    _inCondition = true;
    _strings.clear();
  }

  @override
  void endConditionalUri(Token ifKeyword, Token leftParen, Token? equalSign) {
    // The last string of a configuration is its URI; one before it is the
    // value the condition compares with.
    if (_strings.isNotEmpty) _conditional.add(_strings.last);
    _inCondition = false;
    _strings.clear();
  }

  /// The directive's first string: its default URI.
  String? _default;

  @override
  void beginLiteralString(Token token) {
    if (!_inDirective) return;
    final String value = unescapeString(token.lexeme, token, this);
    if (_inCondition) {
      _strings.add(value);
    } else {
      _default ??= value;
    }
  }

  @override
  void endImport(Token importKeyword, Token? semicolon) => _end();

  @override
  void endExport(Token exportKeyword, Token semicolon) => _end();

  void _end() {
    if (_conditional.isNotEmpty) {
      uris.addAll([?_default, ..._conditional]);
    }
    _inDirective = false;
    _default = null;
    _strings.clear();
    _conditional.clear();
  }
}

/// The kernel `frontend_server --native-assets` appends to a JIT program for
/// the mapping in [path]: one library, `vm:ffi:native-assets`, whose pragma
/// carries the mapping the VM resolves `@Native` assets with. As the SDK's
/// `NativeAssetsSynthesizer` writes it, against a stand-in `pragma` class: the
/// reference is symbolic, so the kernel binds it to `dart:core`'s.
Uint8List _nativeAssetsKernel(String path) {
  final Object? yaml = loadYaml(File(path).readAsStringSync());
  final Object? version = yaml is Map ? yaml['format-version'] : null;
  final Object? assets = yaml is Map ? yaml['native-assets'] : null;
  if (version is! List || version.isEmpty || version.first != 1) {
    throw FormatException("$path: expected 'format-version: [1, ...]'.");
  }
  if (assets is! Map) {
    throw FormatException("$path: expected a 'native-assets' map.");
  }
  final dummy = Uri.parse('dummy');
  final dartCore = Uri.parse('dart:core');
  final pragma = Class(
    name: 'pragma',
    fileUri: dartCore,
    fields: [
      Field.immutable(Name('name'), fileUri: dummy),
      Field.immutable(Name('options'), fileUri: dummy),
    ],
  );
  Component(
    libraries: [
      Library(dartCore, fileUri: dummy, classes: [pragma]),
    ],
  );
  // The type arguments are a `List<DartType>` in the 3.13 kernel and a
  // `DartTypeList` (an extension type over that list) in the 3.14 one.
  Expression annotation(String name, Constant options) => ConstantExpression(
    InstanceConstant(pragma.reference, <DartType>[] as dynamic, {
      pragma.fields[0].fieldReference: StringConstant(name),
      pragma.fields[1].fieldReference: options,
    }),
  );
  final library = Library(
    Uri.parse('vm:ffi:native-assets'),
    name: 'vm:ffi:native-assets',
    fileUri: dummy,
    annotations: [
      annotation('vm:entry-point', NullConstant()),
      annotation('vm:ffi:native-assets', jsonToKernelConstant(assets)),
    ],
  );
  final sink = _Bytes();
  BinaryPrinter(sink).writeComponentFile(Component(libraries: [library]));
  return sink.builder.takeBytes();
}

/// As `makeStable` in the SDK's `compute_kernel.dart`, for the libraries of
/// [component] this request [compiled] from source: only they are written.
///
/// They are put in order of file among the slots they hold, so what is
/// written keeps the order a sort of the whole component gives it, and only
/// they are named. The other libraries, the platform's and each dependency
/// outline's, were named when they were read, and sorting and naming every
/// library of the closure cost each request time in proportion to the
/// closure, not to the module.
void _makeStable(Component component, List<Library> compiled) {
  final Set<Library> mine = compiled.toSet();
  final List<Library> all = component.libraries;
  final List<int> slots = [
    for (final (int i, Library library) in all.indexed)
      if (mine.contains(library)) i,
  ];
  final List<Library> sorted = [for (final int i in slots) all[i]]
    ..sort((a, b) => '${a.fileUri}'.compareTo('${b.fileUri}'));
  for (final (int j, int i) in slots.indexed) {
    all[i] = sorted[j];
  }
  component.problemsAsJson?.sort();
  // Every library is named before any export list is sorted: references
  // sort by name, and a barrel sorts before the files it exports.
  for (final Library library in sorted) {
    component.computeCanonicalNamesForLibrary(library);
  }
  for (final Library library in sorted) {
    library.additionalExports.sort();
    library.problemsAsJson?.sort();
  }
}

/// Serializes the libraries [filter] keeps. With [sources] the kernel
/// carries offsets and the source table; the text of the files in [textless]
/// is left out of it, which leaves their line starts.
///
/// Only the module's own files lose their text. A kernel also names files of
/// other libraries (a member copied from a mixin keeps its file), and their
/// entries are written as the library that owns them has them: the VM
/// refuses a program whose kernels disagree about one file, and a Flutter
/// link begins with the platform, which holds the SDK's text.
Uint8List _serialize(
  Component component,
  bool Function(Library) filter, {
  bool sources = true,
  Iterable<Uri> textless = const [],
}) {
  final sink = _Bytes();
  _withTextless(
    component,
    textless,
    () => BinaryPrinter(
      sink,
      libraryFilter: filter,
      includeSources: sources,
      includeOffsets: sources,
    ).writeComponentFile(component),
  );
  return sink.builder.takeBytes();
}

/// Runs [body] with the source of each file of [textless] in [component]
/// emptied of its text, its line starts kept, and restores them after.
void _withTextless(
  Component component,
  Iterable<Uri> textless,
  void Function() body,
) {
  final Map<Uri, Source> table = component.uriToSource;
  final saved = <Uri, Source>{};
  for (final Uri file in textless) {
    final Source? source = table[file];
    if (source == null) continue;
    saved[file] = source;
    table[file] = Source.emptySource(
      source.lineStarts,
      source.importUri,
      source.fileUri,
    )..constantCoverageConstructors = source.constantCoverageConstructors;
  }
  try {
    body();
  } finally {
    table.addAll(saved);
  }
}

/// [libraries], in the order [component] holds them, as one kernel with
/// offsets and sources, as [_serialize] writes them with a filter that keeps
/// only them.
///
/// The kernel is written from a component that holds only [libraries] and
/// shares [component]'s names, source table and metadata, so writing it
/// costs what they hold, not what the whole component holds. Each library's
/// parent is then that component: the caller sets it back, unless [whole]
/// is given.
///
/// With [whole] false it is written as the outline writes a library that
/// keeps neither offsets nor sources, and without the component's problems,
/// as a library's digest is: an outline library's own problems are already
/// gone. The libraries are the component's again after.
///
/// With [seen], each entry of the source table the kernel holds is added to
/// it (see [_Kept]).
Uint8List _serializeGroup(
  Component component,
  List<Library> libraries, {
  bool? whole,
  List<_SourceEntry>? seen,
}) {
  final sub = Component(
    nameRoot: component.root,
    libraries: libraries,
    uriToSource: component.uriToSource,
  )..problemsAsJson = whole == null ? component.problemsAsJson : null;
  // Metadata the front end attached to the component itself is written
  // with the component's own node.
  final moved = <MetadataRepository<dynamic>>[];
  for (final MetadataRepository<dynamic> repository
      in component.metadata.values) {
    sub.addMetadataRepository(repository);
    if (repository.mapping.containsKey(component)) {
      repository.mapping[sub] = repository.mapping[component];
      moved.add(repository);
    }
  }
  final sink = _Bytes();
  try {
    (seen == null
            ? BinaryPrinter(
                sink,
                includeSources: whole ?? true,
                includeOffsets: whole ?? true,
              )
            : _SeenPrinter(
                sink,
                seen,
                includeSources: whole ?? true,
                includeOffsets: whole ?? true,
              ))
        .writeComponentFile(sub);
  } finally {
    for (final MetadataRepository<dynamic> repository in moved) {
      repository.mapping.remove(sub);
    }
    if (whole != null) {
      for (final Library library in libraries) {
        library.parent = component;
      }
    }
  }
  return sink.builder.takeBytes();
}

/// An entry of a kernel's source table, as the kernel was written with it:
/// the source, and the constructors of its constant coverage then (a set
/// the front end may add to in place).
typedef _SourceEntry = ({Uri uri, Source? source, List<Reference>? coverage});

/// A [BinaryPrinter] that records each entry of the source table it writes.
class _SeenPrinter extends BinaryPrinter {
  _SeenPrinter(
    super.sink,
    this.seen, {
    super.includeSources,
    super.includeOffsets,
  });

  final List<_SourceEntry> seen;

  @override
  void writeUriToSource(Map<Uri, Source> uriToSource) =>
      super.writeUriToSource(_SeenSources(uriToSource, seen));
}

/// The source table, recording each entry looked up in it.
class _SeenSources extends MapView<Uri, Source> {
  _SeenSources(super.map, this.seen);

  final List<_SourceEntry> seen;

  @override
  Source? operator [](Object? key) {
    final Source? source = super[key];
    seen.add((
      uri: key! as Uri,
      source: source,
      coverage: source?.constantCoverageConstructors?.toList(),
    ));
    return source;
  }
}

/// What a kept module's last write wrote (see [Compiler._write]), for its
/// next write to write again what did not change.
class _Written {
  _Written(Component component)
    : problems = component.problemsAsJson?.toList(),
      metadata = [
        component.mainMethod?.reference,
        for (final MapEntry(
              key: String tag,
              value: MetadataRepository<dynamic> repository,
            )
            in component.metadata.entries) ...[
          tag,
          repository.mapping[component],
        ],
      ];

  /// The component's problems, which a module's kernels and its outline
  /// hold.
  final List<String>? problems;

  /// What every kernel holds of the component's own: its `main`, and its
  /// metadata's tags and the entries for the component itself.
  final List<Object?> metadata;

  /// The kernel of each group of the module, by its first library.
  final Map<Library, _Kept> groups = Map.identity();

  /// The digest of each library.
  final Map<Library, _Kept> digests = Map.identity();

  _Outline? outline;
}

/// A kernel of [libraries] a kept module's write made: its [bytes], or the
/// [digest] of a library's outline.
///
/// A later write of the module writes the same kernel again, and need not
/// serialize it, when the front end reused each of the libraries (the very
/// nodes, whose sources did not change: they hold what they held), each
/// library holds the problems it held, and each entry of the source table the
/// kernel holds is as it was. The caller checks what the kernel holds of the
/// component: its problems and metadata (see [_Written]).
class _Kept {
  _Kept(
    this.libraries,
    this.sources, {
    this.bytes,
    this.digest,
    this.whole = false,
    this.anyOrder = false,
  }) : problems = digest != null
           ? null
           : [
               for (final Library library in libraries)
                 library.problemsAsJson?.toList(),
             ];

  final List<Library> libraries;

  /// The problems of each library; null for a digest, which is of the
  /// library stripped of them.
  final List<List<String>?>? problems;

  /// The entries of the source table; null when the kernel is not kept.
  final List<_SourceEntry>? sources;
  final Uint8List? bytes;
  final String? digest;

  /// Whether the digest is of a library that keeps offsets and sources.
  final bool whole;

  /// Whether [libraries] are the members of a group a seed copied from the
  /// last kernels, in file order: the bytes keep the order the component of
  /// the compile that wrote them had, and a component of the seed's state
  /// orders a cycle's libraries differently, so [fits] takes the members in
  /// any order.
  final bool anyOrder;

  /// This kernel as a kept group of a normal write: [fits] then takes
  /// its libraries in the order [libraries] holds only.
  _Kept ordered() =>
      _Kept(libraries, sources, bytes: bytes, digest: digest, whole: whole);

  /// Whether [now], the libraries of a kernel to write, write this one,
  /// with the source table [table].
  bool fits(List<Library> now, Set<Library> reused, Map<Uri, Source> table) {
    final List<_SourceEntry>? sources = this.sources;
    final List<List<String>?>? problems = this.problems;
    if (sources == null || now.length != libraries.length) return false;
    // Each library of the kernel, with the problems it had.
    final byNode = Map<Library, int>.identity();
    if (anyOrder) {
      for (final (int i, Library library) in libraries.indexed) {
        byNode[library] = i;
      }
    }
    for (final (int i, Library library) in now.indexed) {
      final int? at = anyOrder ? byNode[library] : i;
      if (at == null ||
          (!anyOrder && !identical(library, libraries[i])) ||
          !reused.contains(library) ||
          (problems != null &&
              !_sameObjects(library.problemsAsJson, problems[at]))) {
        return false;
      }
    }
    for (final _SourceEntry entry in sources) {
      final Source? source = table[entry.uri];
      final Source? then = entry.source;
      if (!identical(source, then) &&
          (source == null ||
              then == null ||
              source.importUri != then.importUri ||
              source.fileUri != then.fileUri ||
              !_sameObjects(source.lineStarts, then.lineStarts) ||
              !_sameObjects(source.source, then.source))) {
        return false;
      }
      if (!_sameObjects(
        source?.constantCoverageConstructors?.toList(),
        entry.coverage,
      )) {
        return false;
      }
    }
    return true;
  }
}

/// A kept module's outline: its [bytes], and the [digests], kinds ([whole])
/// and [exports] of the libraries it was written from, as the component
/// orders them.
class _Outline {
  _Outline(
    List<Library> order,
    Map<Library, String> digests,
    Set<Library> whole,
    this.bytes,
  ) : digests = [for (final Library library in order) digests[library]!],
      whole = [for (final Library library in order) whole.contains(library)],
      exports = [
        for (final Library library in order) library.additionalExports.toList(),
      ];

  final List<String> digests;
  final List<bool> whole;
  final List<List<Reference>> exports;
  final Uint8List bytes;

  /// Whether the outline of the libraries [order] names, with [digests],
  /// of which [whole] keep offsets, is this one.
  ///
  /// A library's digest is of its outline by itself, without what it
  /// re-exports; the same digest, kind and exports in the same order write
  /// the same outline.
  bool fits(
    List<Library> order,
    Map<Library, String> digests,
    Set<Library> whole,
  ) {
    if (order.length != this.digests.length) return false;
    for (final (int i, Library library) in order.indexed) {
      if (digests[library] != this.digests[i] ||
          whole.contains(library) != this.whole[i] ||
          !_sameObjects(library.additionalExports, exports[i])) {
        return false;
      }
    }
    return true;
  }
}

/// Whether [a] and [b] hold the same objects in the same order; null holds
/// none.
bool _sameObjects(List<Object?>? a, List<Object?>? b) {
  if (identical(a, b)) return true;
  final List<Object?> x = a ?? const [];
  final List<Object?> y = b ?? const [];
  if (x.length != y.length) return false;
  for (var i = 0; i < x.length; i++) {
    if (!identical(x[i], y[i]) && x[i] != y[i]) return false;
  }
  return true;
}

class _Bytes implements Sink<List<int>> {
  final BytesBuilder builder = BytesBuilder(copy: false);
  @override
  void add(List<int> data) => builder.add(data);
  @override
  void close() {}
}

/// The megabytes of a `--<flag>=N` budget, or null for 0: no budget.
int? _megabytes(String arg) {
  final int megabytes = int.parse(arg.substring(arg.indexOf('=') + 1));
  return megabytes > 0 ? megabytes : null;
}

/// The module budget `RULES_DART_MODULE_BUDGET_MB` sets, for measuring; a
/// `--module-budget-mb` flag overrides it.
int _moduleBudgetFromEnvironment() {
  final String? text = Platform.environment['RULES_DART_MODULE_BUDGET_MB'];
  if (text == null || text.isEmpty) return Compiler.defaultModuleBudgetMb;
  return int.tryParse(text) ??
      (throw FormatException(
        'RULES_DART_MODULE_BUDGET_MB is not a number of megabytes: $text',
      ));
}

Future<void> main(List<String> argv) async {
  int? maxRssMb;
  int? evictOthersAboveMb;
  int keepModuleMinSources = Compiler.defaultKeepModuleMinSources;
  int moduleBudgetMb = _moduleBudgetFromEnvironment();
  int moduleKbPerSource = Compiler.defaultModuleKbPerSource;
  int bundleMinKernels = _defaultBundleMinKernels;
  int bundleKernels = _defaultBundleKernels;
  var persistent = false;
  var depEditSeed = false;
  var verifyDepEdit = false;
  var depEditRule = 'used';
  var depEditClosurePercent = 50;
  final rest = <String>[];
  final args = argv.toList();
  final bool timing = takeWorkerTiming(args);
  for (final String arg in args) {
    if (arg == '--persistent_worker') {
      persistent = true;
    } else if (arg == '--dep-edit-seed') {
      depEditSeed = true;
    } else if (arg == '--verify-dep-edit') {
      verifyDepEdit = true;
    } else if (arg.startsWith('--dep-edit-closure-percent=')) {
      depEditClosurePercent = int.parse(
        arg.substring('--dep-edit-closure-percent='.length),
      );
    } else if (arg.startsWith('--dep-edit-rule=')) {
      depEditRule = arg.substring('--dep-edit-rule='.length);
    } else if (arg.startsWith('--max-rss-mb=')) {
      maxRssMb = _megabytes(arg);
    } else if (arg.startsWith('--evict-others-above-mb=')) {
      // The last one wins: a `--worker_extra_flag` comes after the rules'.
      evictOthersAboveMb = _megabytes(arg);
    } else if (arg.startsWith('--keep-module-min-sources=')) {
      keepModuleMinSources = int.parse(arg.substring(arg.indexOf('=') + 1));
    } else if (arg.startsWith('--module-budget-mb=')) {
      moduleBudgetMb = int.parse(arg.substring(arg.indexOf('=') + 1));
    } else if (arg.startsWith('--bundle-min-kernels=')) {
      bundleMinKernels = int.parse(arg.substring(arg.indexOf('=') + 1));
    } else if (arg.startsWith('--bundle-kernels=')) {
      bundleKernels = int.parse(arg.substring(arg.indexOf('=') + 1));
      if (bundleKernels <= 0) {
        throw FormatException(
          '--bundle-kernels must be a positive number of kernels per bundle '
          '(0 turns bundling off with --bundle-min-kernels=0): $arg',
        );
      }
    } else if (arg.startsWith('--module-kb-per-source=')) {
      moduleKbPerSource = int.parse(arg.substring(arg.indexOf('=') + 1));
      if (moduleKbPerSource <= 0) {
        throw FormatException(
          '--module-kb-per-source must be a positive number of kilobytes '
          '(a kept module costs at least that much per source): $arg',
        );
      }
    } else {
      rest.add(arg);
    }
  }
  final compiler = Compiler(
    persistent: persistent,
    maxRssMb: maxRssMb,
    evictOthersAboveMb: evictOthersAboveMb,
    timing: timing,
    depEditSeed: depEditSeed,
    verifyDepEdit: verifyDepEdit,
    depEditRule: depEditRule,
    depEditClosurePercent: depEditClosurePercent,
    keepModuleMinSources: keepModuleMinSources,
    moduleBudgetMb: moduleBudgetMb,
    moduleKbPerSource: moduleKbPerSource,
    bundleMinKernels: bundleMinKernels,
    bundleKernels: bundleKernels,
  );
  if (persistent) {
    await serveWorker(
      input: stdin,
      output: stdout,
      maxConcurrent: 1,
      handle: (Uint8List frame, _) async {
        final request = WorkerRequest.read(frame);
        final log = StringBuffer();
        final int code = await compiler.compile(
          request.arguments,
          request.inputs,
          log,
        );
        return (exitCode: code, output: log.toString());
      },
    );
    await stdout.flush();
    exit(0);
  }
  final log = StringBuffer();
  final int code = await compiler.compile(
    expandParamFiles(rest),
    const {},
    log,
  );
  if (code != 0) stderr.write(log);
  await stderr.flush();
  exit(code);
}

/// A dependency module's `.libraries`: what each source file is, by key,
/// and how many name shards the module wrote.
typedef _Listed = ({Map<String, String> kinds, int shards});

/// What a module used of a dependency module whose library digests are
/// inputs: the key of each library (null when not known) and the shard of
/// each name it looks up (null when every shard counts).
typedef _Used = ({Set<String>? keys, Set<int>? shards});

/// How a request is compiled: on a state of the module's own when the worker
/// keeps the module ([auto]), or on the state every module of its target and
/// environment shares ([shared]).
enum _Mode { auto, shared }

/// A library module the worker keeps compiled, for its next request.
///
/// A worker compiles every module on the state of its target and
/// environment, which keeps the platform and the dependency outlines it
/// loaded but compiles every source of each request again: a one-line edit
/// recompiles the whole package. A module of at least
/// `--keep-module-min-sources` sources (the default is
/// [Compiler.defaultKeepModuleMinSources]) is compiled on a state of its own
/// instead, and kept after the request: the next request for the module
/// compiles only the sources that changed (by the digests Bazel sends), the
/// libraries that import them, and, for an edit that leaves a library's
/// outline as it was, only that library's bodies. Every other library is the
/// one the last compile made, so the module, outline and digests it writes
/// are byte-identical to a compile from a fresh state.
///
/// The state is kept by [key]: every argument of the request, the sources
/// and their files, the digests of the platform, the package config and
/// each dependency outline, and each dependency's index. When any of those
/// changes, the module starts over from a fresh state; so it does when the
/// previous request failed, threw or left a library out, and when the front
/// end reused a library whose source changed. A module that leaves a
/// library out (it compiles twice) is compiled on the shared state while its
/// key holds.
///
/// The worker keeps several modules, beside its shared states, the least
/// recently used going first once their estimated cost passes
/// `--module-budget-mb` (see [ModuleLru]); each is a front-end state of its
/// own, so a request never sees another module's. The budget of
/// `--max-rss-mb` drops them as it drops a shared state; the budget of
/// `--evict-others-above-mb` does not, so a module outlives the requests
/// for its dependants and the executable between two of its own.
class _ModuleState {
  _ModuleState(
    this.key,
    this.state,
    this.sources,
    this.libraries,
    this.needed,
    this.metadata,
    this.written,
    this.uses,
    this.env, {
    this.ownKey = '',
    this.seeded = false,
    this.inputs = const {},
  });

  /// The digest of each dependency outline the compile read, by its URI: a
  /// seed looks at the outlines whose digest changed, and no others.
  final Map<Uri, List<int>> inputs;

  /// Whether the state was made from a seed (see [Compiler._seedModule]): the
  /// libraries it holds from kernels are entry points by their library, not
  /// by each source.
  final bool seeded;

  /// What the module's compile depends on but its own sources.
  final String key;

  /// [key] without the dependency outlines (see [_ownKey]).
  final String ownKey;

  final fe.InitializedCompilerState state;

  /// The digest of each input source, by its path with forward slashes.
  final Map<String, String> sources;

  /// The module's libraries the last compile wrote, by identity: a library
  /// the front end reuses is the very node.
  final Set<Library> libraries;

  /// The dependency outlines the module's compiles needed, as the
  /// unused-inputs list counts them.
  final Set<Uri?> needed;

  /// The metadata the last compile wrote its libraries with (see
  /// [_carryMetadata]).
  final Map<String, MetadataRepository<dynamic>> metadata;

  /// What the last compile wrote, which the next writes again where nothing
  /// changed (see [Compiler._write]).
  final _Written? written;

  /// What each library uses of the module's dependencies, as the last
  /// compile found it (see [_LibraryUses]).
  final Map<Library, _LibraryUses> uses;

  /// What the module's compiles read of the environment.
  final EnvReads env;
}

/// What one library of a kept module uses of the module's dependencies:
/// what [Compiler._constantClasses] finds in it, and the names it looks up in scope
/// ([lookedUpNames]), once scanned. A library the front end reuses is the
/// very node, with the same sources, so its next compile finds the same.
class _LibraryUses {
  _ConstantClasses? classes;
  bool scanned = false;
  Set<String>? names;
}

/// Adds to [component]'s metadata what [previous] holds for the nodes of
/// the [reused] libraries, of the [before] libraries the last compile wrote.
///
/// The front end's result carries the metadata of the libraries it compiled
/// (the VM target's call-site attributes, for one), made as it transformed
/// them; a library it reused is not transformed again, so what the last
/// compile attached to it is copied over, by node. The metadata of a library
/// that was compiled again is the new one, and nothing of a library that is
/// gone stays.
void _carryMetadata(
  Component component,
  Map<String, MetadataRepository<dynamic>> previous,
  Set<Library> before,
  Set<Library> reused,
) {
  final libraryOf = Map<TreeNode, Library?>.identity();
  Library? enclosing(TreeNode node) {
    final path = <TreeNode>[];
    TreeNode? at = node;
    Library? found;
    while (at != null) {
      if (libraryOf.containsKey(at)) {
        found = libraryOf[at];
        break;
      }
      if (at is Library) {
        found = at;
        break;
      }
      path.add(at);
      at = at.parent;
    }
    for (final TreeNode step in path) {
      libraryOf[step] = found;
    }
    return found;
  }

  // Whether [node] belongs to a library of the last compile that this one
  // did not reuse, or to none.
  bool stale(Node node) {
    if (node is! TreeNode || node is Component) return false;
    final Library? library = enclosing(node);
    return library == null ||
        (before.contains(library) && !reused.contains(library));
  }

  for (final MapEntry(key: String tag, value: MetadataRepository<dynamic> old)
      in previous.entries) {
    final MetadataRepository<dynamic> now = component.metadata[tag] ??= old;
    if (identical(now, old)) {
      // The same repository: it holds this compile's metadata too.
      old.mapping.removeWhere((Node node, _) => stale(node));
      continue;
    }
    final Map<Node, dynamic> into = now.mapping;
    for (final MapEntry<Node, dynamic> entry in old.mapping.entries) {
      if (entry.key case final TreeNode node
          when reused.contains(enclosing(node)) && !into.containsKey(node)) {
        into[node] = entry.value;
      }
    }
  }
}

/// [path] with forward slashes, as a key the same on every host.
String _posix(String path) => path.replaceAll(r'\', '/');

/// The key of a kept module (see [_ModuleState.key]).
String _moduleKey(
  Request r,
  Map<Uri, List<int>> inputDigests,
  List<String> indexes,
  List<int> packagesDigest,
) {
  final text = StringBuffer();
  void add(Object value) => text
    ..write(value)
    ..write('\u0000');
  // What a test says of the worker's memory is not an input of the compile.
  for (var i = 0; i < r.arguments.length; i++) {
    if (r.arguments[i] == '--rss-mb-for-test') {
      i++;
      continue;
    }
    add(_posix(r.arguments[i]));
  }
  add('sources');
  r.sources.forEach(add);
  add('files');
  r.inputSources.map(_posix).forEach(add);
  add('state');
  add(r.stateKey);
  add('digests');
  final List<Uri> inputs = inputDigests.keys.toList()
    ..sort((a, b) => '$a'.compareTo('$b'));
  for (final Uri input in inputs) {
    add(input);
    add(_hex(inputDigests[input]!));
  }
  add('indexes');
  indexes.forEach(add);
  add('packages');
  add(_hex(packagesDigest));
  return _hex(sha256Of(utf8.encode('$text')));
}

/// The key of a kept module without what its dependencies are: the arguments,
/// the sources and their files, the state key, the platform and the package
/// config. The same [_moduleKey] and this one mean that only the dependency
/// outlines (and the indexes that name them) changed.
String _ownKey(Request r, List<int> platformDigest, List<int> packagesDigest) {
  final text = StringBuffer();
  void add(Object value) => text
    ..write(value)
    ..write('\u0000');
  for (var i = 0; i < r.arguments.length; i++) {
    if (r.arguments[i] == '--rss-mb-for-test') {
      i++;
      continue;
    }
    add(_posix(r.arguments[i]));
  }
  add('sources');
  r.sources.forEach(add);
  add('files');
  r.inputSources.map(_posix).forEach(add);
  add('state');
  add(r.stateKey);
  add('platform');
  add(_hex(platformDigest));
  add('packages');
  add(_hex(packagesDigest));
  return _hex(sha256Of(utf8.encode('$text')));
}

/// What a compile that writes a closed outline (`--write-closure`) knows of
/// its dependency modules: where they are, which module defines each
/// library, and what each names.
class _ClosureRequest {
  _ClosureRequest(this.modules, this.moduleOf, this.refsOf, this.staticDirs);

  final InputModules modules;

  /// The directory of the module that defines each library, by import URI.
  final Map<String, String> moduleOf;

  /// The libraries each module's outline names, or null when it records none.
  final Map<String, Set<String>?> refsOf;

  /// The modules every dependant declares: no outline carries them.
  final Set<String> staticDirs;
}

/// The library of the node [reference] names, or null when it is bound to
/// none.
Library? _libraryOfReference(Reference reference) => switch (reference.node) {
  final Member node => node.enclosingLibrary,
  final Class node => node.enclosingLibrary,
  final Typedef node => node.enclosingLibrary,
  final Extension node => node.enclosingLibrary,
  final ExtensionTypeDeclaration node => node.enclosingLibrary,
  _ => null,
};

/// The import URI of each library of another module that [own] names, in
/// declarations, constants and re-exports (not in imports), or null when a
/// reference is bound to no node. [own] are stripped to their outline.
Set<String>? _namedOutside(List<Library> own) {
  final inside = {for (final Library library in own) library.importUri};
  final named = <Uri>{};
  for (final Library library in own) {
    final visitor = _NamedLibraries();
    try {
      visitor.collect(library);
    } on Object {
      return null;
    }
    for (final Library target in visitor.libraries) {
      named.add(target.importUri);
    }
    // An `export` the outline keeps binds to its target, which a module must
    // carry (see [_withoutImports]).
    for (final LibraryDependency dependency in library.dependencies) {
      if (dependency.isExport) named.add(dependency.targetLibrary.importUri);
    }
    for (final Reference export in library.additionalExports) {
      final Library? target = _libraryOfReference(export);
      if (target == null) return null;
      named.add(target.importUri);
    }
  }
  return {
    for (final Uri uri in named)
      if (!inside.contains(uri) && !uri.isScheme('dart')) '$uri',
  };
}

/// The directories of the modules [own]'s outline reaches: those that define
/// a library it names ([named]) and, transitively, what theirs name; all the
/// request's modules when that is unknown. [own] are stripped to their outline.
List<String> _reachedDirs(
  _ClosureRequest request,
  List<Library> own,
  Set<String>? named,
) {
  final inside = {for (final Library library in own) '${library.importUri}'};
  final List<String> all = [
    for (final String dir in request.modules.dirs)
      if (!request.staticDirs.contains(dir)) dir,
  ];
  return named == null
      ? all
      : reachedModules(
          named: named,
          moduleOf: request.moduleOf,
          refsOf: request.refsOf,
          all: all,
          ignored: (String library) =>
              inside.contains(library) ||
              library.startsWith('dart:') ||
              request.staticDirs.contains(request.moduleOf[library]),
        );
}

/// Writes the modules [own]'s outline reaches below [outline]`/closure`, and
/// returns the index entries that say so (see `module_closure.dart`). [own]
/// [bytes] is the outline written; [named] is [_namedOutside] of the module
/// and [dirs] the modules it reaches (see [_reachedDirs]).
Map<String, Object?> _writeClosure(
  _ClosureRequest request,
  Uint8List? bytes,
  String outline,
  Set<String>? named,
  List<String> dirs,
) {
  final ids = <String>[];
  for (final String dir in dirs) {
    final Map<String, dynamic>? index = readModuleIndex(dir);
    final Object? name = index?['outline'];
    if (index == null || name is! String) continue;
    final Uint8List dill = File('$dir/$name').readAsBytesSync();
    final String id = _hex(sha256Of(dill));
    ids.add(id);
    final target = Directory('$outline/$closureDir/$id')
      ..createSync(recursive: true);
    File('${target.path}/$name').writeAsBytesSync(dill);
    File('${target.path}/index.json').writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert({for (final MapEntry(:String key, :Object? value) in index.entries)
        if (key != 'closure') key: value, 'id': id})}\n',
    );
  }
  ids.sort();
  return {
    if (bytes != null) 'id': _hex(sha256Of(bytes)),
    'refs': ?(named == null ? null : (named.toList()..sort())),
    'closure': ids,
  };
}

/// Drops the imports of [library] that name a library neither in [own] nor
/// in a module of [carried] (the modules the outline carries; [moduleOf] says
/// which defines each library), and returns what puts them back.
///
/// The front end loads a library of a dependency outline only when a library
/// it has loaded reaches it by a dependency; a reference alone loads it after
/// the class hierarchy is built, and its classes have no info ("No class info
/// for ..."). So an import of a library of the module itself, or of a carried
/// module (it binds), stays, and so does every `export`. Any other import
/// goes: no module need carry its target, and the front end binds the target
/// of every import it keeps.
void Function() _withoutImports(
  Library library,
  Set<Library> own,
  Map<String, String> moduleOf,
  Set<String> carried,
) {
  final List<LibraryDependency> dependencies = List.of(library.dependencies);
  library.dependencies.removeWhere(
    (LibraryDependency d) =>
        !d.isExport &&
        !own.contains(d.targetLibrary) &&
        !carried.contains(moduleOf['${d.targetLibrary.importUri}']),
  );
  return () => library.dependencies
    ..clear()
    ..addAll(dependencies);
}
