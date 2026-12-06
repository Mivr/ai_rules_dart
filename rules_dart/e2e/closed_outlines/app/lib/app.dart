import 'package:mid/mid.dart';
import 'package:uses_facade/uses_facade.dart';
import 'package:wsfacade/wsfacade.dart';

/// Uses `Mid` and what it inherits from `Base`, which `//app` does not
/// import and `//mid` does.
String report() => '${mid.describe()} ${mid.value}';

/// The value of a class `//app` does not depend on: it reaches `Result`
/// through `//uses_facade`, whose outline names an external module.
Future<int> external() async => (await compute()).v;

/// Names `WsResult` in a signature: `//wsfacade` re-exports it from a library
/// only `ws_impl.dart` imports (the `QuantizerResult` shape, #128).
Future<WsResult> workspaceResult() async => runWs();
