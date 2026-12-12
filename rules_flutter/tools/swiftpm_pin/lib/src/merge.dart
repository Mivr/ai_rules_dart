/// Merges what `dump-package` and `describe --type json` say about one package into the model's
/// shape, as docs/swiftpm-model.md, "What each tool supplies", tabulates: `dump-package` supplies
/// settings, conditions, dependencies, resources as written, public headers path, binary `url` and
/// `checksum`; `describe` supplies the source files, `c99name` and the module type.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:swiftpm_pin/src/util.dart';

/// A package dependency whose package is not known by name yet: `byName` entries of `dump-package`.
const String byNameMarker = '_by_name';

/// The record of one evaluated package: every target the model can express, and the products, with
/// dependencies on other packages named by their display name (`_package`), which [assemble] turns
/// into identities.
///
/// [dump] and [describe] are the decoded outputs; [packageDir] is the real directory they were run in
/// (headers are listed from it; its path never enters the record).
Map<String, Object?> packageRecord({
  required Map<String, Object?> dump,
  required Map<String, Object?>? describe,
  required String packageDir,
}) {
  final name = '${dump['name']}';
  final described = <String, Map<String, Object?>>{
    for (final Object? t in (describe?['targets'] as List?) ?? const [])
      if (t is Map<String, Object?>) '${t['name']}': t,
  };
  final rawTargets = <String, Map<String, Object?>>{
    for (final Object? t in dump['targets'] as List? ?? const [])
      if (t is Map<String, Object?>) '${t['name']}': t,
  };
  final targets = <String, Object?>{};
  final skipped = <String, String>{};
  for (final MapEntry<String, Map<String, Object?>> e in rawTargets.entries) {
    final Map<String, Object?> t = e.value;
    final Object? type = t['type'];
    if (type == 'binary') {
      targets[e.key] = {
        'kind': 'binary',
        'url': _need(t, 'url', name, e.key),
        'checksum': _need(t, 'checksum', name, e.key),
      };
    } else if (type == 'regular') {
      targets[e.key] = _target(
        name,
        e.key,
        t,
        described[e.key],
        rawTargets.keys.toSet(),
        packageDir,
      );
    } else {
      skipped[e.key] = '$type';
    }
  }
  final products = <String, Object?>{};
  for (final Object? product in dump['products'] as List? ?? const []) {
    if (product is Map<String, Object?>) {
      products['${product['name']}'] = [
        for (final Object? t in product['targets'] as List? ?? const []) '$t',
      ];
    }
  }
  return {
    'name': name,
    if (dump['defaultLocalization'] != null)
      'default_localization': '${dump['defaultLocalization']}',
    'targets': targets,
    'skipped': skipped,
    'products': products,
    'traits': [
      for (final Object? t in dump['traits'] as List? ?? const [])
        if (t is Map && t['name'] != 'default') '${t['name']}',
    ],
  };
}

Object _need(
  Map<String, Object?> t,
  String key,
  String package,
  String target,
) {
  final Object? value = t[key];
  if (value == null) {
    throw PinException(
      'package $package, target $target: `dump-package` has no `$key` for a binary target',
    );
  }
  return value;
}

Map<String, Object?> _target(
  String package,
  String name,
  Map<String, Object?> t,
  Map<String, Object?>? d,
  Set<String> own,
  String packageDir,
) {
  if (d == null) {
    throw PinException(
      'package $package, target $name: `describe` does not list it (`dump-package` does)',
    );
  }
  final String? kind = switch (d['module_type']) {
    'ClangTarget' => 'clang',
    'SwiftTarget' => 'swift',
    _ => null,
  };
  if (kind == null) {
    throw PinException(
      'package $package, target $name: module type ${d['module_type']} is not Clang or Swift',
    );
  }
  final String path = _relative(
    '${t['path'] ?? d['path']}',
    packageDir,
    package,
    name,
  );
  final entry = <String, Object?>{
    'kind': kind,
    'c99name': '${d['c99name']}',
    'path': path,
    'sources': [
      for (final Object? s in d['sources'] as List? ?? const [])
        _relative('$s', p.join(packageDir, path), package, name),
    ]..sort(),
    'settings': [
      for (final Object? s in t['settings'] as List? ?? const [])
        _setting(package, name, s),
    ],
    'deps': [
      for (final Object? dep in t['dependencies'] as List? ?? const [])
        _dependency(package, name, dep, own),
    ],
    // What `describe` resolved, not what the manifest declares: it lists the files SwiftPM finds by
    // itself (`.lproj` directories, a privacy manifest), expands a `process` directory to its files,
    // leaves out what `exclude` names, and gives each file its localization.
    'resources': [
      for (final Object? r in d['resources'] as List? ?? const [])
        _resource(package, name, r, p.join(packageDir, path)),
    ]..sort((a, b) => '${a['path']}'.compareTo('${b['path']}')),
  };
  if (kind == 'clang') {
    final headers = '${t['publicHeadersPath'] ?? 'include'}';
    entry['public_headers'] = headers;
    final String headerDir = p.join(packageDir, path, headers);
    entry['public_header_files'] = _headerFiles(headerDir);
    final String modulemap = p.join(headerDir, 'module.modulemap');
    if (File(modulemap).existsSync()) {
      entry['module_map'] = {
        'path': p.normalize(p.join(headers, 'module.modulemap')),
      };
    } else {
      final c99 = '${d['c99name']}';
      for (final String umbrella in [
        p.join(name, '$name.h'),
        '$name.h',
        p.join(c99, '$c99.h'),
        '$c99.h',
      ]) {
        if (File(p.join(headerDir, umbrella)).existsSync()) {
          entry['module_map'] = {
            'umbrella': p.normalize(p.join(headers, umbrella)),
          };
          break;
        }
      }
    }
  }
  return entry;
}

