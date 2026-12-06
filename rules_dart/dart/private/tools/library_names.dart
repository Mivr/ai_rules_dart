// What a dependant learns of a dependency module's libraries by name, and
// which names a library's own code looks up. See `module_compiler.dart`:
// a module writes its exported names in shards, by a hash of the name, and a
// dependant's unused-inputs list names each shard none of its lookups falls
// in, so a top-level declaration added to a library it reaches only through
// a barrel reruns it only when one of its lookups could now find it.

import 'dart:convert';
import 'dart:typed_data';

import 'package:_fe_analyzer_shared/src/scanner/scanner.dart' show scan;
import 'package:_fe_analyzer_shared/src/scanner/token.dart'
    show Token, TokenType;
import 'package:kernel/ast.dart';
import 'package:kernel/src/printer.dart' show AstTextStrategy;
import 'package:kernel/text/ast_to_text.dart' show NameSystem, Printer;

/// The shard of [name] among [shards]: FNV-1a of its UTF-8 bytes. The module
/// that writes a shard and each dependant that reads one agree on it.
int nameShard(String name, int shards) {
  var hash = 0x811c9dc5;
  for (final int byte in utf8.encode(name)) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash % shards;
}

/// One name a library exports: the name (a setter's without its `=`), what
/// it names, and the URI of the library that declares it.
typedef ExportedName = ({String name, String kind, Uri declaring});

/// Every name [library] exports: its own public top-level declarations and
/// each declaration it re-exports.
Iterable<ExportedName> exportedNames(Library library) sync* {
  for (final Class node in library.classes) {
    if (_public(node.name)) yield _entry(node.name, _classKind(node), library);
  }
  for (final Typedef node in library.typedefs) {
    if (_public(node.name)) yield _entry(node.name, 'typedef', library);
  }
  for (final Extension node in library.extensions) {
    if (!node.isUnnamedExtension && _public(node.name)) {
      yield _entry(node.name, 'extension', library);
    }
  }
  for (final ExtensionTypeDeclaration node
      in library.extensionTypeDeclarations) {
    if (_public(node.name)) yield _entry(node.name, 'extension type', library);
  }
  for (final Procedure node in library.procedures) {
    if (node.isExtensionMember || node.isExtensionTypeMember) continue;
    if (_public(node.name.text)) {
      yield _entry(node.name.text, _procedureKind(node), library);
    }
  }
  for (final Field node in library.fields) {
    if (_public(node.name.text)) {
      yield _entry(node.name.text, _fieldKind(node), library);
    }
  }
  for (final Reference reference in library.additionalExports) {
    final TreeNode? node = reference.node;
    final ExportedName? entry = switch (node) {
      Class() => _entry(node.name, _classKind(node), node.enclosingLibrary),
      Typedef() => _entry(node.name, 'typedef', node.enclosingLibrary),
      Extension() => _entry(node.name, 'extension', node.enclosingLibrary),
      ExtensionTypeDeclaration() => _entry(
        node.name,
        'extension type',
        node.enclosingLibrary,
      ),
      Procedure() => _entry(
        node.name.text,
        _procedureKind(node),
        node.enclosingLibrary,
      ),
      Field() => _entry(
        node.name.text,
        _fieldKind(node),
        node.enclosingLibrary,
      ),
      _ => null,
    };
    if (entry == null) {
      throw StateError('unbound export $reference of ${library.importUri}');
    }
    yield entry;
  }
}

/// The names declared at the top level of [library], private ones and
/// those of extension members aside: what it makes visible by name.
Iterable<String> declaredNames(Library library) sync* {
  for (final ExportedName entry in exportedNames(library)) {
    if (entry.declaring == library.importUri) yield entry.name;
  }
}

/// Each extension [library] exports, with a text that changes when what
/// it applies to or what it declares does: its type parameters, its `on`
/// type, and the name, kind and type of each member.
Iterable<String> exportedExtensions(Library library) sync* {
  final extensions = <Extension>[
    for (final Extension node in library.extensions)
      if (!node.isUnnamedExtension && _public(node.name)) node,
    for (final Reference reference in library.additionalExports)
      if (reference.node case final Extension node) node,
  ];
  for (final Extension node in extensions) {
    yield [
      node.name,
      '${node.enclosingLibrary.importUri}',
      for (final TypeParameter parameter in node.typeParameters)
        '<${parameter.name} extends ${parameter.bound.toText(_text)}>',
      'on ${node.onType.toText(_text)}',
      for (final ExtensionMemberDescriptor member in node.memberDescriptors)
        '${member.isStatic ? 'static ' : ''}${member.kind.name} '
            '${member.name.text}: ${_memberType(member)}',
    ].join(' ');
  }
}

