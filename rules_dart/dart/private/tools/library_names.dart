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
/// what it is and its name: a measurement (`--dep-edit-probe`) compares two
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
