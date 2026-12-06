import 'package:facade/facade.dart';
import 'package:mid/mid.dart';

/// Uses `Mid` and what it inherits from `Base`, which `//app` does not
/// import and `//mid` does.
String report() => '${mid.describe()} ${mid.value}';

/// Names `Result` in a signature. `//facade` re-exports it from a library
/// that only `impl.dart` imports: its outline must keep both loadable.
Future<Result> compute() async {
  final Result result = await runImpl();
  return result;
}
