/// The module compiler's calls into the front end whose API differs by Dart
/// SDK line, for Dart 3.12: the same names as `../current`, with 3.12's
/// front end under them.
///
/// - `TargetFlags` names the widget creation flag `trackWidgetCreation`.
/// - `Target` has no modular compatibility to update. In 3.13 the method is
///   a no-op that neither the VM nor the Flutter target overrides, so doing
///   nothing here is the same.
/// - A function's parameters are `VariableDeclaration`s, not
///   `FunctionParameter`s.
/// - `Listener.endImport` takes the `augment` token between the keyword and
///   the semicolon.
library;

import 'package:_fe_analyzer_shared/src/parser/listener.dart' show Listener;
import 'package:_fe_analyzer_shared/src/scanner/token.dart' show Token;
import 'package:kernel/ast.dart';
import 'package:kernel/target/targets.dart';

/// The flags of a target that tracks widget creation locations when
/// [trackWidgetCreation] is set.
TargetFlags targetFlags({required bool trackWidgetCreation}) =>
    TargetFlags(trackWidgetCreation: trackWidgetCreation);

/// Makes [target] modularly compatible with [other]: Dart 3.12 keeps no such
/// state, so there is nothing to do.
void adoptModularCompatibility(Target target, Target other) {}

/// Whether a parameter of [function] declares a default value.
bool declaresDefaultValue(FunctionNode function) => [
  ...function.positionalParameters,
  ...function.namedParameters,
].any((VariableDeclaration parameter) => parameter.initializer != null);

/// A listener told when an `import` directive ends.
mixin ImportEndListener on Listener {
  /// Called at the end of each `import` directive.
  void importEnded();

  @override
  void endImport(Token importKeyword, Token? augmentToken, Token? semicolon) =>
      importEnded();
}
