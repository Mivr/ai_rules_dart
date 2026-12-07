import 'dart:convert';
import 'dart:io';

/// Provides access to Bazel runfiles — data files made available at runtime
/// via the `data` attribute of rules like `dart_binary`.
///
/// Supports three resolution strategies:
/// 1. **Directory-based** — a runfiles directory tree (Unix default)
/// 2. **Manifest-based** — a flat file mapping runfile paths to real paths
///    (Windows without symlink support, or `--noenable_runfiles`)
/// 3. **Both** — tries directory first, falls back to manifest
///
/// Usage:
/// ```dart
/// import 'package:runfiles/runfiles.dart';
///
/// void main() {
///   final r = Runfiles.create();
///   final path = r.rlocation('my_dep/path/to/data.txt');
///   print(File(path).readAsStringSync());
/// }
/// ```
class Runfiles {
  final String? _directory;
  final Map<String, String>? _manifest;

  /// Bzlmod repo-mapping table. Keyed by `(sourceCanonical, apparent)` →
  /// targetCanonical. Empty-string source canonical means "main module".
  /// See https://bazel.build/external/extension#bzlmod_repo_mapping for
  /// the format.
  final Map<(String, String), String> _repoMapping;

  final String _defaultSourceRepo;

  /// Low-level constructor that takes pre-parsed state. Most callers
  /// should use [Runfiles.create] (or [forRepo] on an existing instance);
  /// `fromState` exists for tests and for embedders that supply their
  /// own runfiles tree representation.
  Runfiles.fromState({
    String? directory,
    Map<String, String>? manifest,
    Map<(String, String), String>? repoMapping,
    String defaultSourceRepo = '',
  }) : _directory = directory,
       _manifest = manifest,
       _repoMapping = repoMapping ?? const {},
       _defaultSourceRepo = defaultSourceRepo;

  /// Creates a [Runfiles] instance by probing environment variables and
  /// filesystem paths.
  ///
  /// Resolution order:
  /// 1. `RUNFILES_DIR` environment variable (set by `bazel test`)
  /// 2. `RUNFILES_MANIFEST_FILE` environment variable (manifest-only mode)
  /// 3. `<executable>.runfiles` directory next to the running binary
  ///    (also probed next to `Platform.script`, including the `.dill`-stripped
  ///    stem, for kernels executed directly via `dart <path>.dill`)
  /// 4. `<executable>.exe.runfiles` directory (Windows .exe launcher)
  /// 5. `<executable>.runfiles_manifest` file
  /// 6. `<executable>.exe.runfiles_manifest` file
  /// 7. `<executable>.runfiles/MANIFEST` (manifest-only mode without
  ///    `RUNFILES_MANIFEST_FILE`, including the `.exe` and `Platform.script`
  ///    variants above)
  ///
  /// A directory found next to the executable is held by its resolved
  /// path, so [rlocation] keeps working after a symlink on the way to it,
  /// such as `bazel-bin`, is repointed.
  ///
  /// If a `_repo_mapping` file is present at the runfiles root (always
  /// the case under bzlmod; absent under WORKSPACE-only builds), it's
  /// parsed and consulted by [rlocation] for apparent → canonical repo
  /// translation.
  ///
  /// [sourceRepository] is the canonical bzlmod repo name of the caller —
  /// the default `''` means "main module" and is correct for any binary
  /// whose `dart_binary` target lives in the main Bazel module. A binary
  /// shipping as a Bazel dep of another module should pass its own
  /// canonical name (e.g. `'foo+'`) so apparent-repo lookups in
  /// [rlocation] resolve from that module's perspective.
  ///
  /// Throws [StateError] if no runfiles can be found.
  factory Runfiles.create({String sourceRepository = ''}) =>
      tryCreate(sourceRepository: sourceRepository) ??
      (throw StateError(
        'Could not find runfiles directory or manifest. '
        'Run via `bazel run` or `bazel test`.',
      ));

  /// Like [Runfiles.create], and returns null where that throws: no runfiles
  /// directory or manifest can be found.
  static Runfiles? tryCreate({String sourceRepository = ''}) {
    final Map<String, String> env = Platform.environment;
    String? directory = _directoryFromEnv(env);
    Map<String, String>? manifest = _manifestFromEnv(env);

    // Under `--noenable_runfiles`, Bazel still creates a `.runfiles` directory
    // containing only a `MANIFEST` file (and an empty workspace subdirectory).
    // When `RUNFILES_DIR` is set without `RUNFILES_MANIFEST_FILE` (for example
    // under `bazel run --noenable_runfiles`), load that manifest too so
    // `rlocation` resolves from the manifest rather than the empty directory.
    manifest ??= _manifestBesideDirectory(directory, env['RUNFILES_DIR']);

    // 3-6. Probe from executable path (or Platform.script for kernel binaries)
    if (directory == null && manifest == null) {
      final List<String> bases = _probeBases();
      directory ??= _directoryBesideBases(bases);
      manifest ??= _manifestBesideBases(bases);
    }

    if (directory == null && manifest == null) return null;

    return Runfiles.fromState(
      directory: directory,
      manifest: manifest,
      repoMapping: _loadRepoMapping(directory: directory, manifest: manifest),
      defaultSourceRepo: sourceRepository,
    );
  }