List<String> _headerFiles(String dir) {
  final directory = Directory(dir);
  if (!directory.existsSync()) return [];
  final files = <String>[
    for (final FileSystemEntity f in directory.listSync(
      recursive: true,
      followLinks: false,
    ))
      // A header that is a symlink to a file counts (`nanopb`'s `spm_headers/nanopb/pb.h`).
      if ((f is File || (f is Link && FileSystemEntity.isFileSync(f.path))) &&
          const {'.h', '.hh', '.hpp'}.contains(p.extension(f.path)))
        p.relative(f.path, from: dir),
  ];
  return files..sort();
}

/// [path] relative to [base] when `describe` wrote it absolute; a refusal when it is not under it.
String _relative(String path, String base, String package, String target) {
  if (!p.isAbsolute(path)) return path;
  if (p.isWithin(base, path)) return p.relative(path, from: base);
  if (p.equals(base, path)) return '.';
  throw PinException(
    'package $package, target $target: `describe` reports $path, which is outside the package; '
    'the model keeps no absolute path',
  );
}

Map<String, Object?> _condition(
  String package,
  String target,
  Object? condition,
) {
  if (condition == null) return const {};
  if (condition is! Map) {
    throw PinException(
      'package $package, target $target: unreadable condition $condition',
    );
  }
  for (final Object? key in condition.keys) {
    if (key != 'platformNames' && key != 'traits' && key != 'config') {
      throw PinException(
        'package $package, target $target: condition key `$key` is not one the model can express',
      );
    }
  }
  if (condition['config'] != null) {
    throw PinException(
      'package $package, target $target: a build-configuration condition '
      '(`.when(configuration: ...)`) cannot be expressed by schema 1; the model would be silently '
      'wrong. Leave the package out of the app or file an issue',
    );
  }
  final Object? platforms = condition['platformNames'];
  final Object? traits = condition['traits'];
  final when = <String, Object?>{
    if (platforms is List && platforms.isNotEmpty)
      'platforms': [for (final Object? x in platforms) '$x']..sort(),
    if (traits is List && traits.isNotEmpty)
      'traits': [for (final Object? x in traits) '$x']..sort(),
  };
  return when.isEmpty ? const {} : {'when': when};
}

Map<String, Object?> _setting(String package, String target, Object? raw) {
  if (raw is! Map || raw['kind'] is! Map || (raw['kind'] as Map).length != 1) {
    throw PinException(
      'package $package, target $target: unreadable setting $raw',
    );
  }
  final Map<Object?, Object?> kinds = raw['kind'] as Map;
  final kind = '${kinds.keys.single}';
  final Object? body = kinds.values.single;
  final Object? value = body is Map ? body['_0'] : body;
  final out = <String, Object?>{'tool': '${raw['tool']}'};
  switch (kind) {
    case 'define':
      final text = '$value';
      final int eq = text.indexOf('=');
      out['kind'] = 'define';
      out['name'] = eq < 0 ? text : text.substring(0, eq);
      if (eq >= 0 && eq < text.length - 1) {
        out['value'] = text.substring(eq + 1);
      }
    case 'headerSearchPath':
      out
        ..['kind'] = 'header_search_path'
        ..['path'] = '$value';
    case 'unsafeFlags':
      out
        ..['kind'] = 'unsafe_flags'
        ..['flags'] = [for (final Object? f in value! as List) '$f'];
    case 'linkedFramework':
      out
        ..['kind'] = 'linked_framework'
        ..['name'] = '$value';
    case 'linkedLibrary':
      out
        ..['kind'] = 'linked_library'
        ..['name'] = '$value';
    case 'enableUpcomingFeature':
      out
        ..['kind'] = 'enable_upcoming_feature'
        ..['name'] = '$value';
    case 'swiftLanguageMode':
      out
        ..['kind'] = 'swift_language_mode'
        ..['name'] = '$value';
    default:
      throw PinException(
        'package $package, target $target: setting kind `$kind` is not one schema 1 has',
      );
  }
  out.addAll(_condition(package, target, raw['condition']));
  return out;
}

