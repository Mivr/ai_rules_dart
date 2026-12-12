/// Which libraries of an analyze session a change of other libraries' API
/// reaches, told from the requirements the analyzer with fine-grained
/// dependencies stored, without loading the others.
library;

import 'dart:typed_data';

import 'package:analyzer/src/binary/binary_reader.dart' show BinaryReader;
import 'package:analyzer/src/dart/analysis/driver.dart' show AnalysisDriver;
import 'package:analyzer/src/dart/analysis/file_state.dart'
    show LibraryFileKind;
import 'package:analyzer/src/dart/analysis/library_graph.dart'
    show LibraryCycle;
import 'package:analyzer/src/fine/requirements.dart'
    show RequirementsManifestDigest;
import 'package:analyzer/src/summary/api_signature.dart' show Hash;
import 'package:analyzer/src/summary2/linked_element_factory.dart'
    show LinkedElementFactory;

/// What the linked cycles and the diagnostics of a session's libraries
/// require of other libraries.
///
/// The analyzer stores with each the hash of the manifest of every library
/// it used, and takes it again while those hashes are the same (a digest).
/// So once all of them held, only those that used a library whose hash
/// changed since may not hold, and only they are asked about.
final class LibraryRequirements {
  /// The last digest stored or read for each linked cycle, by its key.
  final Map<String, _Digest> _ofCycles = {};

  /// The digest that held for each library's diagnostics when last asked
  /// for, by the path of its library file; none for diagnostics the analyzer
  /// must check further each time.
  final Map<String, _Digest> _ofDiagnostics = {};

  /// The API of each cycle's own files when last loaded, by its key. Its
  /// digest does not cover them: an edit of a file may change what another's
  /// directive means.
  final Map<String, String> _signatures = {};

  /// The hash of each source library's manifest when last loaded.
  final Map<Uri, Hash> _hashes = {};

  _Digest? _diagnostics;

  /// The cycles the last [reachedBy] loaded.
  int lastLoaded = 0;

  /// Takes note of the store's entry of [key], when it is a digest.
  void sawEntry(String key, Uint8List bytes) {
    if (key.endsWith(_cycleDigest)) {
      _ofCycles[key] = _Digest(bytes);
    } else if (key.endsWith(_diagnosticsDigest)) {
      _diagnostics = _Digest(bytes);
    }
  }

  /// Asks [driver] for the diagnostics of the library file at [path] with
  /// [ask], and keeps the digest they were stored with, if it holds: the
  /// analyzer may answer from an entry that has none, leaving an old one.
  Future<T> diagnosticsOf<T>(
    String path,
    AnalysisDriver driver,
    Future<T> Function() ask,
  ) async {
    _diagnostics = null;
    final T result = await ask();
    final _Digest? digest = _diagnostics;
    if (digest != null && digest.holds(driver.libraryContext.elementFactory)) {
      _ofDiagnostics[path] = digest;
    } else {
      _ofDiagnostics.remove(path);
    }
    return result;
  }

  /// Keeps the manifest hashes of the source libraries, all of which
  /// [driver] has loaded.
  void keepHashes(AnalysisDriver driver) {
    final LinkedElementFactory factory = driver.libraryContext.elementFactory;
    for (final LibraryFileKind library in _librariesOf(driver)) {
      final Uri uri = library.file.uri;
      final Hash? hash = factory.libraryManifests[uri]?.hashForRequirements;
      if (hash != null) _hashes[uri] = hash;
      final LibraryCycle cycle = library.libraryCycle;
      _signatures[_digestKey(cycle)] = cycle.nonTransitiveApiSignature;
    }
  }

  /// The files whose diagnostics may not be those last asked for, now that
  /// the manifests of the bundle libraries [changed] and the contents of the
  /// source libraries [edited], and nothing else, have changed.
  ///
  /// Loads the cycles that used a changed library, which links those whose
  /// requirements do not hold, and goes on from the libraries whose own
  /// manifest changed by that.
  Future<Set<String>> reachedBy(
    AnalysisDriver driver, {
    Set<Uri> changed = const {},
    Set<LibraryFileKind> edited = const {},
  }) async {
    final others = <Uri>{...changed};
    final List<LibraryFileKind> libraries = _librariesOf(driver);
    // Dependencies first: a cycle is made after those it depends on.
    final List<LibraryCycle> cycles = <LibraryCycle>{
      for (final LibraryFileKind library in libraries) library.libraryCycle,
    }.toList()..sort((a, b) => a.id.compareTo(b.id));
    // An edit may give a file another cycle and a later one the first again,
    // whose digest would be an old one.
    final keys = <String>{for (final cycle in cycles) _digestKey(cycle)};
    _ofCycles.removeWhere((key, _) => !keys.contains(key));
    final own = <LibraryCycle>{
      for (final library in edited) library.libraryCycle,
      for (final cycle in cycles)
        if (_signatures[_digestKey(cycle)] != cycle.nonTransitiveApiSignature)
          cycle,
    };
    final loaded = <LibraryCycle>{};
    for (var more = true; more;) {
      more = false;
      for (final cycle in cycles) {
        if (loaded.contains(cycle)) continue;
        final _Digest? digest = _ofCycles[_digestKey(cycle)];
        if (digest != null && !own.contains(cycle) && !digest.uses(others)) {
          continue;
        }
        loaded.add(cycle);
        _signatures[_digestKey(cycle)] = cycle.nonTransitiveApiSignature;
        await driver.getUnitElement(cycle.libraries.first.file.path);
        final LinkedElementFactory factory =
            driver.libraryContext.elementFactory;
        for (final LibraryFileKind library in cycle.libraries) {
          final Uri uri = library.file.uri;
          final Hash? hash = factory.libraryManifests[uri]?.hashForRequirements;
          if (hash != null && hash == _hashes[uri]) continue;
          if (hash != null) _hashes[uri] = hash;
          others.add(uri);
          more = true;
        }
      }
    }
    lastLoaded = loaded.length;
    return {
      for (final library in libraries)
        if (own.contains(library.libraryCycle) ||
            others.contains(library.file.uri) ||
            (_ofDiagnostics[library.file.path]?.uses(others) ?? true))
          for (final file in library.files) file.path,
    };
  }

  static String _digestKey(LibraryCycle cycle) => '${cycle.linkedKey}.digest';

  static List<LibraryFileKind> _librariesOf(AnalysisDriver driver) => [
    for (final file in driver.fsState.knownFiles)
      if (file.kind case final LibraryFileKind library) library,
  ];
}

const String _cycleDigest = '.linked.digest';
const String _diagnosticsDigest = '.resolved2.digest';

/// A stored digest, read when first asked.
final class _Digest {
  _Digest(Uint8List this._bytes);

  Uint8List? _bytes;
  late final bool _opaque;
  late final List<Uri> _libraries;

  /// Whether what it was stored for used one of [libraries], or may have.
  bool uses(Set<Uri> libraries) {
    _read();
    return _opaque || _libraries.any(libraries.contains);
  }

  /// Whether the analyzer takes what it was stored for as it is.
  bool holds(LinkedElementFactory factory) =>
      _read()?.isSatisfied(factory) ?? false;

  /// The digest itself the first time only: after that, what [uses] needs.
  RequirementsManifestDigest? _read() {
    final Uint8List? bytes = _bytes;
    if (bytes == null) return null;
    _bytes = null;
    final reader = BinaryReader(bytes)..initFromTableTrailer();
    final digest = RequirementsManifestDigest.read(reader);
    _opaque = digest.hasOpaqueApiUses;
    _libraries = digest.libraryHashes.keys.toList(growable: false);
    return digest;
  }
}
