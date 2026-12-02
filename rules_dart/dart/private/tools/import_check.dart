// The strict-layering check: a target's sources may import only the packages
// its own `deps` provide (and its own package, and `dart:`).
//
// The action reads each source's `import` and `export` directives through the
// shared guard scanner and writes an empty stamp when every `package:` URI
// names an allowed package. It compiles nothing and changes no compile
// action's inputs or outputs; the stamp only exists so a validation action can
// fail the build. See `dart/private/dart_import_check.bzl`.
//
// Usage:
//   import_check --label <label> [--own-package <name>]...
//       [--direct-package <name>]... [--refused-library dart:<name>]...
//       [--src <file-or-dir>]... --output <stamp>
//
// A `--refused-library` is a `dart:` library no `import` or `export` may name,
// exactly; it comes from the `//dart:refused_dart_libraries` build setting.
//
// A `--src` that is a directory stands for every `.dart` file under it (a
// `dart_source_set` or an opaque library keeps its sources in a directory).
//
// Bazel passes the arguments as one `@<params>` file, one argument per line,
// so a target with thousands of sources fits any command-line limit.
//
// The tool reads the shared guard through `srcs`, so the relative import
// reaches it with no package edge: a dependency would make every `dart_library`
// depend on the tool that checks it, which is a cycle. The params-file
// expansion comes from the shared worker protocol the same way.

import 'dart:convert';
import 'dart:io';

// ignore: avoid_relative_lib_imports, reason: compiled in place through `srcs`.
import '../../guard/lib/directive_guard.dart';
import 'kernel_module_import_check.dart';
import 'lib/worker_protocol.dart' show expandParamFiles;

export 'kernel_module_import_check.dart';

const _tool = 'import_check';

final RegExp _refusableLibrary = RegExp(r'^dart:[a-z_]+$');

/// The line for one directive [ref] of [path], or null when it is fine. The
/// URI is judged as the front end reads it, for the refused set and for the
/// layering check alike; the line shows it as written.
String? _directiveLine(
  ImportCheckRequest request,
  Set<String> refused,
  String path,
  ScanRef ref,
) {
  final String? uri = normaliseDirectiveUri(ref.uri);
  if (uri == null) return undecodableLine(request.label, path, ref.uri);
  if (refused.contains(uri)) {
    return refusedLine(request.label, path, ref.kind, ref.uri);
  }
  final String? name = packageOfUri(uri);
  if (name == null || request.allowedPackages.contains(name)) return null;
  return violationLine(request.label, path, ref.uri, name);
}

/// The lines for `import` and `export` directives in [request] whose URI, as
/// the front end reads it (scheme lower-cased, escapes decoded once), is one
/// of [refused] or a package outside the allowed set, in path then source
/// order, each once. Undecodable URIs are refused. A source that does not scan
/// is reported as unparsable.
List<String> checkDirectives(ImportCheckRequest request, Set<String> refused) {
  final lines = <String>[];
  for (final MapEntry<String, String> source in _sortedSources(request)) {
    final List<ScanRef>? refs = _directiveRefs(source.value);
    if (refs == null) {
      lines.add(unparsableDirectiveDiagnostic(_tool, source.key));
      continue;
    }
    lines.addAll(
      refs
          .map((ref) => _directiveLine(request, refused, source.key, ref))
          .nonNulls
          .where((line) => !lines.contains(line))
          .toSet(),
    );
  }
  return lines;
}

Iterable<MapEntry<String, String>> _sortedSources(ImportCheckRequest request) =>
    request.sources.entries.toList()..sort((a, b) => a.key.compareTo(b.key));

/// The `import` and `export` directives of [text], or null if it does not scan.
List<ScanRef>? _directiveRefs(String text) {
  final ({List<ScanRef> refs, bool unparsable}) checked =
      scanAllDirectiveUrisChecked(text);
  if (checked.unparsable) return null;
  return [
    for (final ScanRef ref in checked.refs)
      if (ref.kind == 'import' || ref.kind == 'export') ref,
  ];
}

/// The Dart files [src] names: itself, or every `.dart` file under it.
List<String> expandSource(String src) {
  if (!Directory(src).existsSync()) return [src];
  final List<String> files =
      Directory(src)
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .map((f) => f.path)
          .where((p) => p.endsWith('.dart'))
          .toList()
        ..sort();
  return files;
}

/// The parsed command line.
typedef ImportCheckArgs = ({
  String label,
  String output,
  Set<String> packages,
  Set<String> refused,
  List<String> srcs,
});

/// Parses [argv]; throws a [FormatException] naming what is wrong.
ImportCheckArgs parseArgs(List<String> argv) {
  String? label;
  String? output;
  final Set<String> packages = {};
  final Set<String> refused = {};
  final List<String> srcs = [];
  for (var i = 0; i < argv.length; i++) {
    final String flag = argv[i];
    if (i + 1 >= argv.length) throw FormatException('$flag needs a value');
    final String value = argv[++i];
    switch (flag) {
      case '--label':
        label = value;
      case '--own-package' || '--direct-package':
        packages.add(value);
      case '--refused-library':
        if (!_refusableLibrary.hasMatch(value)) {
          throw FormatException(
            '--refused-library needs a value of the form dart:<name>, '
            'got "$value"',
          );
        }
        refused.add(value);
      case '--src':
        srcs.add(value);
      case '--output':
        output = value;
      default:
        throw FormatException('unknown flag $flag');
    }
  }
  if (label == null || output == null) {
    throw const FormatException('--label and --output are required');
  }
  return (
    label: label,
    output: output,
    packages: packages,
    refused: refused,
    srcs: srcs,
  );
}

ImportCheckRequest _request(ImportCheckArgs args) {
  final sources = <String, String>{};
  for (final String src in args.srcs) {
    for (final String file in expandSource(src)) {
      sources[file] = utf8.decode(
        File(file).readAsBytesSync(),
        allowMalformed: true,
      );
    }
  }
  return (label: args.label, allowedPackages: args.packages, sources: sources);
}

/// Runs the check over [argv], whose `@<params>` arguments are expanded.
int run(List<String> argv) {
  final ImportCheckArgs args;
  try {
    args = parseArgs(expandParamFiles(argv));
  } on FormatException catch (e) {
    stderr.writeln('$_tool: ${e.message}');
    return 64;
  } on FileSystemException catch (e) {
    stderr.writeln('$_tool: cannot read ${e.path}: ${e.message}');
    return 64;
  }
  final ImportCheckRequest request = _request(args);
  final List<String> lines = checkDirectives(request, args.refused);
  if (lines.isNotEmpty) {
    stderr.writeln(lines.join('\n'));
    return 1;
  }
  final out = File(args.output);
  out.parent.createSync(recursive: true);
  out.writeAsStringSync('');
  return 0;
}

void main(List<String> argv) {
  exitCode = run(argv);
}