Map<String, Object?> _dependency(
  String package,
  String target,
  Object? raw,
  Set<String> own,
) {
  if (raw is! Map || raw.length != 1) {
    throw PinException(
      'package $package, target $target: unreadable dependency $raw',
    );
  }
  final kind = '${raw.keys.single}';
  final body = raw.values.single as List<Object?>;
  final Map<String, Object?> entry;
  final Object? condition;
  switch (kind) {
    case 'target':
      entry = {'target': '${body[0]}'};
      condition = body[1];
    case 'byName':
      final n = '${body[0]}';
      entry = own.contains(n)
          ? {'target': n}
          : {'product': n, byNameMarker: true};
      condition = body[1];
    case 'product':
      entry = {'product': '${body[0]}', '_package': '${body[1]}'};
      condition = body.length > 3 ? body[3] : null;
    default:
      throw PinException(
        'package $package, target $target: dependency kind `$kind` is unknown',
      );
  }
  return {...entry, ..._condition(package, target, condition)};
}

Map<String, Object?> _resource(
  String package,
  String target,
  Object? raw,
  String targetDir,
) {
  if (raw is! Map || raw['rule'] is! Map || (raw['rule'] as Map).length != 1) {
    throw PinException(
      'package $package, target $target: unreadable resource $raw',
    );
  }
  final rule = raw['rule'] as Map<Object?, Object?>;
  final String kind = switch ('${rule.keys.single}') {
    'embedInCode' || 'embed_in_code' => 'embed_in_code',
    final String other => other,
  };
  final Object? body = rule.values.single;
  final Object? localization = body is Map ? body['localization'] : null;
  return {
    'path': _relative('${raw['path']}', targetDir, package, target),
    'rule': kind,
    if (kind == 'process' && localization != null)
      'localization': '$localization',
  };
}

/// A package of the model under construction.
class Evaluated {
  /// A package of [identity] whose [record] came from [packageRecord].
  Evaluated({
    required this.identity,
    required this.url,
    required this.version,
    required this.revision,
    required this.archive,
    required this.archiveSha256,
    required this.traits,
    required this.manifest,
    required this.record,
  });

  /// The SwiftPM identity (lower case).
  final String identity;

  /// The package's URL.
  final String url;

  /// The resolved version.
  final String version;

  /// The git revision of `Package.resolved`.
  final String revision;

  /// The archive Bazel fetches.
  final String archive;

  /// Its sha256.
  final String archiveSha256;

  /// The resolved traits (`show-dependencies`), without `default`.
  final List<String> traits;

  /// The `Package@swift-*.swift` SwiftPM chose, or `null` for `Package.swift`.
  final String? manifest;

  /// What [packageRecord] returned.
  final Map<String, Object?> record;

  /// Every target the model can express, by name.
  Map<String, Object?> get targets =>
      record['targets']! as Map<String, Object?>;

  /// The products, to their target names.
  Map<String, Object?> get products =>
      record['products']! as Map<String, Object?>;

  /// The name the manifest gives the package (`name:`), which dependencies use.
  String get displayName => '${record['name']}';
}

/// What [assemble] returns: the model's `packages` and `plugins`.
typedef Assembled = ({
  Map<String, Object?> packages,
  Map<String, Object?> plugins,
});