/// The names [files], the sources of one library, look up in the library's
/// scope: every identifier that is not a member access, except the names
/// the library declares at its top level (they shadow every import, getter
/// and setter alike), and every identifier after an import prefix, which
/// [prefixes] names. Null when a file has no source.
///
/// The names are a superset: an identifier that names a local variable or a
/// parameter counts too, so a dependant may rerun when it need not, never
/// the other way round.
Set<String>? lookedUpNames(
  Library library,
  List<Uri> files,
  Uint8List? Function(Uri file) sourceOf,
) {
  final Set<String> own = declaredNames(library).toSet();
  final Set<String> prefixes = {
    for (final LibraryDependency dependency in library.dependencies)
      if (dependency.name case final String prefix) prefix,
  };
  final names = <String>{};
  for (final Uri file in files) {
    final Uint8List? source = sourceOf(file);
    if (source == null) return null;
    Token? before2;
    Token? before;
    for (Token token = scan(source).tokens; !token.isEof; token = token.next!) {
      if (token.isIdentifier) {
        final String name = token.lexeme;
        if (before == null || !_memberAccess.contains(before.type)) {
          if (!own.contains(name)) names.add(name);
        } else if (before2 != null &&
            before2.isIdentifier &&
            prefixes.contains(before2.lexeme)) {
          names.add(name);
        }
      }
      before2 = before;
      before = token;
    }
  }
  return names;
}

/// The text of each top-level declaration of [library], by a key made of
/// what it is and its name: `--dep-edit-seed` compares two
/// outlines of one library by it, declaration by declaration.
Map<String, String> declarationTexts(Library library) => {
  for (final Class node in library.classes) 'class ${node.name}': _print(node),
  for (final Typedef node in library.typedefs)
    'typedef ${node.name}': _print(node),
  for (final Extension node in library.extensions)
    'extension ${node.name}': _print(node),
  for (final ExtensionTypeDeclaration node in library.extensionTypeDeclarations)
    'extension type ${node.name}': _print(node),
  for (final Procedure node in library.procedures)
    '${node.kind.name} ${node.name.text}': _print(node),
  for (final Field node in library.fields)
    'field ${node.name.text}': _print(node),
};

String _print(Node node) {
  final buffer = StringBuffer();
  Printer(buffer, syntheticNames: NameSystem()).writeNode(node);
  // The printer names a constant by its place in the component's table, so
  // its value is written out too.
  node.accept(_ConstantValues(buffer));
  return '$buffer';
}

class _ConstantValues extends RecursiveVisitor {
  _ConstantValues(this._out);

  final StringSink _out;

  @override
  void visitConstantExpression(ConstantExpression node) {
    _out.write('\n${node.constant.toText(_text)}');
  }
}

/// The key [declarationTexts] gives the declaration [node] belongs to, or
/// null when it is none of those.
String? declarationKey(TreeNode? node) {
  for (TreeNode? at = node; at != null; at = at.parent) {
    switch (at) {
      case Class():
        return 'class ${at.name}';
      case Typedef():
        return 'typedef ${at.name}';
      case Extension():
        return 'extension ${at.name}';
      case ExtensionTypeDeclaration():
        return 'extension type ${at.name}';
      case Procedure() when at.parent is Library:
        return '${at.kind.name} ${at.name.text}';
      case Field() when at.parent is Library:
        return 'field ${at.name.text}';
      case Library():
        return null;
    }
  }
  return null;
}

/// Every identifier in [files], the sources of one library: the names its
/// code may look up, a member's name too. Null when a file has no source.
Set<String>? identifiersOf(
  List<Uri> files,
  Uint8List? Function(Uri file) sourceOf,
) {
  final names = <String>{};
  for (final Uri file in files) {
    final Uint8List? source = sourceOf(file);
    if (source == null) return null;
    for (Token token = scan(source).tokens; !token.isEof; token = token.next!) {
      if (token.isIdentifier) names.add(token.lexeme);
    }
  }
  return names;
}

/// The tokens after which an identifier is a member's name, not a lookup in
/// scope (`...`, a spread, is not one of them).
const Set<TokenType> _memberAccess = {
  TokenType.PERIOD,
  TokenType.QUESTION_PERIOD,
  TokenType.PERIOD_PERIOD,
  TokenType.QUESTION_PERIOD_PERIOD,
};

const AstTextStrategy _text = AstTextStrategy(
  includeLibraryNamesInTypes: true,
  includeLibraryNamesInMembers: true,
);

String _memberType(
  ExtensionMemberDescriptor member,
) => switch (member.memberReference?.node) {
  final Procedure node =>
    '${node.kind.name} '
        '${node.function.computeFunctionType(Nullability.nonNullable).toText(_text)}',
  final Field node => '${_fieldKind(node)} ${node.type.toText(_text)}',
  _ => '?',
};

bool _public(String name) =>
    !name.startsWith('_') && !name.contains('#') && !name.contains('|');