  /// Step 1: the `RUNFILES_DIR` environment variable (set by `bazel test`),
  /// held by its resolved path so [rlocation] keeps working after a symlink
  /// on the way to it, such as `bazel-bin`, is repointed.
  static String? _directoryFromEnv(Map<String, String> env) {
    final String? runfilesDir = env['RUNFILES_DIR'];
    if (runfilesDir != null &&
        runfilesDir.isNotEmpty &&
        Directory(runfilesDir).existsSync()) {
      return Directory(runfilesDir).resolveSymbolicLinksSync();
    }
    return null;
  }

  /// Step 2: the `RUNFILES_MANIFEST_FILE` environment variable
  /// (manifest-only mode).
  static Map<String, String>? _manifestFromEnv(Map<String, String> env) {
    final String? manifestFile = env['RUNFILES_MANIFEST_FILE'];
    if (manifestFile != null &&
        manifestFile.isNotEmpty &&
        File(manifestFile).existsSync()) {
      return _parseManifest(manifestFile);
    }
    return null;
  }

  /// The `MANIFEST` next to a `RUNFILES_DIR` tree (or its `_manifest`
  /// sibling), for `--noenable_runfiles` runs where the directory alone
  /// resolves nothing.
  static Map<String, String>? _manifestBesideDirectory(
    String? directory,
    String? runfilesDir,
  ) {
    if (directory == null) return null;
    for (final candidate in [
      if (runfilesDir != null && runfilesDir.isNotEmpty) ...[
        '$runfilesDir/MANIFEST',
        '${runfilesDir}_manifest',
      ],
      '$directory/MANIFEST',
      '${directory}_manifest',
    ]) {
      if (File(candidate).existsSync()) {
        return _parseManifest(candidate);
      }
    }
    return null;
  }

  /// Steps 3-6: the executable path plus the `Platform.script` kernel paths
  /// to probe runfiles layouts beside. Uses `Platform.executable` (not
  /// resolvedExecutable) to preserve the symlink path: Bazel materializes
  /// .runfiles/ next to the symlink, not next to the resolved binary. When a
  /// `.dill` kernel is executed directly via `dart <path>.dill` (such as a
  /// `generator_bin` worker), `Platform.executable` is the SDK VM and the
  /// runfiles tree sits next to `Platform.script` (or its launcher stem when
  /// `launcher = True`).
  static List<String> _probeBases() {
    final bases = <String>[Platform.executable];
    final Uri scriptUri = Platform.script;
    if (scriptUri.isScheme('file')) {
      try {
        final String scriptPath = scriptUri.toFilePath();
        if (scriptPath.isNotEmpty) {
          bases.add(scriptPath);
          if (scriptPath.endsWith('.dill')) {
            bases.add(scriptPath.substring(0, scriptPath.length - 5));
          }
        }
      } on UnsupportedError {
        // Ignore non-file script URIs.
      }
    }
    return bases;
  }

  /// The `.runfiles` (or `.exe.runfiles`) directory beside one of [bases],
  /// held by its resolved path: that path runs through the symlink, and
  /// `./bazel-bin/...` is repointed by the next build in another
  /// configuration.
  static String? _directoryBesideBases(List<String> bases) {
    for (final base in bases) {
      for (final candidate in ['$base.runfiles', '$base.exe.runfiles']) {
        if (Directory(candidate).existsSync()) {
          // Hold the tree where it really is, not the path that found it.
          // That path runs through the symlink, and `./bazel-bin/...` is
          // repointed by the next build in another configuration.
          return Directory(candidate).resolveSymbolicLinksSync();
        }
      }
    }
    return null;
  }

  /// The runfiles manifest beside one of [bases]: the `_manifest` files or
  /// the `MANIFEST` inside a `.runfiles` tree.
  static Map<String, String>? _manifestBesideBases(List<String> bases) {
    for (final base in bases) {
      for (final candidate in [
        '$base.runfiles_manifest',
        '$base.exe.runfiles_manifest',
        '$base.runfiles/MANIFEST',
        '$base.exe.runfiles/MANIFEST',
      ]) {
        if (File(candidate).existsSync()) {
          return _parseManifest(candidate);
        }
      }
    }
    return null;
  }

  /// Returns a [Runfiles] that shares the underlying directory, manifest,
  /// and repo-mapping table but resolves [rlocation] from
  /// [sourceRepository]'s perspective.
  ///
  /// Library code that calls [rlocation] without an explicit `sourceRepo:`
  /// should hold a `forRepo`-derived view, otherwise lookups use the
  /// binary's source repo and resolve apparent names from the wrong
  /// module's perspective under bzlmod with version skew.
  Runfiles forRepo(String sourceRepository) => Runfiles.fromState(
    directory: _directory,
    manifest: _manifest,
    repoMapping: _repoMapping,
    defaultSourceRepo: sourceRepository,
  );

