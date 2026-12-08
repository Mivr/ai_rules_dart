/// The module compiler's calls into the front end whose API differs by Dart
/// SDK line, for Dart 3.13 and later.
///
/// The module compiler imports this file as
/// `package:front_end_compat/front_end_compat.dart`. Its build maps that
/// package to the directory of the SDK line it compiles for
/// (`FRONT_END_COMPAT` in `//dart/private:module_compiler_versions.bzl`):
/// this one, or `../sdk_3_12` for Dart 3.12. Both directories declare the
/// same names with the same meaning.
library;

import 'package:_fe_analyzer_shared/src/parser/listener.dart' show Listener;
import 'package:_fe_analyzer_shared/src/scanner/token.dart' show Token;
import 'package:kernel/ast.dart';
import 'package:kernel/target/targets.dart';

/// The flags of a target that tracks widget creation locations when
/// [trackWidgetCreation] is set.
TargetFlags targetFlags({required bool trackWidgetCreation}) =>
    TargetFlags(trackCreationLocations: trackWidgetCreation);

/// Makes [target] modularly compatible with [other].
void adoptModularCompatibility(Target target, Target other) =>
    target.updateModularCompatibilityAs(other);

/// Whether a parameter of [function] declares a default value.
bool declaresDefaultValue(FunctionNode function) => [
  ...function.positionalParameters,
  ...function.namedParameters,
].any((FunctionParameter parameter) => parameter.initializer != null);

/// A listener told when an `import` directive ends.
mixin ImportEndListener on Listener {
  /// Called at the end of each `import` directive.
  void importEnded();

  @override
  void endImport(Token importKeyword, Token? semicolon) => importEnded();
}