ExportedName _entry(String name, String kind, Library declaring) =>
    (name: name, kind: kind, declaring: declaring.importUri);

String _classKind(Class node) => node.isEnum
    ? 'enum'
    : node.isMixinDeclaration
    ? 'mixin'
    : 'class';

String _procedureKind(Procedure node) => switch (node.kind) {
  ProcedureKind.Getter => 'getter',
  ProcedureKind.Setter => 'setter',
  _ => 'function',
};

String _fieldKind(Field node) => node.isConst
    ? 'const'
    : node.isFinal
    ? (node.isLate ? 'late final' : 'final')
    : 'var';

/// What an importer sees of one class, mixin, enum or extension type: its
/// [header] (flags, type parameters with their bounds, the supertypes, an
/// extension type's representation) and each member's printed text by a key
/// of its kind and name.
typedef ClassInterface = ({String header, Map<String, String> members});

/// The [ClassInterface] of each class-like declaration of [library], by the
/// key [declarationTexts] gives it.
Map<String, ClassInterface> interfacesOf(Library library) => {
  for (final Class node in library.classes)
    'class ${node.name}': (
      header: [
        'abstract=${node.isAbstract} enum=${node.isEnum}',
        'mixin=${node.isMixinDeclaration} sealed=${node.isSealed}',
        'base=${node.isBase} interface=${node.isInterface}',
        'final=${node.isFinal} mixinClass=${node.isMixinClass}',
        _typeParameters(node.typeParameters),
        'extends ${node.supertype?.asInterfaceType.toText(_text)}',
        'with ${node.mixedInType?.asInterfaceType.toText(_text)}',
        for (final Supertype type in node.implementedTypes)
          'implements ${type.asInterfaceType.toText(_text)}',
      ].join('\n'),
      members: {
        for (final Field member in node.fields)
          'field ${member.name.text}': _print(member),
        for (final Procedure member in node.procedures)
          '${member.kind.name} ${member.name.text}': _print(member),
        for (final Constructor member in node.constructors)
          'constructor ${member.name.text}': _print(member),
      },
    ),
  for (final ExtensionTypeDeclaration node in library.extensionTypeDeclarations)
    'extension type ${node.name}': (
      header: [
        _typeParameters(node.typeParameters),
        'representation ${node.representationName} '
            '${node.declaredRepresentationType.toText(_text)}',
        for (final DartType type in node.implements)
          'implements ${type.toText(_text)}',
      ].join('\n'),
      members: {
        for (final ExtensionTypeMemberDescriptor member
            in node.memberDescriptors)
          '${member.kind.name} ${member.name.text}':
              '${member.isStatic}\n${_memberText(member.memberReference)}',
      },
    ),
};

String _memberText(Reference? reference) => switch (reference?.node) {
  final Member member => _print(member),
  _ => '',
};

String _typeParameters(List<TypeParameter> parameters) => [
  for (final TypeParameter parameter in parameters)
    '${parameter.name} extends ${parameter.bound.toText(_text)} = '
        '${parameter.defaultType.toText(_text)} ${parameter.variance}',
].join(', ');

/// What a class-like declaration derives from: the keys of its supertypes
/// (as [declarationKey] writes them, with the library's URI before a `|`),
/// and whether it is `sealed`.
typedef ClassSupers = ({bool sealed, List<String> supers});

/// The [ClassSupers] of each class-like declaration of [library], by key.
Map<String, ClassSupers> supertypesOf(Library library) => {
  for (final Class node in library.classes)
    'class ${node.name}': (
      sealed: node.isSealed,
      supers: [
        for (final Reference? reference in [
          node.supertype?.className,
          node.mixedInType?.className,
          for (final Supertype type in node.implementedTypes) type.className,
        ])
          if (_nameOf(reference, 'class') case final String key) key,
      ],
    ),
  for (final ExtensionTypeDeclaration node in library.extensionTypeDeclarations)
    'extension type ${node.name}': (
      sealed: false,
      supers: [
        for (final DartType type in node.implements)
          if (switch (type) {
                InterfaceType() => _nameOf(type.classReference, 'class'),
                ExtensionType() => _nameOf(
                  type.extensionTypeDeclarationReference,
                  'extension type',
                ),
                _ => null,
              }
              case final String key)
            key,
      ],
    ),
};

/// The key of the declaration [reference] names, from its canonical name:
/// the reference may belong to a library that is not loaded.
String? _nameOf(Reference? reference, String kind) {
  final CanonicalName? name = reference?.canonicalName;
  final CanonicalName? library = name?.parent;
  if (name == null || library == null) return null;
  return '${library.name}|$kind ${name.name}';
}