/// The model's `packages` and the plugins' product lists: the targets reachable from [wanted]
/// (plugin name to `{package display name, product}`), with their packages.
///
/// Throws a [PinException] naming the plugin, product or target when a name cannot be resolved or a
/// reached target is of a kind the model cannot hold.
Assembled assemble(
  List<Evaluated> evaluated,
  Map<String, List<({String package, String product})>> wanted,
) {
  final Map<String, Evaluated> byIdentity = {
    for (final Evaluated e in evaluated) e.identity: e,
  };
  final byDisplay = <String, Evaluated>{};
  for (final e in evaluated) {
    byDisplay[e.displayName] = e;
    byDisplay[e.displayName.toLowerCase()] = e;
    byDisplay[e.identity] = e;
  }
  Evaluated find(String display, String context) {
    final Evaluated? e = byDisplay[display] ?? byDisplay[display.toLowerCase()];
    if (e == null) {
      throw PinException(
        '$context names package `$display`, which `show-dependencies` does not list',
      );
    }
    return e;
  }

  final closure = <String, Set<String>>{};
  final neededProducts = <String, Set<String>>{};
  final work = <(Evaluated, String, String)>[];
  void addProduct(Evaluated e, String product, String context) {
    final Object? members = e.products[product];
    if (members == null) {
      throw PinException(
        '$context needs product `$product`, which package ${e.identity} does not have',
      );
    }
    if (neededProducts.putIfAbsent(e.identity, () => {}).add(product)) {
      for (final Object? t in members as List) {
        work.add((e, '$t', '$context -> ${e.identity}:$product'));
      }
    }
  }

  final plugins = <String, Object?>{};
  for (final MapEntry<String, List<({String package, String product})>> w
      in wanted.entries) {
    final refs = <Map<String, Object?>>[];
    for (final ({String package, String product}) ref in w.value) {
      final Evaluated e;
      if (ref.package.isEmpty) {
        // `.product`-less `byName` dependency of the plugin: the package that offers the product.
        final List<Evaluated> owners = [
          for (final Evaluated o in evaluated)
            if (o.products.containsKey(ref.product)) o,
        ];
        if (owners.length != 1) {
          throw PinException(
            'plugin ${w.key} depends on `${ref.product}` by name, which '
            '${owners.isEmpty ? 'no' : 'more than one'} package offers',
          );
        }
        e = owners.single;
      } else {
        e = find(ref.package, 'plugin ${w.key}');
      }
      addProduct(e, ref.product, 'plugin ${w.key}');
      refs.add({'package': e.identity, 'name': ref.product});
    }
    refs.sort(
      (a, b) => '${a['package']}/${a['name']}'.compareTo(
        '${b['package']}/${b['name']}',
      ),
    );
    plugins[w.key] = {'products': refs};
  }
  while (work.isNotEmpty) {
    final (Evaluated e, String target, String context) = work.removeLast();
    if (!closure.putIfAbsent(e.identity, () => {}).add(target)) continue;
    final Object? t = e.targets[target];
    if (t == null) {
      final Object? kind = (e.record['skipped']! as Map)[target];
      throw PinException(
        '$context reaches target `$target` of ${e.identity}, '
        '${kind == null ? 'which the package does not have' : 'a `$kind` target, which schema 1 cannot hold'}',
      );
    }
    for (final Object? dep
        in (t as Map<String, Object?>)['deps'] as List? ?? const []) {
      final dm = dep! as Map<String, Object?>;
      if (dm.containsKey('target')) {
        work.add((e, '${dm['target']}', context));
      } else if (dm[byNameMarker] == true) {
        final List<Evaluated> owners = [
          for (final Evaluated o in evaluated)
            if (o.identity != e.identity &&
                o.products.containsKey(dm['product']))
              o,
        ];
        if (owners.length != 1) {
          throw PinException(
            '$context: target $target of ${e.identity} depends on `${dm['product']}` by name, which '
            '${owners.isEmpty ? 'no' : 'more than one'} package offers',
          );
        }
        addProduct(owners.single, '${dm['product']}', '$context -> $target');
      } else {
        addProduct(
          find('${dm['_package']}', '$context -> $target'),
          '${dm['product']}',
          '$context -> $target',
        );
      }
    }
  }

  final packages = <String, Object?>{};
  for (final String identity in closure.keys) {
    final Evaluated e = byIdentity[identity]!;
    final targets = <String, Object?>{};
    for (final String name in closure[identity]!) {
      final t = Map<String, Object?>.of(
        e.targets[name]! as Map<String, Object?>,
      );
      if (t['deps'] is List) {
        t['deps'] = [
          for (final Object? dep in t['deps']! as List)
            _finishDep(dep! as Map<String, Object?>, find, evaluated, identity),
        ];
      }
      targets[name] = t;
    }
    packages[identity] = {
      'name': e.displayName,
      if (e.record['default_localization'] != null)
        'default_localization': e.record['default_localization'],
      'source': {
        'url': e.url,
        'version': e.version,
        'revision': e.revision,
        'archive': e.archive,
        'sha256': e.archiveSha256,
      },
      'traits': e.traits,
      'targets': targets,
      'products': {
        for (final String product in neededProducts[identity] ?? <String>{})
          product: e.products[product],
      },
    };
  }
  return (packages: packages, plugins: plugins);
}

Map<String, Object?> _finishDep(
  Map<String, Object?> dep,
  Evaluated Function(String, String) find,
  List<Evaluated> evaluated,
  String owner,
) {
  if (dep.containsKey('target')) return dep;
  final out = Map<String, Object?>.of(dep);
  if (out.remove(byNameMarker) == true) {
    out['package'] = evaluated
        .firstWhere(
          (e) => e.identity != owner && e.products.containsKey(dep['product']),
        )
        .identity;
  } else {
    out['package'] = find(
      '${out.remove('_package')}',
      'package $owner',
    ).identity;
  }
  return out;
}
