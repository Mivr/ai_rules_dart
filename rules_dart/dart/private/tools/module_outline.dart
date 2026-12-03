// Turns a compiled library into its outline, on `package:kernel`'s own AST.
//
// An outline is what a dependant module compiles against: every declaration
// with its (inferred) types, annotations, default values and constants, and
// no executable code. What stays is what the front end reads from a
// dependency:
//
//  * a `const` field keeps its initializer (by now an evaluated constant);
//  * a class with a `const` constructor keeps the initializers of its final
//    instance fields and its `const` constructors' initializer lists, which
//    the dependant's constant evaluator runs;
//  * a `const` (redirecting) factory keeps its body;
//  * a class that can be mixed in stays whole. The VM target copies a mixin's
//    members into each application class when it compiles the application, so
//    a dependant needs the bodies. Such a class is a `mixin`, a `mixin class`,
//    and any class of a library below language version 3.0.
//
// Everything else loses its body or initializer. Nothing here knows the kernel
// binary format.

import 'package:kernel/ast.dart';

/// Whether [cls] can be mixed in by another library.
bool canBeMixedIn(Class cls) =>
    cls.isMixinDeclaration ||
    cls.isMixinClass ||
    cls.enclosingLibrary.languageVersion.major < 3;

/// Strips [library] in place, and returns what puts it back as it was.
///
/// A worker that keeps a module's compiled libraries for its next request
/// (see `module_compiler.dart`) writes the outline from them and then
/// restores them: the next compile reuses each library whose sources did not
/// change, bodies included.
void Function() stripToOutline(Library library) {
  final undo = <void Function()>[];
  final List<String>? problems = library.problemsAsJson;
  library.problemsAsJson = null;
  undo.add(() => library.problemsAsJson = problems);
  void dropInitializer(Field field) {
    final Expression? initializer = field.initializer;
    if (initializer == null) return;
    field.initializer = null;
    undo.add(() => field.initializer = initializer);
  }

  void stripProcedure(Procedure procedure) {
    if (procedure.isConst) return;
    final Statement? body = procedure.function.body;
    if (body == null) return;
    procedure.function.body = null;
    undo.add(() => procedure.function.body = body);
  }

  for (final Field field in library.fields) {
    if (!field.isConst) dropInitializer(field);
  }
  library.procedures.forEach(stripProcedure);
  for (final Class cls in library.classes) {
    if (canBeMixedIn(cls)) continue;
    final bool hasConstConstructor = cls.constructors.any((c) => c.isConst);
    for (final Field field in cls.fields) {
      final bool keep =
          field.isConst ||
          (hasConstConstructor && field.isFinal && !field.isStatic);
      if (!keep) dropInitializer(field);
    }
    for (final Constructor constructor in cls.constructors) {
      final FunctionNode function = constructor.function;
      final Statement? body = function.body;
      if (body != null) {
        function.body = null;
        undo.add(() => function.body = body);
      }
      if (!constructor.isConst && constructor.initializers.isNotEmpty) {
        final List<Initializer> initializers = List.of(
          constructor.initializers,
        );
        constructor.initializers.clear();
        undo.add(() => constructor.initializers.addAll(initializers));
      }
    }
    cls.procedures.forEach(stripProcedure);
  }
  for (final ExtensionTypeDeclaration declaration
      in library.extensionTypeDeclarations) {
    declaration.procedures.forEach(stripProcedure);
  }
  return () {
    for (final void Function() step in undo.reversed) {
      step();
    }
  };
}