/// Whether a member named [name] is used without its name in the source of
/// the code that uses it: an operator, `call`, what a `for` loop or a string
/// interpolation asks of an object.
bool isImplicitMember(String name) =>
    !RegExp(r'^[A-Za-z_$]').hasMatch(name) ||
    const {
      'call',
      'noSuchMethod',
      'iterator',
      'current',
      'moveNext',
      'toString',
      'hashCode',
      'runtimeType',
    }.contains(name);

/// How the class-like declarations of the dependency libraries that changed
/// differ between the old and the new outlines, and who is affected by it:
/// see `dep-edit-seed.md`, "Every way a dependency outline change reaches an
/// importer's kernel".
class InterfaceChanges {
  /// Keys (`<library URI>|class N`) of a declaration with a member that was
  /// added, removed or changed.
  final Set<String> _members = {};

  /// Keys of a declaration whose header changed.
  final Set<String> _headers = {};

  /// Keys of a declaration that was added or removed.
  final Set<String> _shape = {};

  /// The names of the members that were added, removed or changed.
  final Set<String> memberNames = {};

  /// Whether a member that code uses without its name changed.
  bool implicitChanged = false;

  /// Every declaration that changed, or has a supertype that did.
  final Set<String> reached = {};

  /// Every declaration whose header changed, or has a supertype whose did.
  final Set<String> headersReached = {};

  /// Whether any declaration of the libraries compared changed.
  bool get any =>
      _members.isNotEmpty || _headers.isNotEmpty || _shape.isNotEmpty;

  /// Compares the declarations of the library [uri] before and after.
  void compare(Uri uri, Library? before, Library? after) {
    final Map<String, ClassInterface> was = before == null
        ? {}
        : interfacesOf(before);
    final Map<String, ClassInterface> now = after == null
        ? {}
        : interfacesOf(after);
    for (final String key in {...was.keys, ...now.keys}) {
      final ClassInterface? a = was[key];
      final ClassInterface? b = now[key];
      if (a == null || b == null) {
        _shape.add('$uri|$key');
        for (final String member in (a ?? b)!.members.keys) {
          memberNames.add(member.substring(member.indexOf(' ') + 1));
        }
        continue;
      }
      if (a.header != b.header) _headers.add('$uri|$key');
      for (final String member in {...a.members.keys, ...b.members.keys}) {
        if (a.members[member] == b.members[member]) continue;
        _members.add('$uri|$key');
        final String name = member.substring(member.indexOf(' ') + 1);
        memberNames.add(name);
        if (isImplicitMember(name)) implicitChanged = true;
      }
    }
  }

  /// Fills [reached] and [headersReached] from the supertypes of every
  /// class-like declaration of [libraries] (the old and the new outlines of
  /// all the dependencies, not only the changed ones).
  void follow(Iterable<Library> libraries) {
    final supers = <String, ClassSupers>{};
    final subtypes = <String, List<String>>{};
    for (final Library library in libraries) {
      supertypesOf(library).forEach((String key, ClassSupers value) {
        final String at = '${library.importUri}|$key';
        supers[at] = value;
        for (final String parent in value.supers) {
          (subtypes[parent] ??= []).add(at);
        }
      });
    }
    // A class added or removed below a sealed one changes what a `switch`
    // over the sealed class must cover.
    for (final String key in _shape) {
      final List<String> queue = [key];
      final seen = <String>{};
      while (queue.isNotEmpty) {
        final String at = queue.removeLast();
        if (!seen.add(at)) continue;
        final ClassSupers? entry = supers[at];
        if (entry == null) continue;
        if (entry.sealed && at != key) _headers.add(at);
        queue.addAll(entry.supers);
      }
    }
    _spread({..._headers}, subtypes, headersReached);
    _spread({..._members, ..._headers, ..._shape}, subtypes, reached);
    reached.addAll(headersReached);
  }

  static void _spread(
    Set<String> from,
    Map<String, List<String>> subtypes,
    Set<String> into,
  ) {
    final List<String> queue = [...from];
    while (queue.isNotEmpty) {
      final String at = queue.removeLast();
      if (!into.add(at)) continue;
      queue.addAll(subtypes[at] ?? const []);
    }
  }

  /// The URIs of the libraries that declare what [reached] holds.
  Set<Uri> get libraries => {
    for (final String key in reached)
      Uri.parse(key.substring(0, key.indexOf('|'))),
  };
}

/// Where [library]'s classes and their members are in its source: what a
/// library that copies a class's members (a mixin it applies) carries in its
/// own kernel, whatever else the outline says.
String offsetsOf(Library library) => [
  for (final Class node in library.classes)
    [
      node.name,
      node.fileOffset,
      for (final Field member in node.fields) member.fileOffset,
      for (final Procedure member in node.procedures) member.fileOffset,
      for (final Constructor member in node.constructors) member.fileOffset,
    ].join(' '),
].join('\n');