  /// Returns the absolute path to a runfile.
  ///
  /// [path] is the runfiles-relative path. The first segment is treated
  /// as an *apparent* repo name and looked up in `_repo_mapping` to find
  /// the *canonical* repo Bazel actually wrote into runfiles (e.g.
  /// apparent `quiche_dart` → canonical `quiche_dart+` under bzlmod).
  ///
  /// Pass [sourceRepo] (canonical name of the calling repo) to look up
  /// the mapping from a non-main module's perspective. Defaults to the
  /// main module ('').
  ///
  /// If the apparent name has no mapping, the path is used verbatim —
  /// preserves backwards compatibility for already-canonical paths and
  /// for non-bzlmod (WORKSPACE) builds where _repo_mapping is absent.
  String rlocation(String path, {String? sourceRepo}) =>
      tryRlocation(path, sourceRepo: sourceRepo) ??
      (throw StateError('Could not resolve runfile: $path'));

  /// Like [rlocation], and returns null where that throws: the path is not in
  /// the manifest and there is no runfiles directory to look under.
  String? tryRlocation(String path, {String? sourceRepo}) {
    final String source = sourceRepo ?? _defaultSourceRepo;
    final String translated = _applyRepoMapping(path, source);

    // Manifest takes priority — it's the source of truth on Windows and
    // in manifest-only mode.
    final Map<String, String>? manifest = _manifest;
    if (manifest != null) {
      final String? mapped = manifest[translated];
      if (mapped != null) return mapped;
      // Tree artifacts (declared directories) appear in the manifest as a
      // single entry for the directory root (`<repo>/<pkg>/<dir> <real-dir>`).
      // Walk parent prefixes so files inside a tree artifact resolve too.
      for (
        int slash = translated.lastIndexOf('/');
        slash > 0;
        slash = translated.lastIndexOf('/', slash - 1)
      ) {
        final String? prefix = manifest[translated.substring(0, slash)];
        if (prefix != null) {
          return '$prefix${translated.substring(slash)}';
        }
      }
    }

    if (_directory != null) return '$_directory/$translated';

    return null;
  }

  String _applyRepoMapping(String path, String sourceRepo) {
    if (_repoMapping.isEmpty) return path;
    final int slash = path.indexOf('/');
    final String apparent = slash < 0 ? path : path.substring(0, slash);
    final String rest = slash < 0 ? '' : path.substring(slash);
    final String? canonical = _repoMapping[(sourceRepo, apparent)];
    if (canonical == null) return path;
    return '$canonical$rest';
  }

  /// Parses a Bazel runfiles manifest file.
  ///
  /// Each line is `<runfiles-path> <real-path>`, split at its first space, so
  /// the real path may hold spaces. A line whose runfiles path holds a space, a
  /// newline or a backslash starts with a space instead and writes those as
  /// `\s`, `\n` and `\b`, in the runfiles path and the real path alike, as
  /// Bazel's own runfiles libraries read it. (`rules_dart`'s test launcher reads
  /// manifest lines the same way: `parseManifestLine` in
  /// `dart/private/tools/test_runner_workspace.dart`; keep the two alike.)
  static Map<String, String> _parseManifest(String path) {
    final result = <String, String>{};
    for (final String line in File(path).readAsLinesSync()) {
      final int idx;
      final String key;
      final String value;
      if (line.startsWith(' ')) {
        idx = line.indexOf(' ', 1);
        if (idx < 0) continue;
        key = _unescapeManifest(line.substring(1, idx));
        value = _unescapeManifest(line.substring(idx + 1));
      } else {
        idx = line.indexOf(' ');
        if (idx <= 0) continue;
        key = line.substring(0, idx);
        value = line.substring(idx + 1);
      }
      result[key] = value;
    }
    return result;
  }

  /// Reads a manifest line's `\s`, `\n` and `\b` as a space, a newline and a
  /// backslash.
  static String _unescapeManifest(String text) => text.replaceAllMapped(
    RegExp(r'\\([snb])'),
    (Match m) => switch (m[1]) {
      's' => ' ',
      'n' => '\n',
      _ => r'\',
    },
  );

  /// Parses bzlmod `_repo_mapping` file *content* into a
  /// `(sourceCanonical, apparent) → targetCanonical` table. Each line is
  /// `source,apparent,target`; the source field may be empty (main
  /// module). Lines with a different column count are skipped.
  static Map<(String, String), String> parseRepoMapping(String content) {
    final out = <(String, String), String>{};
    for (final String line in const LineSplitter().convert(content)) {
      if (line.isEmpty) continue;
      final List<String> parts = line.split(',');
      if (parts.length != 3) continue;
      out[(parts[0], parts[1])] = parts[2];
    }
    return out;
  }

  static Map<(String, String), String> _loadRepoMapping({
    String? directory,
    Map<String, String>? manifest,
  }) {
    String? content;
    final String? mapped = manifest?['_repo_mapping'];
    if (mapped != null && File(mapped).existsSync()) {
      content = File(mapped).readAsStringSync();
    } else if (directory != null) {
      final f = File('$directory/_repo_mapping');
      if (f.existsSync()) content = f.readAsStringSync();
    }
    return content == null ? const {} : parseRepoMapping(content);
  }
}
