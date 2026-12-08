// Closed outlines: a module's outline directory carries the outlines of the
// modules it names, so a dependant declares its direct dependencies only.
//
// A dependant compiled against the whole outline closure of its dependencies
// declares every outline of it, which at ten thousand libraries is half the
// cost of a cold build (`ai-docs/performance/kernel-closure.md`). With
// `--write-closure` the compile instead writes, beside `outline.dill`:
//
//  * `closure/<id>/outline.dill` and `closure/<id>/index.json`: a copy of
//    each module the outline reaches, `<id>` being the SHA-256 of that
//    module's `outline.dill`;
//  * in `index.json`: `id` (the same digest of this outline), `refs` (the
//    import URI of each library, of another module, that this outline's
//    declarations name or re-export, never the ones it only imports) and
//    `closure` (the ids it carries).
//
// An external module (`--static-outline`) is carried by no outline: its index
// says `static`, every dependant declares it in full (`static_outlines` of
// `DartKernelInfo`), and an outline that names it records the name in `refs`
// and carries nothing, so a large module the whole graph names exists once.
//
// A module is reached when the outline names one of its libraries, and the
// modules that one reaches in turn. What the front end loads of a dependency
// outline is what the outline names, so a dependant that is given the
// outlines of its direct dependencies and what they carry reads exactly
// what it read from the whole closure, and Bazel declares less.
//
// This file holds what needs no front end: reading the carried modules at
// the start of a request, and finding the modules to carry at the end.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'lib/worker_protocol.dart' show sha256Of;

/// The directory a module's index names its carried modules by.
const closureDir = 'closure';

/// The dependency modules of one request: the directories it declares, then
/// the modules those carry that no declared directory is.
class InputModules {
  InputModules(this.dirs, this.carrier, this.ids);

  /// Every module directory the compile reads, declared ones first.
  final List<String> dirs;

  /// The declared directory each carried module is read from; a declared one
  /// is its own carrier.
  final Map<String, String> carrier;

  /// The SHA-256 of the `outline.dill` of each carried module (hex), which
  /// its directory is named by.
  final Map<String, String> ids;

  /// The modules read from [declared]: itself, and what it carries.
  List<String> carriedBy(String declared) => [
    for (final String dir in dirs)
      if (carrier[dir] == declared) dir,
  ];
}

/// The module directories [declared] and the modules they carry, each module
/// once: a carried module whose id a declared directory has, or an earlier
/// directory carries, is read from that one. Declared directories come first
/// in the order given, then carried ones in the order their carriers name
/// them, so the result does not depend on anything but the request.
InputModules expandInputModules(List<String> declared) {
  final dirs = List<String>.of(declared);
  final carrier = <String, String>{for (final dir in declared) dir: dir};
  final ids = <String, String>{};
  final seen = <String>{};
  final indexes = <String, Map<String, dynamic>?>{
    for (final String dir in declared) dir: readModuleIndex(dir),
  };
  final bool carries = indexes.values.any((index) => index?['closure'] != null);
  for (final dir in declared) {
    final Map<String, dynamic>? index = indexes[dir];
    if (index?['id'] case final String id) {
      seen.add(id);
    } else if (carries) {
      final Object? name = index?['outline'];
      if (name is! String) continue;
      // An outline that does not say what it is: what a carried copy of it
      // would be named.
      final Uint8List bytes = File('$dir/$name').readAsBytesSync();
      seen.add(
        sha256Of(bytes).map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      );
    }
  }
  for (final dir in declared) {
    final Object? names = indexes[dir]?['closure'];
    if (names == null) continue;
    for (final String id in (names as List).cast<String>()) {
      if (!seen.add(id)) continue;
      final nested = '$dir/$closureDir/$id';
      dirs.add(nested);
      carrier[nested] = dir;
      ids[nested] = id;
    }
  }
  return InputModules(dirs, carrier, ids);
}

/// The index of the module directory [dir], or null when it has none.
Map<String, dynamic>? readModuleIndex(String dir) {
  final file = File('$dir/index.json');
  if (!file.existsSync()) return null;
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

/// The libraries a module names, as its index records them, or null when it
/// records none (a module that was not written with `--write-closure`).
Set<String>? indexRefs(Map<String, dynamic>? index) {
  final Object? refs = index?['refs'];
  return refs == null ? null : (refs as List).cast<String>().toSet();
}

/// Whether [index] is a module no outline carries: a dependant declares it
/// itself (`--static-outline`).
bool isStaticIndex(Map<String, dynamic>? index) => index?['static'] == true;

/// The directories of the modules [named] reaches: the module that defines
/// each library in [named] (by [moduleOf]), and the modules those name in
/// turn (by [refsOf]).
///
/// Returns every directory of [all] when the reach cannot be known: a
/// reached module records no refs (null in [refsOf]), or a library [named]
/// or it names belongs to no module in [moduleOf] and is not one of
/// [ignored] (the module's own libraries and the platform's).
List<String> reachedModules({
  required Set<String> named,
  required Map<String, String> moduleOf,
  required Map<String, Set<String>?> refsOf,
  required List<String> all,
  required bool Function(String library) ignored,
}) {
  final reached = <String>{};
  final pending = <String>[];
  bool name(Iterable<String> libraries) {
    for (final library in libraries) {
      if (ignored(library)) continue;
      final String? dir = moduleOf[library];
      if (dir == null) return false;
      if (reached.add(dir)) pending.add(dir);
    }
    return true;
  }

  if (!name(named)) return List.of(all);
  while (pending.isNotEmpty) {
    final Set<String>? refs = refsOf[pending.removeLast()];
    if (refs == null || !name(refs)) return List.of(all);
  }
  return [
    for (final String dir in all)
      if (reached.contains(dir)) dir,
  ];
}
